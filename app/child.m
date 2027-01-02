// Runs the command line tools of Claude and Codex, one request each, off the main
// thread. What they are asked and what their answers mean is in `ai/`.
//
// They could do much more than write text, and update themselves. Their options take
// that away, and macOS holds them to it whatever a later version brings: they run in a
// sandbox where they can start no other program, read none of the user's files but their
// own, write only to those and a folder for the run, and only reach servers by HTTPS.

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/proc.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern void shrike_wake_loop(void);

// How a run ended; `Ended` in `ai_run.blood` has the same numbers.
enum { EXITED = 0, MISSING = 1, UNTRUSTED = 2, TIMED_OUT = 3, TOO_MUCH = 4, BROKEN = 5, CANCELED = 6, CHANGED = 7 };

// Between asking a program to end and making it.
static const uint64_t GRACE_NS = 300 * NSEC_PER_MSEC;
// How long not to look whether the program has begun.
static const uint64_t MOST_BLIND = 20 * NSEC_PER_MSEC;
static const size_t MOST_ERR = 32 * 1024;

// Who made the program, and the one place that it keeps its sign-in at, below the home
// folder. `files` is how the names of its files beside that folder begin.
typedef struct { NSString *team, *identifier, *folder, *files; } Maker;
static Maker maker_of(uint32_t kind) {
    if (kind == 1) return (Maker){ @"Q6L2SF6YDW", @"com.anthropic.claude-code", @".claude", @".claude.json" };
    return (Maker){ @"2DC432GLL2", @"codex", @".codex", @".codex/" };
}

@interface ShrikeRun : NSObject {
@public
    uint64_t number, deadline;
    uint64_t who;   // The program it has to be, 0 for any; and then the one that it was.
    uint32_t kind;
    size_t most;
    NSString *path;
    NSArray<NSString *> *arguments;
    NSData *extra, *input;
    NSMutableData *out, *err;
    int queue;      // The kqueue that its thread waits at.
    pid_t pid;      // What runs, as long as nobody has waited for it.
    int gate;       // What it waits for before it becomes the program, see `start`. -1 once that is settled.
    NSString *folder;   // Everything that is there for this run only.
    bool canceled, is_done;
    uint32_t end;
    int code;
}
@end
@implementation ShrikeRun
@end

// All of these are only touched with the lock held.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gone = PTHREAD_COND_INITIALIZER;
static NSMutableDictionary<NSNumber *, ShrikeRun *> *runs;
static int working;

// Set by the tests, which have no signed program to run, nor one made for the sandbox.
enum { UNSIGNED = 1, UNBOUND = 2 };
static uint32_t lenient;
void shrike_try_lenient(uint32_t what) { lenient = what; }
// Waits, and tells the time, both in milliseconds.
uint64_t shrike_try_nap(uint32_t ms) {
    usleep(ms * 1000);
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / NSEC_PER_MSEC;
}

// Has the thread of each run hang for this long, as if it did not get to run, at these places.
enum { STARTING = 1, STARTED = 2, WAITED = 4, UNKNOWN = 8, OPENED = 16 };
static uint32_t lag, lag_at;
void shrike_try_lag(uint32_t ms, uint32_t at) { lag = ms; lag_at = at; }
// How many processes were started so far.
static _Atomic uint32_t started;
uint32_t shrike_try_started(void) { return started; }
// How many of them still do something, whether their run knows them or not.
uint32_t shrike_try_children(void) {
    pid_t all[256];
    int n = proc_listchildpids(getpid(), all, sizeof all);
    uint32_t alive = 0;
    for (int i = 0; i < n; i++) {
        struct proc_bsdinfo info;
        alive += proc_pidinfo(all[i], PROC_PIDTBSDINFO, 0, &info, sizeof info) == sizeof info && info.pbi_status != SZOMB;
    }
    return alive;
}
// What ran when input was let through the last time.
static char fed[PROC_PIDPATHINFO_MAXSIZE];
size_t shrike_try_fed(uint8_t *out, size_t len) { return strlcpy((char *)out, fed, len); }
static void hang(uint32_t at) { if (lag_at & at) usleep(lag * 1000); }

