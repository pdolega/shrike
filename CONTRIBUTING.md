# Contributing

Bug reports and small fixes are welcome. For anything bigger, open an issue first, so that no work is wasted.

For a bug, the text you had, what you pressed and what happened instead are the most useful.

## Build and test

You need macOS 15 or newer on Apple Silicon, the Xcode Command Line Tools 16.3 or newer and [Blood](https://github.com/anomalyco/blood#get-started) 0.0.25. Blood changes a lot between versions, so `toolchain` in `package.blood` names the one to use: whichever `blood` you have switches to it by itself in this folder, once it is installed.

```sh
blood toolchain install 0.0.25  # once
blood pkg fetch                 # the packages in package.lock
blood check                     # types and ownership
blood lint                      # should report nothing about Shrike's own files
blood test                      # everything, or one folder: blood test document
./build.sh -o Shrike            # with a capital S, the name the Dock shows
./bundle.sh                     # Shrike.app
```

`build.sh` is `blood build` that also puts the commit and the date into the program, for its About panel. After a plain `blood build` that says "not recorded".

Do not build while tests run: the tests get refused.

To try a change without touching the Shrike you write with, give it a config of its own. That also makes it a separate instance; without it, your running window takes the files.

```sh
XDG_CONFIG_HOME=/tmp/shrike-dev ./Shrike docs/qa/01-kitchen-sink.md
```

`docs/qa` has files with every kind of block to look at.

## How it works

A key or click becomes a message (`view/msg.blood`), the message changes the state (`app/update.blood`), and the page is drawn again from the state. A message never touches the disk itself: it queues a `Work`, which the window loop does afterwards (`app/work.blood`). So most of the app can be tested without a window or a disk.

## Modules

Each folder is one namespace (`shrike.<folder>`). A module only uses the ones above it.

| Module | What it knows |
|---|---|
| `source` | Raw Markdown text: lines, line markers, inline pairs, links |
| `blocks` | The parsed document, through the `md` package. Every run of text knows its place in the source |
| `paths` | File paths, files on disk, and what link targets mean |
| `config` | The settings, the commands and their shortcuts, and the config file |
| `ai` | Rewriting text with the Claude and Codex CLIs: where they are, their arguments, what is sent, and what of their output is an answer |
| `document` | The document: its text, the editor on one block, typing, moving, undo, find, its file |
| `layout` | Styled words, wrapping, and mapping points back to source |
| `pictures` | Which picture files are needed, and reading them |
| `state` | The open files, everything else the window shows, and the work queued for the loop |
| `view` | Drawing the state, and turning input into messages |
| `app` | What messages and commands do, scrolling, files and dialogs, closing and quitting, the window loop |

`blood map --deps` shows the dependencies and must list no cycle between them. Tests sit beside the module they cover and share the helpers in `document/notation_tests.blood` and `app/desk_tests.blood`.

What Blood's `ui` package does not offer on macOS is in `app/mac.m`: the added menu items, one window for all files, dropped files, and what the user has set in System Settings. `app/main.blood` declares its functions, all named `shrike_*`. `app/child.m` runs the AI programs: it checks who signed them, shuts them in a sandbox, and ends them when time is up or the user cancels.

The tests never call a real AI program. `app/fixtures` has scripts that stand in for them, so no sign-in is needed.

## Where new things go

- **A command**: a line in `Command`, one in the table under it for its names and its shortcut (`config/shortcuts.blood`), its place on the page of shortcuts if it has one (`shortcut_groups` in `view/shortcuts.blood`), and what it does in `app/commands.blood`.
- **A setting**: a field in `Config`, a line in `SETTINGS`, and one each in `set` and `value` (`config/config.blood`). When the window changes the field, it is written to the file by itself.
- **Something that needs the disk or a dialog**: a case of `Work` (`state/app.blood`), done in `app/work.blood`.
- **Support for a newer Claude or Codex CLI**: its arguments and output are in `ai/claude.blood` and `ai/codex.blood`, the version that was tried in `Provider.tried` (`ai/provider.blood`). Before you raise that, check with made-up text that the CLI still reports no tools and does not know what your own `CLAUDE.md` or `AGENTS.md` says. An event or field that is not known makes the answer unusable on purpose.
- **Something only macOS can do**: a `shrike_*` function in `app/mac.m`, and its line in `app/main.blood`.
- **A language for code**: Blood's `syntax` package does the reading, `layout/tones.blood` gives each piece of code its tone, and `tone_ink` (`view/theme.blood`) its colour. Colours come after the layout, so they never move anything.
  The list to pick from, with other names for each language, is in `state/languages.blood`; the strip over the code is drawn in `view/strip.blood`.
- **A new kind of block**, as diagrams are: a case of `Node` and of `Kind` (`blocks/tree.blood`), made in `blocks/parse.blood`, put away and taken out again in `blocks/pack.blood`, and drawn by `Pen.render` (`view/rendered.blood`).

- **Anything drawn that a click has to find again**: note it inside `noting` (`view/rendered.blood`), not in a plain `v.col` or `v.row`. `ui` draws the page once more to answer a click, and leaves out what those hold.
- **Diagrams**: Blood's `mermaid` package reads them and places everything; `view/diagram.blood` gives it the page's inks and paints the result.
  More kinds come with a newer Blood.
- **The icon**: `assets/icon.svg`, and `assets/icon-small.svg` for the 64 px picture in `assets/Shrike.icns`. That file has no 16 and 32 px pictures on purpose: macOS 27 puts those on a grey plate. Without them it scales a larger one down.

## The website

`site/` is [shrike.md](https://shrike.md). It is no part of the app, and a push to `main` that changes it puts it online. [site/README.md](site/README.md) tells how to run, test and set it up. Commit changes to it as `docs`: `feat` or `fix` would make a release of the app.

## Before you send a change

- A bug fix comes with a test that fails without it. Tests press keys and click in a page without a window (`app/desk_tests.blood`), or write edited text as `on‸e`, with `«…»` for a selection (`document/notation_tests.blood`).
- Nothing the user wrote may get lost: look at undo, at files that other programs change, and at line ends.
- The config file belongs to the user. Only values change in it.
- Names of test helpers are shared by all test files, so a second one of the same name is refused.
- Keep it simple. An `enum` and a `match` do more here than an abstraction for later.

## Checks on GitHub

Every push to any branch runs `blood check`, `blood lint`, `blood test` and `./bundle.sh` on GitHub's `macos-15` runner (`.github/workflows/ci.yml`). A pull request shows the run of its last push; one from a fork or from release-please gets its own (`ci-no-push.yml`). The title is checked too. There is no runner to set up: the job installs the Blood that `.github/actions/verify/action.yml` names. For another Blood version, change it there, in `package.blood` (`blood toolchain use`) and under [Build and test](#build-and-test), and run `blood pkg update`.

In a private repository these runs use up the macOS minutes of the plan. A new push to a branch stops its older run, but on `main` each push gets a full one.

## Commit messages

Commits on `main` follow [Conventional Commits](https://www.conventionalcommits.org): `type: what changed`, like `fix: keep the caret in place after undo`. The changelog and the next version are made from them.

| Type | For | Next version before 1.0 |
|---|---|---|
| `feat` | Something new for the user | 0.2.0 |
| `fix`, `perf`, `revert` | A bug fixed, something made faster, a change taken back | 0.1.1 |
| `feat!`, `fix!`, or a `BREAKING CHANGE:` line at the end | The config file or how something works changes | 0.2.0 |
| `docs`, `refactor`, `test`, `build`, `ci`, `style`, `chore` | Everything else | No release |

Pull requests are squashed, so the title of a pull request becomes the commit. It is checked.

## Making a release

Versions follow [SemVer](https://semver.org), as Blood's own packages do. [release-please](https://github.com/googleapis/release-please) keeps a pull request open with the next version in `package.blood` and the new part of `CHANGELOG.md`.

1. Merge that pull request. This makes the tag, like `v0.3.0`, and a draft release that only maintainers see.
2. Go to **Actions → Release → Run workflow** and click **Run workflow**, or run `gh workflow run release.yml`. It takes the draft, checks, lints and tests its tag, packs the app with `./bundle.sh zip`, attaches the zip and its SHA-256, and publishes the release.
3. Try the zip as a stranger would: download it in a browser, so that macOS checks it.

Until the job is through, "latest release" stays the previous one, so nobody finds a release without an app. If it fails, the draft stays: run it again. With several drafts, give it the tag of the one you mean.

Shrike calls itself a released build only when it is packed from the version's tag with nothing changed. The job publishes nothing else. By hand it is the same: check out the tag, `blood lint`, `blood test`, `./bundle.sh zip`, then `gh release upload` and publish the draft.

A repository needs this once, for release-please to work:

- **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests** is on.
- The tag of the version in `.release-please-manifest.json` exists, so that the next changelog starts after it.

The checks of release-please's own pull request wait until you approve them in it, because GitHub holds what its token starts.

By contributing you agree that your work is under the [MIT licence](LICENSE).
