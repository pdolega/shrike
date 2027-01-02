#import <objc/runtime.h>
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <crt_externs.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// `build.sh` writes this for as long as it builds. Without it nothing is known.
#if __has_include("build_info.h")
#include "build_info.h"
#else
#define SHRIKE_BUILD ""
#endif

static NSString *ns_str(const uint8_t *text, size_t len) {
    return [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
}

// Writes as much of `text` as there is room for. Gives how long that is.
static size_t give(NSString *text, uint8_t *out, size_t cap) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = MIN(data.length, cap);
    [data getBytes:out length:n];
    return n;
}

size_t shrike_build_info(uint8_t *out, size_t len) {
    @autoreleasepool { return give(@SHRIKE_BUILD, out, len); }
}

// Started from a terminal, the app goes on in a process of its own, so the
// prompt comes back and closing the terminal does not close the window. AppKit
// cannot live in a fork: the program is started anew, with the same arguments
// and folder. True when that worked and this process should end.
bool shrike_detach(void) {
    if (!isatty(STDIN_FILENO) && !isatty(STDOUT_FILENO) && !isatty(STDERR_FILENO)) return false;
    char path[4096], real[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) != 0) return false;
    // macOS names a program without a bundle by its file: the Dock and the app
    // switcher as it is on disk, which is why it is built as "Shrike", others
    // as it was started, which users type in lowercase or through a link. Disks
    // normally do not tell the cases apart; on one that does the name stays.
    char *file = realpath(path, real) ?: path;
    char *name = strrchr(file, '/');
    if (file == real && strcmp(name, "/shrike") == 0) {
        name[1] = 'S';
        if (access(file, X_OK) != 0) name[1] = 's';
    }
    // One that cannot be made stays NULL, which the other calls take for an error.
    posix_spawn_file_actions_t files = NULL;
    posix_spawnattr_t attr = NULL;
    int bad = posix_spawn_file_actions_init(&files);
    bad |= posix_spawnattr_init(&attr);
    // Without a terminal on any of these the new process does not do this again.
    for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; fd++) bad |= posix_spawn_file_actions_addopen(&files, fd, "/dev/null", O_RDWR, 0);
    bad |= posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);
    pid_t pid = 0;
    bool ok = bad == 0 && posix_spawn(&pid, file, &files, &attr, *_NSGetArgv(), *_NSGetEnviron()) == 0;
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&files);
    return ok;
}

// Goes to where the assets are, beside the program or in its bundle: they are
// looked up from the current folder, and that is wherever the user typed the
// command.
void shrike_find_assets(void) {
    @autoreleasepool {
        NSString *dir = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
        NSString *resources = [dir.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Resources"];
        for (NSString *place in @[dir, resources]) {
            if (![NSFileManager.defaultManager fileExistsAtPath:[place stringByAppendingPathComponent:@"assets/fonts"]]) continue;
            (void)chdir(place.fileSystemRepresentation);
            return;
        }
    }
}

// --- One window for all files -------------------------------------------------

// What the loop is asked for until it looks: the items of ours in the menu bar, by
// their `tag`, and that someone has called. `Mac.asked` has the same numbers.
enum { ABOUT = 1, SETTINGS = 2, RELOAD = 4, HEADINGS = 8, SHORTCUTS = 16, CALLED = 32 };
static uint32_t asked;

// Paths given to later launches or by Finder, NUL after each, until the loop
// takes them. There is something, though maybe nothing in it, once one has called.
static NSMutableData *handed;

// The loop sleeps until something happens in the window. Also for `child.m`.
void shrike_wake_loop(void);
static void wake_loop(void) { shrike_wake_loop(); }
void shrike_wake_loop(void) {
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
        timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}

static void take_in(NSData *paths) {
    if (!handed) handed = [NSMutableData data];
    if (paths) [handed appendData:paths];
    asked |= CALLED;
    wake_loop();
}

static NSData *packed(NSArray<NSURL *> *files) {
    NSMutableData *paths = [NSMutableData data];
    for (NSURL *file in files) {
        const char *path = file.fileSystemRepresentation;
        [paths appendBytes:path length:strlen(path) + 1];
    }
    return paths;
}

static CFDataRef on_handed(CFMessagePortRef port, SInt32 kind, CFDataRef data, void *info) {
    (void)port; (void)kind; (void)info;
    take_in((__bridge NSData *)data);
    return NULL;
}

// Finder names files in an event, not as arguments, also when it starts the app
// for them.
@interface ShrikeFinder : NSObject
@end
@implementation ShrikeFinder
+ (void)open:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    (void)reply;
    NSAppleEventDescriptor *files = [event paramDescriptorForKeyword:keyDirectObject];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSInteger i = 1; i <= files.numberOfItems; i++) {
        NSURL *url = [files descriptorAtIndex:i].fileURLValue;
        if (url) [urls addObject:url];
    }
    take_in(packed(urls));
}
@end

// AppKit sets a handler of its own while it starts, so this one comes after.
static void listen_to_finder(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n;
        [NSAppleEventManager.sharedAppleEventManager setEventHandler:ShrikeFinder.class andSelector:@selector(open:reply:) forEventClass:kCoreEventClass andEventID:kAEOpenDocuments];
    }];
}

// Gives `paths` (NUL after each) to the Shrike running as `name`. False when
// there is none, or it does not answer.
bool shrike_hand_over(const uint8_t *name, size_t name_len, const uint8_t *paths, size_t len) {
    @autoreleasepool {
        CFMessagePortRef port = CFMessagePortCreateRemote(NULL, (__bridge CFStringRef)ns_str(name, name_len));
        if (!port) return false;
        NSData *data = [NSData dataWithBytes:paths length:len];
        if (len == 0 && NSBundle.mainBundle.bundleIdentifier) {
            // Maybe Finder started this one for a file, while the one that is
            // running came from the terminal: the file has to go along.
            listen_to_finder();
            [NSApplication sharedApplication];
            [NSApp finishLaunching];
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.5];
            while (!handed && until.timeIntervalSinceNow > 0) {
                NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
                if (e) [NSApp sendEvent:e];
            }
            if (handed) data = handed;
        }
        SInt32 sent = CFMessagePortSendRequest(port, 1, (__bridge CFDataRef)data, 5.0, 5.0, kCFRunLoopDefaultMode, NULL);
        CFRelease(port);
        return sent == kCFMessagePortSuccess;
    }
}