// How many runs are not over yet, whoever still waits for them.
uint32_t shrike_try_working(void) {
    pthread_mutex_lock(&lock);
    int n = working;
    pthread_mutex_unlock(&lock);
    return (uint32_t)n;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// The clock that a run's time is told by.
uint64_t shrike_run_now(void) { return now_ns(); }

// Whether the program of `run` still does something. With the lock held.
static bool is_alive(ShrikeRun *run) {
    siginfo_t info = { 0 };
    return run->pid > 0 && waitid(P_PID, (id_t)run->pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == 0;
}

// How many programs do.
uint32_t shrike_try_alive(void) {
    pthread_mutex_lock(&lock);
    uint32_t n = 0;
    for (ShrikeRun *run in runs.allValues) n += is_alive(run);
    pthread_mutex_unlock(&lock);
    return n;
}

// Whoever takes the number of what `run` started has to wait for it, and nobody else may
// use it then: right after that it may stand for something else. With the lock held.
static pid_t take_pid(ShrikeRun *run) {
    pid_t pid = run->pid;
    run->pid = 0;
    return pid;
}

static int wait_for(pid_t pid) {
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return status;
}

// Signals what `run` started, and all that this started.
static void signal_all(ShrikeRun *run, int what) {
    pthread_mutex_lock(&lock);
    if (run->pid > 0) killpg(run->pid, what);
    pthread_mutex_unlock(&lock);
}

// Ends all of it. Gives how the program itself ended, -1 when that is not known.
static int bury(ShrikeRun *run) {
    signal_all(run, SIGKILL);
    pthread_mutex_lock(&lock);
    pid_t pid = take_pid(run);
    pthread_mutex_unlock(&lock);
    return pid > 0 ? wait_for(pid) : -1;
}

// Whether the program of `run` ended before its time was over. However late that is seen,
// macOS knows. Not when somebody else ended it.
static bool was_in_time(ShrikeRun *run) {
    struct rusage_info_v2 info = { 0 };
    mach_timebase_info_data_t base;
    pthread_mutex_lock(&lock);
    bool is_ours = run->pid > 0, is_known = is_ours && proc_pid_rusage(run->pid, RUSAGE_INFO_V2, (rusage_info_t *)&info) == 0;
    pthread_mutex_unlock(&lock);
    if (!is_ours) return false;
    if (!is_known || !info.ri_proc_exit_abstime || mach_timebase_info(&base) != KERN_SUCCESS) return now_ns() < run->deadline;
    return (uint64_t)((__uint128_t)info.ri_proc_exit_abstime * base.numer / base.denom) < run->deadline;
}

// --- Which program -------------------------------------------------------------

// Whether nobody but the user, an administrator or macOS can put something else there.
static bool is_theirs(const char *path, bool is_program) {
    struct stat s;
    if (lstat(path, &s) != 0) return false;
    if (s.st_uid != 0 && s.st_uid != getuid()) return false;
    if (s.st_mode & S_IWOTH) return false;
    // Homebrew's folders belong to the group of administrators.
    if ((s.st_mode & S_IWGRP) && s.st_gid != 0 && s.st_gid != 80) return false;
    return is_program ? S_ISREG(s.st_mode) && access(path, X_OK) == 0 : S_ISDIR(s.st_mode);
}

static bool is_trusted(const char *path) {
    char part[PATH_MAX];
    strlcpy(part, path, sizeof part);
    if (!is_theirs(part, true)) return false;
    for (char *slash; (slash = strrchr(part, '/')) != part;) {
        *slash = 0;
        if (!is_theirs(part, false)) return false;
    }
    return is_theirs("/", false);
}

// A number for the program as it is on disk now, another one as soon as anything about the
// file is different; 0 when it is not the real one, by its signature. Reading all of it for
// that takes a moment, so the answer is kept.
static uint64_t identity_of(const char *path, Maker m) {
    static NSMutableDictionary<NSString *, NSNumber *> *known;
    static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
    struct stat s;
    if (stat(path, &s) != 0) return 0;
    NSString *file = [NSString stringWithFormat:@"%@ %d %llu %lld %ld.%ld %ld.%ld %d %s", m.team, s.st_dev, s.st_ino, s.st_size, s.st_mtimespec.tv_sec, s.st_mtimespec.tv_nsec, s.st_ctimespec.tv_sec, s.st_ctimespec.tv_nsec, lenient & UNSIGNED, path];
    pthread_mutex_lock(&one);
    NSNumber *was = known[file];
    if (!was) {
        SecStaticCodeRef code = NULL;
        SecRequirementRef rule = NULL;
        NSString *text = [NSString stringWithFormat:@"anchor apple generic and certificate leaf[subject.OU] = \"%@\" and identifier \"%@\"", m.team, m.identifier];
        bool ok = (lenient & UNSIGNED)
            || (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil], kSecCSDefaultFlags, &code) == errSecSuccess
                && SecRequirementCreateWithString((__bridge CFStringRef)text, kSecCSDefaultFlags, &rule) == errSecSuccess
                && SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, rule) == errSecSuccess);
        if (code) CFRelease(code);
        if (rule) CFRelease(rule);
        if (!known) known = [NSMutableDictionary dictionary];
        was = known[file] = ok ? @(known.count + 1) : @0;
    }
    pthread_mutex_unlock(&one);
    return was.unsignedLongLongValue;
}

