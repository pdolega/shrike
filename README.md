<div align="center">

# Shrike

<img src="assets/demo.gif" alt="Shrike demo: Musashi's shrike intro, then editing a Markdown note with live rendering and ⌘⇧O heading jump" width="720">

**Blazingly fast minimalistic Markdown editor for macOS, written in [Blood](https://blood-lang.org).**

Based on & inspired by [mostr/barkdown](https://github.com/mostr/barkdown)

</div>

There is no preview beside the text: the text is the preview. The block you are in shows its Markdown, everything else looks finished.

This is an early version. It is tested, but young, so keep a backup of texts you care about.

## What it does

- **Renders while you type:** headings, lists, tasks, quotes, tables, code, links, pictures and emoji (GitHub-flavoured Markdown).
- **Colours code** in Blood, C, Diff, JavaScript, JSON, Kotlin, Python, Rust, Shell, SQL, Swift, TOML, TypeScript and YAML.
- **Draws Mermaid diagrams:** flowcharts, sequence and state diagrams, and pies. Double-click one to edit its source, press Esc to see it again.
- **Several files in one window,** with a sidebar. Each keeps its place, selection and undo.
- **Search** in all open files, find and replace in one.
- **Rewrites selected text with AI** when you ask for it, through the Claude or Codex CLI you are signed in to. [How it works](#edit-with-ai).
- **Reading mode:** only the finished page. Links open with a click, tasks can still be ticked. Files you open start in it. Double-click to write there and press Esc to go back, or switch with Cmd+E. A new page starts in editing.
- **Light and dark, mono and serif,** text size and column width.
- **Careful with your text:** when another program changes the file, you decide whose version stays. Closing and quitting ask before unsaved text goes.

## Install

You need macOS 15 or newer on a Mac with Apple Silicon.

1. Download the zip from the [latest release](../../releases/latest) and open it.
2. Move `Shrike.app` to Applications.
3. Open it. **macOS blocks it the first time**, see below.

### macOS blocks the first start

Shrike is not registered with Apple, which costs a yearly fee. So macOS says that it could not verify the app, and offers only **Done** and **Move to Trash**. To allow it:

1. Click **Done**.
2. Open **System Settings → Privacy & Security** and scroll down to **Security**.
3. Next to the line about Shrike click **Open Anyway**. It is there for about an hour after you tried to open the app; if it is missing, open Shrike once more.
4. Confirm with **Open Anyway** and your password or Touch ID.

You do this once for each version you download. Or do the same in the terminal, which takes away the mark that macOS puts on downloads:

```sh
xattr -dr com.apple.quarantine /Applications/Shrike.app
```

Only do this for an app you trust. If you would rather not, [build it yourself](CONTRIBUTING.md#build-and-test): what you build is not blocked.

### Open Markdown files with it

Right-click a Markdown file in Finder and choose **Open With → Shrike**. To make it the usual one, choose **Get Info**, pick Shrike under **Open with** and click **Change All…**.

Files can also be dropped on the window or on the icon in the Dock.

### From the terminal

To open files from there, give the program inside the app a short name:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/Shrike.app/Contents/MacOS/Shrike ~/.local/bin/shrike
shrike notes.md ideas.md      # when ~/.local/bin is in your PATH
```

The prompt comes back at once. When Shrike is running already, its window takes the files.

## Using it

| | |
|---|---|
| Cmd+N, Cmd+O | New file, open files |
| Cmd+S, Cmd+Shift+S | Save, save as |
| Cmd+W | Close the file |
| Ctrl+Tab, Ctrl+Shift+Tab | Next and previous file |
| Cmd+[, Cmd+] | Back to where you were before a jump, and forward again |
| Cmd+1 | Show or hide the sidebar |
| Cmd+K | Command palette: type to find a command, with its shortcut, or an open file; Enter runs or opens it |
| Cmd+P | Search all open files, by name or by what they say |
| Cmd+Shift+O | List the headings of the file and jump to one; type to narrow them down |
| Cmd+F, Cmd+G | Find, next match |
| Cmd+R | Replace: Enter one match, Cmd+Enter all of them |
| Cmd+B, Cmd+I | Bold, italic |
| Cmd+J | Rewrite the selected text [with AI](#edit-with-ai): say how, then press Enter |
| Cmd+E | Reading mode |
| Double-click, Esc | Write where you clicked, back to reading |
| Cmd+Shift+L, Cmd+Shift+F | Light or dark, mono or serif |
| Cmd+=, Cmd+-, Cmd+0 | Text size |
| Cmd+/ | List all shortcuts, as they are set now |
| Shift+click | Select from the last click to here |
| Cmd+click | Follow a link while editing |

Good to know:

- **About Shrike** in the menu bar, under **Shrike**, tells which Shrike you are running. **Keyboard Shortcuts** in the same menu, or the keyboard at the bottom right of the window, lists the shortcuts with your own changes marked.
- In the sidebar `●` marks unsaved edits, `!` a file that another program changed as well.
- **Edits are saved by themselves when you move on** to another file or another app. `autosave = off` turns that off. Closing and quitting always ask.
- Three backticks open a code block and ask for its language: type it, Tab takes the suggestion, Enter goes on to the code. Down leaves the block.
- Click the strip over the code to pick another language. Any name can be typed there, also one without colours.
- Cmd+[ returns to the spot you left when you went to another file, followed a link, or jumped to a heading or to a match. A file you closed since is opened again. Typing and scrolling are not remembered.
- Links to Markdown files open beside the file they are in. Other files are shown in Finder, never run.

## Edit with AI

Select some text, press Cmd+J, write what should change ("make it shorter", "translate to German") and press Enter. The answer takes the place of the selection as one step, so Cmd+Z brings your text back.

Shrike has no AI of its own and asks for no key. It runs the command line program of [Claude Code](https://code.claude.com/docs/en/setup) or [Codex](https://developers.openai.com/codex/cli/) with the subscription you are signed in to there:

| | Version | Sign in, in Terminal |
|---|---|---|
| Claude | 2.1, from 2.1.358 on | `claude auth login`, with your Claude subscription |
| Codex | 0.180 | `codex login`, with ChatGPT |

With both installed Claude is used; `ai_provider` in the [settings](#settings) picks one, or turns this off. Only the programs that Anthropic and OpenAI signed are run, not one that npm wraps in a script. After a bigger update of a CLI, Shrike asks for a newer Shrike: options may mean something else there, so somebody has to try that first.

**What is sent.** Your instruction, the selected text and the whole document around it, so that the answer fits in. The bottom of the window says so, and to whom, while the prompt is open. Nothing goes out before you press Enter: no file name, no other file. What Anthropic or OpenAI keep is up to your account with them. Each request counts towards the limits of your plan.

**What it can do.** Return text, and only the selection is replaced. The program is started without tools, web search, plugins or your own instructions for it. On top of that macOS keeps it in a sandbox: it can start no other program, reads none of your files but its own settings and sign-in, and writes only there, to macOS' caches and to a temporary folder that is removed afterwards. It can reach any server over HTTPS, as macOS cannot limit that by name. Shrike stores neither the instruction nor the answer; the CLIs keep records of their own in `~/.claude` and `~/.codex`.

**Limits.** 32 KB selected, 256 KB for the document.

Esc cancels and leaves the text as it was. What was sent by then cannot be taken back, and may count towards your limits. After a minute without an answer Shrike gives up; `ai_timeout` changes that. When something goes wrong the prompt stays open with your instruction and says what to do, and nothing is tried again until you press Enter.

## Settings

They are in `~/.config/shrike/config`, or `$XDG_CONFIG_HOME/shrike/config`, which is read when Shrike starts. **Settings…** (⌘,) in the Shrike menu, next to the Apple menu, opens the file in your text editor, and makes one that lists the general settings if there is none. Save it there and choose **Reload Configuration** in the same menu: the new settings apply at once, and open files stay as they are.

What you change in the window is written there too; your own lines and comments stay as they are. One `name = value` a line, `#` starts a comment:

```ini
font = serif
autosave = off
next_file = cmd+shift+]
zoom_reset = none          # no shortcut
```

<details>
<summary>All settings and shortcuts</summary>

| Name | Default | |
|---|---|---|
| `tabs` | `off` | `on` shows tabs from the second file on |
| `sidebar` | `auto` | `on`, `off`, or `auto`: from the second file on |
| `sidebar_width` | a quarter of the window | 100 to 2000 points, never more than half of the window |
| `theme` | `dark` | or `light` |
| `font` | `mono` | `serif` sets the text in Literata; code stays mono |
| `width` | `auto` | of the text: `auto`, `narrow`, `wide` or `full` |
| `zoom` | `100` | 70 to 200 percent |
| `mode` | `read` | how a file you open starts: `read` or `edit`. A blank page always starts in edit. Switching an opened file, with Cmd+E or otherwise, is remembered |
| `autosave` | `on` | `off` saves only with Cmd+S |
| `ai_provider` | `auto` | who [edits with AI](#edit-with-ai): `claude`, `codex`, `off`, or `auto`: Claude if it is installed, else Codex |
| `ai_timeout` | `60` | 5 to 180 seconds to wait for an answer |
| `ai_claude_model`, `ai_codex_model` | `default` | the name of a model, or `default`: the usual one of the CLI |
| `ai_claude_bin`, `ai_codex_bin` | `auto` | the full path of the program, when it is not in `~/.local/bin`, `/opt/homebrew/bin` or `/usr/local/bin` |
| `next_file`, `previous_file` | `ctrl+tab`, `ctrl+shift+tab` | |
| `go_back`, `go_forward` | `cmd+[`, `cmd+]` | |
| `new_file`, `open_file`, `close_file` | `cmd+n`, `cmd+o`, `cmd+w` | |
| `save`, `save_as` | `cmd+s`, `cmd+shift+s` | |
| `toggle_sidebar` | `cmd+1` | |
| `command_palette` | `cmd+k` | |
| `search_files` | `cmd+p` | |
| `jump_to_heading` | `cmd+shift+o` | |
| `find`, `replace` | `cmd+f`, `cmd+r` | |
| `ai_edit` | `cmd+j` | set it to other keys or `none` before you give `cmd+j` to something else |
| `toggle_reading` | `cmd+e` | |
| `toggle_theme`, `toggle_font` | `cmd+shift+l`, `cmd+shift+f` | |
| `zoom_in`, `zoom_out`, `zoom_reset` | `cmd+=`, `cmd+-`, `cmd+0` | |
| `keyboard_shortcuts` | `cmd+/` | gives way when you set `cmd+/` for something else |

A shortcut is `cmd`, `ctrl`, `opt` and `shift` with a character, `f1` to `f12`, `plus`, or `tab`, `enter`, `escape`, `space`, `backspace`, `delete`, `home`, `end`, `pageup`, `pagedown`, `left`, `right`, `up`, `down`. Keys that type, edit or belong to macOS cannot be taken, and two commands cannot share one.

Nothing in the file can keep Shrike from starting: a wrong line is named at the bottom of the window and its setting keeps the default. The same goes for reloading. A file that cannot be read at all changes nothing then.

</details>

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) explains how to build and test it, how the code is laid out and where new things go.

## Thanks

Shrike stands on ideas and implementation from others:

- [Barkdown](https://github.com/mostr/barkdown), for the entire idea and most of the work, I've just added minor changes.

It is written in [Blood](https://blood-lang.org), whose packages draw the window and read the Markdown.

## Licence

[MIT](LICENSE). The bundled fonts, [IBM Plex Mono](assets/fonts/OFL.txt) and [Literata](assets/fonts/OFL-Literata.txt), have the SIL Open Font License. The app contains parts of Blood, which is [MIT](assets/licenses/Blood.txt) as well.