// Takes files from later launches and from Finder from now on. False when another process
// already does under this name.
bool shrike_listen(const uint8_t *name, size_t name_len) {
    @autoreleasepool {
        CFMessagePortRef port = CFMessagePortCreateLocal(NULL, (__bridge CFStringRef)ns_str(name, name_len), on_handed, NULL, NULL);
        if (!port) return false;
        CFRunLoopSourceRef source = CFMessagePortCreateRunLoopSource(NULL, port, 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        CFRelease(source);
        listen_to_finder();
        return true;
    }
}

// Lies over the page, unseen, and takes text files that are dropped on it.
// Clicks go through to what is below.
@interface ShrikeDrop : NSView
@end
@implementation ShrikeDrop
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }
- (NSArray<NSURL *> *)filesIn:(id<NSDraggingInfo>)drag {
    return [drag.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{
        NSPasteboardURLReadingFileURLsOnlyKey: @YES, NSPasteboardURLReadingContentsConformToTypesKey: @[@"public.text"] }];
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)drag { return [self filesIn:drag].count ? NSDragOperationCopy : NSDragOperationNone; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)drag {
    NSArray<NSURL *> *files = [self filesIn:drag];
    if (files.count) take_in(packed(files));
    return files.count > 0;
}
@end

size_t shrike_handed_len(void) { return handed.length; }

size_t shrike_take_handed(uint8_t *out, size_t len) {
    [handed getBytes:out length:len];
    handed = nil;
    return len;
}

// The one that `ui` opened, known once it is set up; dialogs are windows too.
static __weak NSWindow *app_window;

static void show_window(void) {
    NSWindow *win = app_window;
    if (win.miniaturized) [win deminiaturize:nil];
    [win makeKeyAndOrderFront:nil];
}