// --- Where it runs -------------------------------------------------------------

static NSString *home_folder(void) {
    struct passwd *me = getpwuid(getuid());
    return me ? @(me->pw_dir) : NSHomeDirectory();
}

// The user's own folder for temporary files, or for the caches of macOS' own libraries.
static NSString *folder_of(int name) {
    char dir[PATH_MAX], real[PATH_MAX];
    if (confstr(name, dir, sizeof dir) == 0 || !realpath(dir, real)) return nil;
    return @(real);
}

// Claude has macOS' `security` read its sign-in from the keychain. The user's own
// instructions for Codex would go along with the request, and are not for this.
static NSString *const PROFILE = @"(version 1)(allow default)"
    "(deny process-exec*)(allow process-exec* (literal (param \"PROGRAM\")))"
    "(deny lsopen)(deny appleevent-send)(deny mach-lookup (global-name \"com.apple.pasteboard.1\"))"
    "(deny network*)(allow network-outbound (remote tcp \"*:443\") (literal \"/private/var/run/mDNSResponder\"))"
    "(deny file-write*)(deny file-read-data (subpath \"/Users\") (subpath (param \"HOME\")) (subpath \"/Volumes\") (subpath \"/private/tmp\") (subpath \"/private/var/folders\"))"
    "(allow file-write* (literal \"/dev/null\") (literal \"/dev/dtracehelper\"))"
    "(allow file-read-data (literal (param \"HOME\")) (literal (param \"PROGRAM\")))"
    "(allow file-read-data file-write* (subpath (param \"SCRATCH\")) (subpath (param \"CACHES\")) (subpath (param \"FOLDER\")) (prefix (param \"FILES\")))";
static NSString *const PROFILE_CLAUDE = @"(allow process-exec* (literal \"/usr/bin/security\"))(allow file-read-data file-write* (subpath (param \"KEYCHAINS\")))";
static NSString *const PROFILE_CODEX = @"(deny file-read* (literal (param \"RULES\")) (literal (param \"RULES2\")) (subpath (param \"SKILLS\")))";

static NSArray<NSString *> *sandboxed(NSString *program, uint32_t kind, NSString *home, NSString *scratch) {
    Maker m = maker_of(kind);
    NSString *folder = [home stringByAppendingPathComponent:m.folder];
    NSDictionary<NSString *, NSString *> *places = @{
        @"PROGRAM": program, @"HOME": home, @"SCRATCH": scratch, @"CACHES": folder_of(_CS_DARWIN_USER_CACHE_DIR) ?: scratch, @"FOLDER": folder,
        @"FILES": [home stringByAppendingPathComponent:m.files], @"KEYCHAINS": [home stringByAppendingPathComponent:@"Library/Keychains"],
        @"RULES": [folder stringByAppendingPathComponent:@"AGENTS.md"], @"RULES2": [folder stringByAppendingPathComponent:@"AGENTS.override.md"],
        @"SKILLS": [folder stringByAppendingPathComponent:@"skills"] };
    NSMutableArray<NSString *> *line = [NSMutableArray arrayWithObject:@"/usr/bin/sandbox-exec"];
    for (NSString *name in places) [line addObjectsFromArray:@[@"-D", [NSString stringWithFormat:@"%@=%@", name, places[name]]]];
    [line addObjectsFromArray:@[@"-p", [PROFILE stringByAppendingString:kind == 1 ? PROFILE_CLAUDE : PROFILE_CODEX], program]];
    return line;
}