void shrike_come_forward(void) {
    show_window();
    [NSApp unhide:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

// A file dialog is a window of its own, and it had the keyboard. AppKit is not run
// by `[NSApp run]` here and does not always give that back to the window behind:
// typing would go nowhere until a click.
static _Thread_local uint32_t keyboard_asked;
static void give_keyboard(NSWindow *win) { [win makeKeyAndOrderFront:nil]; }

void shrike_take_keyboard(void) {
    keyboard_asked++;
    // The window belongs to the main thread, and there the loop is.
    @autoreleasepool { if (NSThread.isMainThread) give_keyboard(app_window); }
}

// For the tests: how often the dialog layer asked to restore the keyboard, and
// whether a target is told so, once, while nil is ignored. A real NSWindow can only
// be made on the main thread.
uint32_t shrike_keyboard_taken(void) { return keyboard_asked; }

@interface ShrikeTryWindow : NSObject
@property uint32_t told;
@end
@implementation ShrikeTryWindow
- (void)makeKeyAndOrderFront:(id)sender { (void)sender; self.told++; }
@end

bool shrike_try_keyboard(void) {
    @autoreleasepool {
        ShrikeTryWindow *win = [ShrikeTryWindow new];
        give_keyboard(nil);
        give_keyboard((id)win);
        return win.told == 1;
    }
}

// For the tests: has an input method go on with `text` in window `host`, or be done with it
// when that `is_last`, through the same
// view that gets that from macOS. The window's own one cannot be reached from here.
bool shrike_try_compose(uint64_t host, const uint8_t *text, size_t len, bool is_last) {
    @autoreleasepool {
        NSString *marked = ns_str(text, len);
        NSView<NSTextInputClient> *view = [[NSClassFromString(@"UiMetalView") alloc] initWithFrame:NSZeroRect];
        if (!marked || !view) return false;
        [view setValue:@(host) forKey:@"shellHandle"];
        if (is_last) [view insertText:marked replacementRange:NSMakeRange(NSNotFound, 0)];
        else [view setMarkedText:marked selectedRange:NSMakeRange(marked.length, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
        return true;
    }
}

// Opens a file in the app the user has for plain text. The config file has no
// extension to choose one by. False when it could not be started.
bool shrike_edit_text(const uint8_t *path, size_t len) {
    @autoreleasepool {
        NSString *name = ns_str(path, len);
        if (!name) return false;
        NSWorkspace *apps = NSWorkspace.sharedWorkspace;
        NSURL *editor = [apps URLForApplicationToOpenContentType:UTTypePlainText];
        // Here the comments would show as headings.
        if (!editor || [[NSBundle bundleWithURL:editor].bundleIdentifier isEqualToString:@"local.shrike.editor"]) {
            editor = [apps URLForApplicationWithBundleIdentifier:@"com.apple.TextEdit"];
        }
        if (!editor) return false;
        NSArray *files = @[[NSURL fileURLWithPath:name isDirectory:NO]];
        LSLaunchURLSpec how = { .appURL = (__bridge CFURLRef)editor, .itemURLs = (__bridge CFArrayRef)files, .launchFlags = kLSLaunchDefaults };
        return LSOpenFromURLSpec(&how, NULL) == noErr;
    }
}

// How the user wants scrollbars in all apps, see `Mac.scrollbar_wish`. Asked for
// every turn, so it is only looked up again once macOS says that it changed.
uint32_t shrike_scrollbar_wish(void) {
    static uint32_t wish;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (^look)(NSNotification *) = ^(NSNotification *n) {
            (void)n;
            NSWorkspace *ws = NSWorkspace.sharedWorkspace;
            wish = (NSScroller.preferredScrollerStyle == NSScrollerStyleLegacy ? 1 : 0)
                 | (ws.accessibilityDisplayShouldReduceMotion ? 2 : 0)
                 | (ws.accessibilityDisplayShouldIncreaseContrast ? 4 : 0);
        };
        look(nil);
        [NSNotificationCenter.defaultCenter addObserverForName:NSPreferredScrollerStyleDidChangeNotification object:nil queue:nil usingBlock:look];
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil queue:nil usingBlock:look];
    });
    return wish;
}

// --- The menu bar -------------------------------------------------------------

// The window as `ui` knows it.
static uint64_t ui_window;
// Of `ui`: puts an event where the window's own go.
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

// Whether `item` was chosen by its keys, and those are with the others typed in the
// window now. There they come in their turn: the next ones may be there already.
static bool pass_on_keys(NSMenuItem *item) {
    NSEvent *e = NSApp.currentEvent;
    if (e.type != NSEventTypeKeyDown || !(e.modifierFlags & NSEventModifierFlagCommand) || e.window != app_window || !item.keyEquivalent.length) return false;
    NSEventModifierFlags m = item.keyEquivalentModifierMask;
    uint64_t mods = (m & NSEventModifierFlagCommand ? 1 : 0) | (m & NSEventModifierFlagShift ? 2 : 0) | (m & NSEventModifierFlagOption ? 4 : 0) | (m & NSEventModifierFlagControl ? 8 : 0);
    unichar c = [item.keyEquivalent characterAtIndex:0];
    enum { KEY = 7 };
    return blood_ui_post_event(ui_window, KEY, mods, c == NSBackspaceCharacter ? NSDeleteCharacter : c, 0) != 0;
}

@interface ShrikeMenu : NSObject
@end
@implementation ShrikeMenu
+ (void)choose:(NSMenuItem *)item {
    if (item.tag == SHORTCUTS && pass_on_keys(item)) return;
    asked |= (uint32_t)item.tag;
    // What these open is in the window, which may be in the Dock.
    if (item.tag & (ABOUT | HEADINGS | SHORTCUTS)) show_window();
    wake_loop();
}
// While a file dialog is open the loop waits for that.
+ (BOOL)validateMenuItem:(NSMenuItem *)item { return item.tag == ABOUT || !NSApp.modalWindow; }
@end

static NSMenuItem *add_item(NSMenu *menu, NSInteger at, NSString *title, NSString *key, NSInteger tag) {
    NSMenuItem *item = [menu insertItemWithTitle:title action:@selector(choose:) keyEquivalent:key atIndex:at];
    item.target = ShrikeMenu.class;
    item.tag = tag;
    return item;
}

static NSMenuItem *shortcuts_item, *headings_item;

// The menu next to the name of the app is the one that `ui` makes. About goes
// first, the config file and the shortcuts right above Hide; whatever else is there
// stays. Looks for the other items by what they do: there may be more of them.
static void setup_menu(NSMenu *menu) {
    NSInteger hide = 0;
    // `ui` names these after the window, and that is the file that was open first.
    for (NSMenuItem *item in menu.itemArray) {
        if (item.action == @selector(hide:)) { item.title = @"Hide Shrike"; hide = [menu indexOfItem:item]; }
        if ([item.keyEquivalent isEqualToString:@"q"]) item.title = @"Quit Shrike";
    }
    add_item(menu, hide, @"Settings…", @",", SETTINGS);
    add_item(menu, hide + 1, @"Reload Configuration", @"", RELOAD);
    shortcuts_item = add_item(menu, hide + 2, @"Keyboard Shortcuts", @"", SHORTCUTS);
    [menu insertItem:NSMenuItem.separatorItem atIndex:hide + 3];
    add_item(menu, 0, @"About Shrike", @"", ABOUT);
    [menu insertItem:NSMenuItem.separatorItem atIndex:1];
}

// First in the View menu, above what `ui` and macOS put there.
static void setup_view_menu(NSMenu *view) {
    headings_item = add_item(view, 0, @"Jump to Heading…", @"", HEADINGS);
    [view insertItem:NSMenuItem.separatorItem atIndex:1];
}

// `keys` are as in the config file, "cmd+shift+o", or empty for none.
static void set_keys(NSMenuItem *item, NSString *keys) {
    NSDictionary<NSString *, NSNumber *> *held = @{ @"cmd": @(NSEventModifierFlagCommand), @"ctrl": @(NSEventModifierFlagControl), @"opt": @(NSEventModifierFlagOption), @"shift": @(NSEventModifierFlagShift) };
    NSDictionary<NSString *, NSNumber *> *named = @{
        @"tab": @(NSTabCharacter), @"enter": @(NSCarriageReturnCharacter), @"escape": @0x1B, @"space": @' ', @"backspace": @(NSBackspaceCharacter), @"plus": @'+',
        @"delete": @(NSDeleteFunctionKey), @"home": @(NSHomeFunctionKey), @"end": @(NSEndFunctionKey), @"pageup": @(NSPageUpFunctionKey), @"pagedown": @(NSPageDownFunctionKey),
        @"left": @(NSLeftArrowFunctionKey), @"right": @(NSRightArrowFunctionKey), @"up": @(NSUpArrowFunctionKey), @"down": @(NSDownArrowFunctionKey) };
    NSArray<NSString *> *parts = [keys componentsSeparatedByString:@"+"];
    NSString *key = parts.lastObject;
    NSEventModifierFlags mask = 0;
    for (NSString *part in parts) mask |= held[part].unsignedIntegerValue;
    int number = [key hasPrefix:@"f"] ? [key substringFromIndex:1].intValue : 0;
    unichar special = number > 0 ? (unichar)(NSF1FunctionKey + number - 1) : named[key].unsignedShortValue;
    item.keyEquivalent = special ? [NSString stringWithCharacters:&special length:1] : key;
    item.keyEquivalentModifierMask = mask;
}

// `tag` says which item, as above.
void shrike_set_menu_keys(uint32_t tag, const uint8_t *keys, size_t len) {
    NSMenuItem *item = tag == SHORTCUTS ? shortcuts_item : tag == HEADINGS ? headings_item : nil;
    @autoreleasepool { if (item) set_keys(item, ns_str(keys, len)); }
}

uint32_t shrike_asked(void) {
    uint32_t now = asked;
    asked = 0;
    return now;
}

// The keys that `item` shows, a sign that cannot be typed as its number.
static NSString *keys_of(NSMenuItem *item) {
    NSEventModifierFlags m = item.keyEquivalentModifierMask;
    unichar c = item.keyEquivalent.length ? [item.keyEquivalent characterAtIndex:0] : 0;
    return [NSString stringWithFormat:@"%@%@%@%@%@", m & NSEventModifierFlagControl ? @"ctrl+" : @"", m & NSEventModifierFlagCommand ? @"cmd+" : @"", m & NSEventModifierFlagOption ? @"opt+" : @"", m & NSEventModifierFlagShift ? @"shift+" : @"", c && (c < 0x20 || c > 0x7E) ? [NSString stringWithFormat:@"%04X", c] : item.keyEquivalent];
}

// For the tests: the keys that both items from the config show now.
size_t shrike_try_menu_keys(uint8_t *out, size_t cap) {
    @autoreleasepool { return give([NSString stringWithFormat:@"%@ | %@", keys_of(headings_item), keys_of(shortcuts_item)], out, cap); }
}

// Chooses item `at` of `menu` and writes down its items, one a line: title, action, key.
static size_t try_menu(NSMenu *menu, uint64_t at, uint8_t *out, size_t cap) {
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (NSMenuItem *item in menu.itemArray) {
        [titles addObject:item.separatorItem ? @"-" : [NSString stringWithFormat:@"%@ %@ %@", item.title, NSStringFromSelector(item.action), keys_of(item)]];
    }
    NSMenuItem *chosen = menu.itemArray[at];
    [NSApp sendAction:chosen.action to:chosen.target from:chosen];
    return give([titles componentsJoinedByString:@"\n"], out, cap);
}

// For the tests: menus like those that `ui` makes, with our items. The one that has a
// shortcut from the config gets `keys`.
size_t shrike_try_app_menu(uint64_t at, const uint8_t *keys, size_t len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSMenu *menu = [NSMenu new];
        [menu addItemWithTitle:@"Hide a.md" action:@selector(hide:) keyEquivalent:@"h"];
        [menu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"].keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
        [menu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:@"Quit a.md" action:@selector(terminate:) keyEquivalent:@"q"];
        setup_menu(menu);
        shrike_set_menu_keys(SHORTCUTS, keys, len);
        return try_menu(menu, at, out, cap);
    }
}

// Presses Cmd and `ch` in `window`, for a menu with our item that has `keys`. Whether
// the menu took them.
bool shrike_try_menu_press(uint64_t window, const uint8_t *keys, size_t len, uint32_t ch) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        ui_window = window;
        NSMenu *menu = [NSMenu new];
        shortcuts_item = add_item(menu, 0, @"Keyboard Shortcuts", @"", SHORTCUTS);
        shrike_set_menu_keys(SHORTCUTS, keys, len);
        unichar c = (unichar)ch;
        NSString *text = [NSString stringWithCharacters:&c length:1];
        [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:0 context:nil characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:0] atStart:YES];
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskKeyDown untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES];
        return e && [menu performKeyEquivalent:e];
    }
}