// Nothing of ours is passed on: a key or an address in there would have the text go
// somewhere else than to the account the user is signed in to.
static NSArray<NSString *> *environment(NSString *home, NSString *temporary) {
    struct passwd *me = getpwuid(getuid());
    NSString *name = me ? @(me->pw_name) : NSUserName();
    return @[[@"HOME=" stringByAppendingString:home], [@"USER=" stringByAppendingString:name], [@"LOGNAME=" stringByAppendingString:name],
        [@"TMPDIR=" stringByAppendingString:temporary], [@"CLAUDE_CODE_TMPDIR=" stringByAppendingString:temporary], @"PATH=/usr/bin:/bin:/usr/sbin:/sbin", @"LANG=en_US.UTF-8", @"TERM=dumb", @"NO_COLOR=1",
        // Trying again for minutes helps nobody who is waiting.
        @"CLAUDE_CODE_MAX_RETRIES=1", @"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1", @"DISABLE_AUTOUPDATER=1"];
}

static char **c_strings(NSArray<NSString *> *all) {
    char **out = calloc(all.count + 1, sizeof *out);
    for (NSUInteger i = 0; i < all.count; i++) out[i] = strdup(all[i].UTF8String);
    return out;
}
static void free_strings(char **all) {
    for (char **s = all; *s; s++) free(*s);
    free(all);
}

// --- One run -------------------------------------------------------------------

typedef struct { int mine, its; } Pipe;

static void shut(int *fd) {
    if (*fd >= 0) close(*fd);
    *fd = -1;
}

static bool open_pipe(Pipe *p, bool is_input) {
    int ends[2];
    if (pipe(ends) != 0) return false;
    *p = is_input ? (Pipe){ ends[1], ends[0] } : (Pipe){ ends[0], ends[1] };
    fcntl(p->mine, F_SETFD, FD_CLOEXEC);
    fcntl(p->its, F_SETFD, FD_CLOEXEC);
    fcntl(p->mine, F_SETFL, O_NONBLOCK);
    // A program that ends without reading everything is no reason to end, too.
    if (is_input) fcntl(p->mine, F_SETNOSIGPIPE, 1);
    return true;
}

// How a run stands that is about to start: `EXITED` when it may. With the lock held.
static uint32_t standing(ShrikeRun *run) { return run->canceled ? CANCELED : now_ns() >= run->deadline ? TIMED_OUT : EXITED; }

// What is started first: a shell that becomes the program, as the same process, once it
// reads a line from the gate. Until then nobody else may know its number, and the run may be
// over or the app gone. Then the gate closes, and it ends without starting anything.
enum { GATE = 3 };
static NSArray<NSString *> *behind_gate(void) {
    NSString *late = lag_at & OPENED ? [NSString stringWithFormat:@"/bin/sleep %f && ", lag / 1000.0] : @"";
    return @[@"/bin/sh", @"-c", [NSString stringWithFormat:@"read -r _ <&3 && %@exec \"$@\" 3<&-", late], @"sh"];
}