size_t shrike_try_view_menu(const uint8_t *keys, size_t len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSMenu *menu = [NSMenu new];
        [menu addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"].keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
        setup_view_menu(menu);
        shrike_set_menu_keys(HEADINGS, keys, len);
        return try_menu(menu, 0, out, cap);
    }
}

// --- The window ------------------------------------------------------

// Half of the screen, but wide enough for the text next to the sidebar on a
// small one.
static NSRect first_place(NSRect screen) {
    CGFloat w = MIN(MAX(screen.size.width * 0.5, 1100), screen.size.width * 0.9);
    CGFloat h = screen.size.height * 0.85;
    return NSIntegralRect(NSMakeRect(NSMidX(screen) - w / 2, NSMidY(screen) - h / 2, w, h));
}

// Puts the window where it was the last time and remembers it from now on, in
// the user's macOS preferences under `name`. They have a domain of their own:
// the bare program and the bundle would each use another one. AppKit moves a
// window whose screen is gone to one that is there.
static void place_window(NSWindow *win, NSString *name) {
    NSUserDefaults *kept = [[NSUserDefaults alloc] initWithSuiteName:@"local.shrike.window"];
    NSString *place = [kept stringForKey:name];
    NSScreen *screen = win.screen ?: NSScreen.mainScreen;
    if (place) [win setFrameFromString:place];
    else if (screen) [win setFrame:first_place(screen.visibleFrame) display:NO];

    // The size of full screen is not one to come back to, nor are those on
    // the way there and back.
    __block bool full = false;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:NSWindowWillEnterFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; full = true; }];
    [center addObserverForName:NSWindowDidExitFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; full = false; }];
    for (NSNotificationName moved in @[NSWindowDidMoveNotification, NSWindowDidResizeNotification]) {
        [center addObserverForName:moved object:win queue:nil usingBlock:^(NSNotification *n) {
            if (!full) [kept setObject:((NSWindow *)n.object).stringWithSavedFrame forKey:name];
        }];
    }
}

// Whether an input method is at work in window `host`. Any view of that knows, and its own one
// may not have the keyboard.
static bool is_composing(uint64_t host) {
    static NSView<NSTextInputClient> *view = nil;
    if (!view) view = [[NSClassFromString(@"UiMetalView") alloc] initWithFrame:NSZeroRect];
    [view setValue:@(host) forKey:@"shellHandle"];
    return [view hasMarkedText];
}

// Puts `mark` into the window's own queue now. `ui` keeps only the newest of what an input
// method shows, which may come behind the mark, so that has to tell.
static void put_mark(uint64_t host, uint32_t kind, uint32_t mark) {
    blood_ui_post_event(host, kind, 0, (int32_t)(mark * 2 + (is_composing(host) ? 1 : 0)), 0);
}

// Puts the mark behind what waits in the queue of macOS, which the window takes that from
// later: as an event of its own, which goes into the window's queue when its turn comes.
enum { MARK = 0x4d4b };

static void queue_mark(uint64_t host, uint32_t kind, uint32_t mark) {
    static id listener = nil;
    // Such an event has room for 32 bits only.
    static uint64_t to_host;
    static uint32_t of_kind;
    to_host = host;
    of_kind = kind;
    if (!listener) listener = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskSystemDefined handler:^NSEvent *(NSEvent *e) {
        if (e.subtype != MARK) return e;
        put_mark(to_host, of_kind, (uint32_t)e.data1);
        return nil;
    }];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:MARK data1:(NSInteger)mark data2:0] atStart:NO];
}

// Whether there is any of these. Has the queue take in what macOS already holds for it, too.
static const NSEventMask INPUT = NSEventMaskAny & ~(NSEventMaskApplicationDefined | NSEventMaskSystemDefined | NSEventMaskAppKitDefined | NSEventMaskPeriodic);
static const NSEventMask PRESSES = NSEventMaskKeyDown | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;

static bool waits(NSEventMask mask) {
    return [NSApp nextEventMatchingMask:mask untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:NO] != nil;
}

// For the tests: the next time that input is fetched the app stands still, and so many keys and
// Escape come.
static int32_t try_keys = -1;
static uint32_t try_ms;
void shrike_try_hand_over(uint32_t keys, uint32_t ms) {
    try_keys = (int32_t)keys;
    try_ms = ms;
}
static void hand_over(uint64_t host) {
    usleep(try_ms * 1000);
    enum { KEY = 7, REPEAT = 16 };
    for (int32_t i = 0; i < try_keys; i++) blood_ui_post_event(host, KEY, REPEAT, NSRightArrowFunctionKey, 0);
    blood_ui_post_event(host, KEY, 0, 27, 0);
    try_keys = -1;
}

// Puts `mark`, an event of that `kind`, behind all input that came so far for window `host`.
// There is no window that macOS has input for in the tests.
void shrike_mark_input(uint64_t host, uint32_t kind, uint32_t mark) {
    @autoreleasepool {
        if (app_window && waits(INPUT)) queue_mark(host, kind, mark);
        else put_mark(host, kind, mark);
    }
}

// `ui` asks for one event after the other, puts them into the window's queue, and once there is
// none hands on up to 64 of that. What has no room there is lost without a word, and so is text
// that is typed: it keeps 16 of these only. So it is told that there is none after `MOST_TAKEN`,
// each of which puts in three at most, and the rest waits with macOS, which has room.
// What came before that was watched may still be in there. That is gone after `SETTLING` times.
enum { MOST_TAKEN = 15, SETTLING = 5 };
// At the end something goes behind all that input, each time.
enum { DRAINED = 0x40000000, DRAINED_IDS = 16 };
static uint64_t watched;
static uint32_t watched_kind, taken, settling, drained, last_drained = DRAINED_IDS;
static NSEventModifierFlags moved_with;
static bool lost, has_ended;

// Puts this into the window's queue, which refuses it only when it is full.
static void put_number(uint32_t number) {
    if (!blood_ui_post_event(watched, watched_kind, 0, (int32_t)(DRAINED + number), 0)) lost = true;
}

// What the user saw from when on, by the clock of what macOS has: the prompt, the page that it
// lies on, and the scrollbar of that. Each is empty when it was not there.
enum { PROMPT, PAGE, SCROLLBAR, PLACES };
typedef struct { NSTimeInterval from; CGRect at[PLACES]; } Seen;
static Seen *seen;
static size_t seen_len, seen_cap;

// `places` has four numbers for each of them.
void shrike_see_prompt(const float *places, size_t len) {
    if (len != PLACES * 4) return;
    Seen now = { .from = NSProcessInfo.processInfo.systemUptime };
    bool is_new = seen_len == 0;
    for (int i = 0; i < PLACES; i++) {
        const float *p = places + i * 4;
        now.at[i] = CGRectMake(p[0], p[1], p[2], p[3]);
        if (!is_new && !CGRectEqualToRect(now.at[i], seen[seen_len - 1].at[i])) is_new = true;
    }
    if (!is_new) return;
    if (seen_len == seen_cap) {
        size_t cap = seen_cap > 0 ? seen_cap * 2 : 16;
        Seen *more = realloc(seen, cap * sizeof *more);
        if (!more) return;
        seen = more;
        seen_cap = cap;
    }
    seen[seen_len++] = now;
}

// Forgets what was gone by then.
static void forget_seen(NSTimeInterval by) {
    size_t gone = 0;
    while (gone + 1 < seen_len && seen[gone + 1].from <= by) gone++;
    if (gone > 0) memmove(seen, seen + gone, (seen_len -= gone) * sizeof *seen);
}

// More may wait with macOS when that was not `all`.
static void put_drained(bool all) {
    // When that queue is full, `ui` drops a press, or an older one for a release. Later it may
    // take two events out again: the size of the window and what an input method composes, of
    // which it keeps one each. So it was never full when there is room for two more than this.
    enum { MAY_GO = 2 };
    // One for each time that this is watched: old ones are gone from the queue before they are
    // used again.
    if (!has_ended) drained = (drained + 1) % DRAINED_IDS;
    put_number(drained);
    // These are for nobody.
    for (int i = 0; i < MAY_GO; i++) put_number(DRAINED_IDS);
    // Who else fetches in between may be the one that was told.
    last_drained = !all || lost || has_ended ? DRAINED_IDS : drained;
    has_ended = true;
    // Whatever was pressed before has come then, give or take what is on its way.
    if (all) forget_seen(NSProcessInfo.processInfo.systemUptime - 1);
}

// Nobody sees at once that the prompt is somewhere else: for that long a press may still be for
// where it was.
static const NSTimeInterval TO_NOTICE = 0.15;

// Whether the user saw the prompt when they pressed there, and that was on the page beside it.
static bool is_beside(NSTimeInterval at, CGPoint p) {
    // What comes later was pressed later.
    forget_seen(at - TO_NOTICE);
    bool is_it = false;
    for (size_t i = 0; i < seen_len && seen[i].from <= at; i++) {
        const CGRect *was = seen[i].at;
        if (CGRectContainsPoint(was[PROMPT], p) || CGRectContainsPoint(was[SCROLLBAR], p)) return false;
        is_it = !CGRectIsEmpty(was[PROMPT]) && CGRectContainsPoint(was[PAGE], p);
    }
    return is_it;
}

// `ui` handles a press only later, and by then there may be something else in that place, like the
// prompt or a task. So it never gets one beside the prompt, which closes that and does nothing
// else: there is only a number in its place. True for such a press, also when the prompt is closed
// by now and the user did not see that yet.
enum { PRESSED = 0x50000000 };
static uint64_t window_host;
static uint32_t presses_taken;
static bool take_press(NSEvent *e, CGPoint p) {
    // `ui` knows three buttons, and nobody else gets the others either.
    if (!window_host || e.buttonNumber > 2) return false;
    if (!is_beside(e.timestamp, p)) return false;
    presses_taken++;
    if (!blood_ui_post_event(window_host, watched_kind, 0, PRESSED, 0) && watched) lost = true;
    return true;
}