// In a session of its own, so that all it starts can be ended with it, and without a
// terminal or any file of ours. Gives how `run` stands when that is in the way.
static uint32_t start(ShrikeRun *run, pid_t *pid, NSArray<NSString *> *line, NSArray<NSString *> *env, NSString *folder, int gate, Pipe in, Pipe out, Pipe err) {
    posix_spawn_file_actions_t files;
    posix_spawnattr_t attr;
    if (posix_spawn_file_actions_init(&files) != 0) return BROKEN;
    if (posix_spawnattr_init(&attr) != 0) { posix_spawn_file_actions_destroy(&files); return BROKEN; }
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    int bad = posix_spawn_file_actions_adddup2(&files, in.its, STDIN_FILENO);
    bad |= posix_spawn_file_actions_adddup2(&files, out.its, STDOUT_FILENO);
    bad |= posix_spawn_file_actions_adddup2(&files, err.its, STDERR_FILENO);
    // To copy it to where it is would leave it closed.
    bad |= gate == GATE ? posix_spawn_file_actions_addinherit_np(&files, gate) : posix_spawn_file_actions_adddup2(&files, gate, GATE);
    // Its new name is only known to macOS 26 and later.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    bad |= posix_spawn_file_actions_addchdir_np(&files, folder.fileSystemRepresentation);
#pragma clang diagnostic pop
    bad |= posix_spawnattr_setsigmask(&attr, &none);
    bad |= posix_spawnattr_setsigdefault(&attr, &all);
    bad |= posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    char **arguments = c_strings([behind_gate() arrayByAddingObjectsFromArray:line]), **variables = c_strings(env);
    hang(STARTING);
    // Not held while it starts: that may take a while, and the window would wait, too.
    pthread_mutex_lock(&lock);
    uint32_t end = bad != 0 ? BROKEN : standing(run);
    pthread_mutex_unlock(&lock);
    if (end == EXITED) {
        if (posix_spawn(pid, arguments[0], &files, &attr, arguments, variables) == 0) started++;
        else { *pid = 0; end = BROKEN; }
    }
    free_strings(arguments);
    free_strings(variables);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&files);
    return end;
}

// From here on the run is known by the number of its process, and the gate opens, if it still
// may. Otherwise that process has nothing left to do but to end.
static uint32_t let_go(ShrikeRun *run, pid_t pid) {
    pthread_mutex_lock(&lock);
    run->pid = pid;
    uint32_t end = standing(run);
    if (end == EXITED && write(run->gate, "\n", 1) != 1) end = BROKEN;
    shut(&run->gate);
    pthread_mutex_unlock(&lock);
    return end;
}

// Reads what is there, for nothing without `into`. False when that is more than `most`.
static bool read_all(int *fd, NSMutableData *into, size_t most) {
    char part[16384];
    while (*fd >= 0) {
        ssize_t n = read(*fd, part, sizeof part);
        if (n > 0) {
            if (into.length + (size_t)n > most) return false;
            [into appendBytes:part length:(NSUInteger)n];
        } else if (n == 0 || (errno != EAGAIN && errno != EINTR)) shut(fd);
        else if (errno == EAGAIN) return true;
    }
    return true;
}

static void write_more(int *fd, NSData *input, size_t *sent) {
    while (*fd >= 0) {
        if (*sent == input.length) { shut(fd); return; }
        ssize_t n = write(*fd, (const char *)input.bytes + *sent, input.length - *sent);
        if (n > 0) *sent += (size_t)n;
        else if (n < 0 && errno == EAGAIN) return;
        else if (n < 0 && errno != EINTR) shut(fd);
    }
}

static void watch(int queue, uintptr_t what, int16_t filter, uint16_t flags, uint32_t more) {
    struct kevent e;
    EV_SET(&e, what, filter, flags, more, 0, NULL);
    kevent(queue, &e, 1, NULL, 0, NULL);
}

static bool is_running(ShrikeRun *run) {
    pthread_mutex_lock(&lock);
    bool is = is_alive(run);
    pthread_mutex_unlock(&lock);
    return is;
}

static bool is_canceled(ShrikeRun *run) {
    pthread_mutex_lock(&lock);
    bool is = run->canceled;
    pthread_mutex_unlock(&lock);
    return is;
}

// Whether the shell at the gate, and what sets up the sandbox, have become the program at
// `path`. A script is run by another program, but only the tests have one.
static bool has_become(ShrikeRun *run, const char *path) {
    char now[PROC_PIDPATHINFO_MAXSIZE] = "";
    pthread_mutex_lock(&lock);
    bool is = run->pid > 0 && proc_pidpath(run->pid, now, sizeof now) > 0 && (lenient & UNBOUND || strcmp(now, path) == 0);
    pthread_mutex_unlock(&lock);
    return is;
}

static void note_fed(ShrikeRun *run) {
    pthread_mutex_lock(&lock);
    if (run->pid <= 0 || proc_pidpath(run->pid, fed, sizeof fed) <= 0) fed[0] = 0;
    pthread_mutex_unlock(&lock);
}