// `ui` draws the prompt in a view of its own over the page. A press there it takes for itself as
// soon as it has fetched that, so this is for before. Answers what it gets, which may be nothing.
static bool is_over_layer(NSEvent *e, CGPoint *p) {
    NSView *over = [app_window.contentView.superview hitTest:e.locationInWindow];
    *p = [over convertPoint:e.locationInWindow fromView:nil];
    return [over isKindOfClass:NSClassFromString(@"UiOverlayMetalView")];
}
static NSEvent *without_press(NSEvent *e) {
    static const NSEventMask DOWNS = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
    CGPoint p;
    if (!e || !(NSEventMaskFromType(e.type) & DOWNS) || !app_window || e.window != app_window || !is_over_layer(e, &p) || !take_press(e, p)) return e;
    // As `ui` does with such a press.
    if (e.type == NSEventTypeLeftMouseDown && !app_window.isKeyWindow) [app_window makeKeyAndOrderFront:nil];
    return [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0];
}

// macOS keeps for itself what is for the title bar or an edge of the window. The rest comes here.
typedef void (*MouseDown)(NSView *, SEL, NSEvent *);
static void listen_for_presses(void) {
    static bool is_done;
    // That is the view that `ui` draws in, which also gets the mouse.
    Class view = NSClassFromString(@"UiMetalView");
    if (is_done || !view) return;
    is_done = true;
    SEL names[] = { @selector(mouseDown:), @selector(rightMouseDown:), @selector(otherMouseDown:) };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        SEL name = names[i];
        Method m = class_getInstanceMethod(view, name);
        MouseDown was = (MouseDown)method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(NSView *self, NSEvent *e) {
            if (e.window != app_window || !take_press(e, [self convertPoint:e.locationInWindow fromView:nil])) was(self, name, e);
        });
        // Not for every view there is, in case that this is not its own.
        if (!class_addMethod(view, name, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
    }
}

// The buttons that are down by what was fetched, and when that was last so for sure.
static NSUInteger buttons_down;
static NSTimeInterval down_at;
static const NSEventMask UPS = NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp;
static const NSEventMask BUTTONS = UPS | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
static void note_button(NSEvent *e) {
    if (!e || !(NSEventMaskFromType(e.type) & BUTTONS) || e.buttonNumber > 31) return;
    NSUInteger bit = (NSUInteger)1 << e.buttonNumber;
    if (NSEventMaskFromType(e.type) & UPS) buttons_down &= ~bit;
    else {
        buttons_down |= bit;
        down_at = NSProcessInfo.processInfo.systemUptime;
    }
}
bool shrike_is_held(void) {
    if (!buttons_down) return false;
    @autoreleasepool {
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (NSEvent.pressedMouseButtons != 0 || waits(UPS)) down_at = now;
        // macOS may have kept the release for itself.
        if (now - down_at > 1) buttons_down = 0;
        return buttons_down != 0;
    }
}