// Has the queue of `run` tell when its program ends, or becomes another one. False when that is over already.
static bool watch_end(ShrikeRun *run) {
    struct kevent e;
    pthread_mutex_lock(&lock);
    EV_SET(&e, run->pid, EVFILT_PROC, EV_ADD, NOTE_EXIT | NOTE_EXEC, 0, NULL);
    bool is_set = run->pid > 0 && kevent(run->queue, &e, 1, NULL, 0, NULL) == 0;
    pthread_mutex_unlock(&lock);
    return is_set;
}

// Feeds the program, which is `maker`'s at `path`, and reads from it until it has ended, or
// its time is over.
static uint32_t follow(ShrikeRun *run, const char *path, Maker maker, Pipe in, Pipe out, Pipe err) {
    int queue = run->queue;
    watch(queue, (uintptr_t)in.mine, EVFILT_WRITE, EV_ADD | EV_CLEAR, 0);
    watch(queue, (uintptr_t)out.mine, EVFILT_READ, EV_ADD | EV_CLEAR, 0);
    watch(queue, (uintptr_t)err.mine, EVFILT_READ, EV_ADD | EV_CLEAR, 0);
    struct kevent e;
    bool has_ended = !watch_end(run);
    uint32_t end = EXITED;
    uint64_t until = run->deadline;
    // It gets nothing before it runs, and is sure to be the one that was looked at.
    bool is_told = false, is_there = false, is_other = false, is_fed = false;
    size_t sent = 0;
    while (!has_ended) {
        // It may be done, and that was not seen yet.
        if (now_ns() >= until && !is_running(run)) break;
        if (!is_there && has_become(run, path)) {
            is_there = true;
            is_other = identity_of(path, maker) != run->who;
        }
        // Nothing more goes to it once it is to end, and what it still says is of no use.
        bool is_over = is_told || is_other || now_ns() >= until || is_canceled(run);
        if (!is_over && is_there) {
            if (!is_fed) note_fed(run);
            is_fed = true;
            write_more(&in.mine, run->input, &sent);
        }
        bool fits = read_all(&out.mine, is_over ? nil : run->out, run->most) && read_all(&err.mine, is_over ? nil : run->err, MOST_ERR);
        uint64_t now = now_ns();
        if (!is_told && (is_over || !fits)) {
            end = is_other ? CHANGED : !fits ? TOO_MUCH : is_canceled(run) ? CANCELED : TIMED_OUT;
            is_told = true;
            shut(&in.mine);
            until = now + GRACE_NS;
            signal_all(run, SIGTERM);
        } else if (is_told && now >= until) {
            signal_all(run, SIGKILL);
            until = UINT64_MAX;
        }
        uint64_t left = until == UINT64_MAX ? NSEC_PER_SEC : until > now ? until - now : 0;
        // Nobody else tells as surely that it has begun.
        if (!is_there && left > MOST_BLIND) left = MOST_BLIND;
        struct timespec wait = { (time_t)(left / NSEC_PER_SEC), (long)(left % NSEC_PER_SEC) };
        int n = kevent(queue, NULL, 0, &e, 1, &wait);
        if (n == 0) hang(WAITED);
        if (n == 1 && e.filter == EVFILT_PROC && e.fflags & NOTE_EXIT) has_ended = true;
    }
    // It may be over before it was seen.
    if (end == EXITED && identity_of(path, maker) != run->who) end = CHANGED;
    if (end == EXITED && !was_in_time(run)) end = TIMED_OUT;
    // Of what it started nothing may stay, or write any more.
    signal_all(run, SIGKILL);
    if (end == EXITED && !(read_all(&out.mine, run->out, run->most) && read_all(&err.mine, run->err, MOST_ERR))) end = TOO_MUCH;
    int status = bury(run);
    run->code = status >= 0 && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    // An answer to only a part of the text is none.
    if (end == EXITED && run->code == 0 && sent < run->input.length) end = BROKEN;
    shut(&in.mine);
    shut(&out.mine);
    shut(&err.mine);
    return end;
}

static uint32_t carry_out(ShrikeRun *run) {
    char real[PATH_MAX];
    if (!realpath(run->path.fileSystemRepresentation, real)) return MISSING;
    if (!is_trusted(real)) return UNTRUSTED;
    Maker maker = maker_of(run->kind);
    uint64_t who = identity_of(real, maker);
    if (!who) return UNTRUSTED;
    // What was found out about it holds for this one only.
    if (run->who && run->who != who) return CHANGED;
    run->who = who;
    NSString *home = home_folder(), *temporary = folder_of(_CS_DARWIN_USER_TEMP_DIR);
    char scratch[PATH_MAX];
    if (!temporary || strlcpy(scratch, [temporary stringByAppendingPathComponent:@"shrike-ai.XXXXXX"].fileSystemRepresentation, sizeof scratch) >= sizeof scratch || !mkdtemp(scratch)) return BROKEN;
    // Beside the empty folder that it runs in, so that it finds nothing there.
    NSString *mine = @(scratch), *folder = [mine stringByAppendingPathComponent:@"empty"], *own = [mine stringByAppendingPathComponent:@"tmp"], *extra = [mine stringByAppendingPathComponent:@"models.json"];
    pthread_mutex_lock(&lock);
    run->folder = mine;
    pthread_mutex_unlock(&lock);
    uint32_t end = BROKEN;
    Pipe gate = { -1, -1 }, in = gate, out = gate, err = gate;
    if (mkdir(folder.fileSystemRepresentation, 0700) == 0 && mkdir(own.fileSystemRepresentation, 0700) == 0 && (!run->extra.length || [run->extra writeToFile:extra atomically:NO]) && open_pipe(&gate, true) && open_pipe(&in, true) && open_pipe(&out, false) && open_pipe(&err, false)) {
        NSMutableArray<NSString *> *line = [NSMutableArray array];
        [line addObjectsFromArray:lenient & UNBOUND ? @[@(real)] : sandboxed(@(real), run->kind, home, mine)];
        for (NSString *a in run->arguments) [line addObject:[a stringByReplacingOccurrencesOfString:@"<models>" withString:extra]];
        // The window never waits for this. Who cancels it meanwhile is heard before the
        // program is there.
        pthread_mutex_lock(&lock);
        run->gate = gate.mine;
        gate.mine = -1;
        pthread_mutex_unlock(&lock);
        pid_t pid = 0;
        end = start(run, &pid, line, environment(home, own), folder, gate.its, in, out, err);
        if (pid > 0) {
            hang(UNKNOWN);
            end = let_go(run, pid);
        }
        shut(&in.its);
        shut(&out.its);
        shut(&err.its);
        if (pid > 0) hang(STARTED);
        if (end == EXITED) { // `follow` closes the others.
            end = follow(run, real, maker, in, out, err);
            in.mine = out.mine = err.mine = -1;
        } else bury(run);
    }
    pthread_mutex_lock(&lock);
    shut(&run->gate);
    pthread_mutex_unlock(&lock);
    int left[] = { gate.mine, gate.its, in.mine, in.its, out.mine, out.its, err.mine, err.its };
    for (size_t i = 0; i < sizeof left / sizeof *left; i++) shut(&left[i]);
    [NSFileManager.defaultManager removeItemAtPath:mine error:NULL];
    return end;
}

static NSArray<NSString *> *split(const uint8_t *text, size_t len) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (size_t from = 0, at = 0; at < len; at++) {
        if (text[at]) continue;
        [out addObject:[[NSString alloc] initWithBytes:text + from length:at - from encoding:NSUTF8StringEncoding] ?: @""];
        from = at + 1;
    }
    return out;
}