// What is typed into a field is lost beyond the 16 pieces of text that `ui` keeps until they are
// handed on. That is counted from when nothing that was fetched is in the window's queue any more:
// each time `HANDED_ON` of it at most go out, and each puts in `MOST_PUT` at most.
enum { HANDED_ON = 64, MOST_PUT = 3, ROOM = 255, MOST_TEXTS = 16 };
static bool has_field, is_first;
static uint32_t queued, texts;
static void note_fetch(void) {
    if (!is_first) return;
    is_first = false;
    queued -= MIN(queued, HANDED_ON);
    if (queued == 0) texts = 0;
}
static void note_text(NSEvent *e) {
    if (!e || !(NSEventMaskFromType(e.type) & INPUT)) return;
    queued = MIN(queued + MOST_PUT, ROOM);
    if (!has_field || e.type != NSEventTypeKeyDown || (e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) return;
    // Keys like the arrows have no text, but a number from there on. The space bar is one of those
    // that `ui` has a name for, and a key that only begins a letter may end one before.
    unichar c = e.characters.length > 0 ? [e.characters characterAtIndex:0] : 'x';
    if (c > ' ' && c != NSDeleteCharacter && (c < NSUpArrowFunctionKey || c > 0xF8FF)) texts++;
}
bool shrike_has_lost_text(void) { return texts > MOST_TEXTS; }

typedef NSEvent *(*NextEvent)(id, SEL, NSEventMask, NSDate *, NSRunLoopMode, BOOL);
static NextEvent next_event;
// A press takes the keyboard from the prompt, and where the caret was is known only at the end of
// a turn. So while that is watched, a press behind a key waits for the next fetch.
static bool has_keys;
static bool is_press_next(NSRunLoopMode mode) {
    NSEvent *e = next_event(NSApp, @selector(nextEventMatchingMask:untilDate:inMode:dequeue:), NSEventMaskAny, NSDate.distantPast, mode, NO);
    return e && (NSEventMaskFromType(e.type) & BUTTONS & ~UPS);
}
static NSEvent *watch_next_event(id app, SEL name, NSEventMask mask, NSDate *until, NSRunLoopMode mode, BOOL dequeue) {
    // Menus and dialogs have modes of their own, and dragging asks for some events only.
    if (mask != NSEventMaskAny || !dequeue || ![mode isEqual:NSDefaultRunLoopMode]) {
        NSEvent *e = next_event(app, name, mask, until, mode, dequeue);
        if (dequeue) note_button(e);
        return e;
    }
    note_fetch();
    if (!watched) {
        NSEvent *e = next_event(app, name, mask, until, mode, dequeue);
        note_text(e);
        note_button(e);
        return without_press(e);
    }
    // Of these any number takes one place: each that follows another with the same keys down
    // takes that of the other.
    static const NSEventMask MOVES = NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged;
    bool is_cut = settling > 0 || (taken >= MOST_TAKEN && waits(INPUT)) || (has_keys && is_press_next(mode));
    NSEvent *e = is_cut ? nil : next_event(app, name, mask, until, mode, dequeue);
    if (e) {
        note_button(e);
        bool is_move = NSEventMaskFromType(e.type) & MOVES;
        if ((NSEventMaskFromType(e.type) & INPUT) && !(is_move && e.modifierFlags == moved_with)) taken++;
        if (is_move) moved_with = e.modifierFlags;
        if (e.type == NSEventTypeKeyDown) has_keys = true;
        return without_press(e);
    }
    if (settling > 0 && !has_ended) settling--;
    put_drained(!is_cut);
    // That also wakes the app, which is awake: without this it would never rest.
    while (next_event(app, name, NSEventMaskApplicationDefined, NSDate.distantPast, mode, YES)) {}
    return nil;
}
static void listen_for_end(void) {
    if (next_event) return;
    Method m = class_getInstanceMethod(NSApplication.class, @selector(nextEventMatchingMask:untilDate:inMode:dequeue:));
    next_event = (NextEvent)method_getImplementation(m);
    method_setImplementation(m, (IMP)watch_next_event);
}

void shrike_watch_input(uint64_t host, uint32_t kind, bool is_on, bool in_field) {
    has_field = in_field;
    is_first = true;
    if (is_on && !watched) settling = SETTLING;
    watched = is_on ? host : 0;
    window_host = host;
    watched_kind = kind;
    taken = 0;
    has_keys = false;
    last_drained = DRAINED_IDS;
    has_ended = false;
    if (app_window) return listen_for_end();
    if (!is_on) return;
    // There is no window that macOS has input for in the tests.
    if (try_keys >= 0) hand_over(host);
    put_drained(true);
}

// For the tests: that many keys wait in the window's queue when `ui` is told so many `times` in
// one fetch that there are no more. When it `is_resized`, a release comes behind them, and then
// two events go out of that queue.
// Answers how many numbers that used up, 256 more when something may be lost, and 512 when the
// last marker does not count.
bool shrike_take_lost(void);
extern uint64_t blood_ui_poll(uint64_t host, uint64_t wait_ms, void *events, uint64_t most);
enum { TRY_KEY = 7, TRY_REPEAT = 16, TRY_KEY_UP = 18 };
static NSEvent *try_next(void) { return [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES]; }
// As if that was watched for long.
static void try_watch(uint64_t host, uint32_t kind) {
    [NSApplication sharedApplication];
    listen_for_end();
    shrike_watch_input(0, kind, false, false);
    watched = host;
    settling = 0;
    lost = false;
}
uint32_t shrike_try_end(uint64_t host, uint32_t kind, uint32_t keys, bool is_resized, uint32_t times) {
    @autoreleasepool {
        try_watch(host, kind);
        uint32_t before = drained;
        for (uint32_t i = 0; i < keys; i++) blood_ui_post_event(host, TRY_KEY, TRY_REPEAT, NSRightArrowFunctionKey, 0);
        if (is_resized) {
            blood_ui_post_event(host, TRY_KEY_UP, 0, NSRightArrowFunctionKey, 0);
            uint64_t out[8];
            blood_ui_poll(host, 0, out, 2);
        }
        for (uint32_t i = 0; i < times; i++) while (try_next()) {}
        watched = 0;
        uint32_t numbers = (drained + DRAINED_IDS - before) % DRAINED_IDS;
        return numbers + (shrike_take_lost() ? 256 : 0) + (last_drained == DRAINED_IDS ? 512 : 0);
    }
}

// For the tests: a press there that was made so many ms `ago`. Whether the window does not get it.
bool shrike_try_press(uint64_t host, float x, float y, uint32_t ago) {
    @autoreleasepool {
        listen_for_presses();
        NSView *view = [[NSClassFromString(@"UiMetalView") alloc] initWithFrame:NSZeroRect];
        [view setValue:@(host) forKey:@"shellHandle"];
        // There is no window, which counts from below.
        NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(x, view.isFlipped ? -y : y) modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime - ago / 1000.0 windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1];
        uint32_t before = presses_taken;
        [view mouseDown:e];
        return presses_taken != before && !shrike_take_lost();
    }
}
// For the tests: a button goes down or up.
void shrike_try_button(bool is_down) {
    buttons_down = is_down;
    down_at = NSProcessInfo.processInfo.systemUptime;
}
// For the tests: that many arrow keys and then letters, each behind a space, wait with macOS while
// nothing is watched, and all come in one fetch. For how many fetches from then on some of that
// may be lost.
uint32_t shrike_try_text(uint64_t host, uint32_t kind, uint32_t arrows, uint32_t letters, bool in_field) {
    @autoreleasepool {
        try_watch(host, kind);
        // The first time there is nothing, whatever waits.
        while (try_next()) {}
        watched = 0;
        queued = texts = 0;
        for (uint32_t i = 0; i < arrows + letters * 2; i++) {
            unichar c = i < arrows ? NSRightArrowFunctionKey : (i - arrows) % 2 ? 'x' : ' ';
            NSString *text = [NSString stringWithCharacters:&c length:1];
            [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:i < arrows ? 124 : c == ' ' ? 49 : 7] atStart:NO];
        }
        uint32_t fetches = 0;
        for (; fetches < 99; fetches++) {
            shrike_watch_input(host, kind, false, in_field);
            while (try_next()) {}
            if (!shrike_has_lost_text()) break;
        }
        return fetches;
    }
}
// For the tests: letters and presses wait with macOS, `x` and `|`, while that is watched. How many
// of them come in each fetch, one digit for each.
uint32_t shrike_try_split(uint64_t host, uint32_t kind, const uint8_t *what, size_t len) {
    @autoreleasepool {
        try_watch(host, kind);
        while (try_next()) {}
        for (size_t i = 0; i < len; i++) {
            NSEvent *e = what[i] == '|'
                ? [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1]
                : [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:@"x" charactersIgnoringModifiers:@"x" isARepeat:NO keyCode:7];
            [NSApp postEvent:e atStart:NO];
        }
        uint32_t counts = 0;
        size_t come = 0;
        for (int i = 0; i < 9 && come < len; i++) {
            shrike_watch_input(host, kind, true, true);
            has_ended = false;
            uint32_t n = 0;
            while (try_next()) n++;
            come += n;
            counts = counts * 10 + n;
        }
        watched = 0;
        buttons_down = 0;
        shrike_take_lost();
        return counts;
    }
}
// For the tests: some text was lost, or not.
void shrike_try_lose_text(bool is_lost) { texts = is_lost ? MOST_TEXTS + 1 : 0; }
// For the tests: whether it was told that a field has the keyboard.
bool shrike_try_in_field(void) { return has_field; }
// For the tests: how much of what the user saw is kept.
uint32_t shrike_try_seen(void) { return (uint32_t)seen_len; }

// For the tests: whether the window takes only what it has room for now.
bool shrike_try_watched(void) { return watched != 0; }

// For the tests: that many keys wait with macOS, with `moves` of the pointer behind each, when
// that begins to be watched. Each has other keys down than the one before when they are `mixed`.
// Answers in how many fetches `ui` got all of them, 256 times the
// most keys in one of these, and 65536 when one before the last said that it was all, or the
// last one did not, or something was lost.
uint32_t shrike_try_fetch(uint64_t host, uint32_t kind, uint32_t keys, uint32_t moves, bool mixed) {
    @autoreleasepool {
        try_watch(host, kind);
        settling = SETTLING;
        moved_with = 0;
        for (uint32_t i = 0, n = 0; i < keys; i++) {
            [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:@"x" charactersIgnoringModifiers:@"x" isARepeat:YES keyCode:7] atStart:NO];
            for (uint32_t k = 0; k < moves; k++) [NSApp postEvent:[NSEvent mouseEventWithType:NSEventTypeMouseMoved location:NSMakePoint(i, k) modifierFlags:mixed && n++ % 2 == 0 ? NSEventModifierFlagShift : 0 timestamp:0 windowNumber:0 context:nil eventNumber:0 clickCount:0 pressure:0] atStart:NO];
        }
        uint32_t fetches = 0, most = 0, seen = 0;
        bool is_wrong = false, is_all = false;
        while (!is_all && fetches < 200) {
            // As `shrike_watch_input` does each time.
            taken = 0;
            has_ended = false;
            last_drained = DRAINED_IDS;
            uint32_t now = 0;
            NSEvent *e;
            while ((e = try_next())) {
                if (e.type != NSEventTypeKeyDown) continue;
                now++;
                blood_ui_post_event(host, TRY_KEY, TRY_REPEAT, NSRightArrowFunctionKey, 0);
            }
            uint64_t out[4 * 64];
            blood_ui_poll(host, 0, out, 64);
            fetches++;
            seen += now;
            if (now > most) most = now;
            is_all = last_drained != DRAINED_IDS;
            if (is_all != (seen == keys && fetches > SETTLING)) is_wrong = true;
        }
        watched = 0;
        return fetches + most * 256 + (is_wrong || shrike_take_lost() ? 65536 : 0);
    }
}
// None when that is past `DRAINED_IDS`: then something may still wait.
uint32_t shrike_last_drained(void) { return last_drained; }
bool shrike_take_lost(void) {
    bool was = lost;
    lost = false;
    return was;
}

// There is no window in the tests, but they may press Escape.
static bool has_escape;
bool shrike_has_press(void) {
    @autoreleasepool { return (app_window || has_escape) && waits(PRESSES); }
}

// For the tests: has Escape wait in the queue of macOS, or takes it from there.
void shrike_try_escape(bool waits_there) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        has_escape = waits_there;
        while ([NSApp nextEventMatchingMask:NSEventMaskKeyDown untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES]) {}
        if (waits_there) [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:@"\x1b" charactersIgnoringModifiers:@"\x1b" isARepeat:NO keyCode:53] atStart:NO];
    }
}

// For the tests: does that without a window while a key waits in the queue of macOS, and
// hands on what is in there. Answers whether the mark had to wait for its turn.
bool shrike_try_mark(uint64_t host, uint32_t kind, uint32_t mark) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        // The queue is there only after somebody asked for it.
        (void)[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:NO];
        [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyUp location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil characters:@"x" charactersIgnoringModifiers:@"x" isARepeat:NO keyCode:7] atStart:NO];
        if (!waits(INPUT)) return false;
        queue_mark(host, kind, mark);
        bool had_key = false, waited = false;
        NSEvent *e;
        while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES])) {
            if (e.type == NSEventTypeKeyUp) had_key = true;
            else if (e.type == NSEventTypeSystemDefined && e.subtype == MARK) waited = had_key;
            [NSApp sendEvent:e];
        }
        return waited;
    }
}

// What there is to do once, as soon as there is a window.
void shrike_setup_window(uint64_t window, const uint8_t *name, size_t len) {
    ui_window = window;
    @autoreleasepool {
        NSMenu *menu = NSApp.mainMenu.itemArray.firstObject.submenu;
        if (menu) setup_menu(menu);
        // The View menu is the one that has full screen in it.
        for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
            if (!headings_item && top.submenu && [top.submenu indexOfItemWithTarget:nil andAction:@selector(toggleFullScreen:)] >= 0) setup_view_menu(top.submenu);
        }
        // The bundle has its icon from its Info.plist. The bare program, as it is
        // started from a terminal, would show a blank one in the Dock.
        NSImage *icon = NSBundle.mainBundle.bundleIdentifier ? nil : [[NSImage alloc] initWithContentsOfFile:@"assets/Shrike.icns"];
        if (icon) NSApp.applicationIconImage = icon;

        NSWindow *win = nil;
        for (NSWindow *w in NSApp.windows) if (!win && w.titlebarAppearsTransparent) win = w;
        if (!win) return;
        app_window = win;
        place_window(win, ns_str(name, len));
        // AppKit ignores double clicks on a transparent title bar unless told
        // otherwise. With this they do what the user has chosen in System Settings,
        // as on any other window. The property is not in the public headers, so it
        // is looked up first: without it nothing changes.
        SEL set = NSSelectorFromString(@"setTitlebarHandlesDoubleClickWhenTransparent:");
        if ([win respondsToSelector:set]) ((void (*)(id, SEL, BOOL))[win methodForSelector:set])(win, set, YES);
        ShrikeDrop *drop = [[ShrikeDrop alloc] initWithFrame:win.contentView.bounds];
        drop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [drop registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        [win.contentView addSubview:drop];
        listen_for_presses();
    }
}

// --- Numbers ------------------------------------------------------------------

// Writes `n` as `locale` does, or as the user has it set in System Settings when
// that is empty. The formatter is made anew each time, which takes microseconds:
// one that is kept would keep the settings it was made with.
uint64_t shrike_format_count(uint64_t n, const uint8_t *locale, size_t locale_len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSNumberFormatter *format = [NSNumberFormatter new];
        format.numberStyle = NSNumberFormatterDecimalStyle;
        if (locale_len) format.locale = [NSLocale localeWithLocaleIdentifier:ns_str(locale, locale_len)];
        NSString *text = [format stringFromNumber:@(n)];
        return [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > cap ? 0 : give(text, out, cap);
    }
}

// For the tests: what is allocated now, and the memory of this process as Activity
// Monitor shows it. That has also what was freed and is kept for later.
uint64_t shrike_heap_live(void) {
    malloc_statistics_t s;
    malloc_zone_statistics(NULL, &s);
    return s.size_in_use;
}

uint64_t shrike_memory_used(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &n) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}