// Starts run `number`: the program at `path` of `kind`, 1 for Claude and 2 for Codex, with
// `arguments`, NUL after each. It gets `input`, and `extra` as a file whose place takes that
// of `<models>` in the arguments. It may write `most` bytes and take until `until`, by
// the clock of `shrike_run_now`. It has to be the program `who` of an earlier run, unless that is 0.
void shrike_run_start(uint64_t number, uint32_t kind, uint64_t who, const uint8_t *path, size_t path_len, const uint8_t *arguments, size_t arguments_len, const uint8_t *extra, size_t extra_len, const uint8_t *input, size_t input_len, uint64_t most, uint64_t until) {
    @autoreleasepool {
        ShrikeRun *run = [ShrikeRun new];
        run->number = number;
        run->kind = kind;
        run->who = who;
        run->deadline = until;
        run->most = most;
        run->path = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
        run->arguments = split(arguments, arguments_len);
        run->extra = [NSData dataWithBytes:extra length:extra_len];
        run->input = [NSData dataWithBytes:input length:input_len];
        run->out = [NSMutableData data];
        run->err = [NSMutableData data];
        run->gate = -1;
        run->queue = kqueue();
        fcntl(run->queue, F_SETFD, FD_CLOEXEC);
        watch(run->queue, 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0);
        pthread_mutex_lock(&lock);
        if (!runs) runs = [NSMutableDictionary dictionary];
        runs[@(number)] = run;
        working++;
        pthread_mutex_unlock(&lock);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            uint32_t end = run->queue < 0 || !run->path ? BROKEN : carry_out(run);
            pthread_mutex_lock(&lock);
            run->end = end;
            run->is_done = true;
            // Nobody asks for one that was canceled.
            if (run->canceled) [runs removeObjectForKey:@(run->number)];
            if (run->queue >= 0) close(run->queue);
            run->queue = -1;
            working--;
            pthread_cond_broadcast(&gone);
            pthread_mutex_unlock(&lock);
            dispatch_async(dispatch_get_main_queue(), ^{ shrike_wake_loop(); });
        });
    }
}

// Whether run `number` is over, and then how, which program it was, and how much it wrote.
bool shrike_run_done(uint64_t number, uint32_t *end, uint64_t *who, int32_t *code, uint64_t *out_len, uint64_t *err_len) {
    @autoreleasepool {
        pthread_mutex_lock(&lock);
        ShrikeRun *run = runs[@(number)];
        bool is_done = run && run->is_done;
        if (is_done) { *end = run->end; *who = run->who; *code = run->code; *out_len = run->out.length; *err_len = run->err.length; }
        pthread_mutex_unlock(&lock);
        return is_done;
    }
}

// Gives what it wrote, and forgets it.
void shrike_run_take(uint64_t number, uint8_t *out, size_t out_len, uint8_t *err, size_t err_len) {
    @autoreleasepool {
        pthread_mutex_lock(&lock);
        ShrikeRun *run = runs[@(number)];
        if (run && run->is_done) {
            [run->out getBytes:out length:out_len];
            [run->err getBytes:err length:err_len];
            [runs removeObjectForKey:@(number)];
        }
        pthread_mutex_unlock(&lock);
    }
}

static void cancel(ShrikeRun *run) {
    run->canceled = true;
    shut(&run->gate);
    if (run->is_done) [runs removeObjectForKey:@(run->number)];
    else watch(run->queue, 1, EVFILT_USER, 0, NOTE_TRIGGER);
}

// Ends it, if it is not over, without waiting for that. It will not be done any more.
void shrike_run_cancel(uint64_t number) {
    @autoreleasepool {
        pthread_mutex_lock(&lock);
        ShrikeRun *run = runs[@(number)];
        if (run) cancel(run);
        pthread_mutex_unlock(&lock);
    }
}

// The same with all of them, and waits until they are gone, but not for long: the app ends
// next. When a thread of ours does not get to end its program in time, that is done here. One
// that is not known yet waits at its gate, which is closed now, and ends by itself.
void shrike_run_end_all(void) {
    @autoreleasepool {
        pthread_mutex_lock(&lock);
        for (ShrikeRun *run in runs.allValues) cancel(run);
        uint64_t until = now_ns() + 2 * NSEC_PER_SEC;
        for (uint64_t now; working > 0 && (now = now_ns()) < until;) {
            struct timespec wait = { (time_t)((until - now) / NSEC_PER_SEC), (long)((until - now) % NSEC_PER_SEC) };
            pthread_cond_timedwait_relative_np(&gone, &lock, &wait);
        }
        for (ShrikeRun *run in runs.allValues) {
            // Its thread finds nothing left to do.
            pid_t pid = take_pid(run);
            if (pid > 0) {
                killpg(pid, SIGKILL);
                wait_for(pid);
            }
            if (run->folder && !run->is_done) [NSFileManager.defaultManager removeItemAtPath:run->folder error:NULL];
        }
        pthread_mutex_unlock(&lock);
    }
}
