# pi-roam-shell

A native Emacs front end for **Pi Roam**, with Evil bindings and one live buffer per session. No browser, terminal emulation, ACP wrapper, or separate `pi` agent. The sessions are the same ones you can open in Roam. Roam owns the agents, tools, project folders, settings and persisted conversation history.

## Try it

With Doom and Pi Roam installed:

```sh
git clone https://github.com/winterka/pi-roam-shell.git ~/roam-shell
cd ~/roam-shell
emacs -nw -l ./doom.el -f roam-shell
```

Or in a running Doom, `M-x load-file RET ~/roam-shell/doom.el RET` then `M-x roam-shell`. To keep it, put this in `~/.config/doom/config.el`:

```elisp
(load! "doom" "~/roam-shell/")
```

No package installation or `doom sync` needed. Plain Emacs: `emacs -Q -nw -l ./roam-shell.el -f roam-shell`. Requires Emacs 29.1+ and a local Pi Roam distribution; tested with Emacs 30.2 and Pi Roam 1.12.0 on macOS.

**First turn:** `l` into a project, `s` to make a session or `l` to resume one. Press `i`, type, `C-c C-c` to submit. If the project has no default model, use `C-c C-m` to select one of the providers already available to that session.

## Markdown

Pi replies render as they stream, using the faces from your Emacs theme. Headings, emphasis, links, lists, inline code and fenced blocks are styled with `markdown-mode`. `C-c C-v` switches the current session between rendered text and source. The underlying text stays intact for copying. Tool calls appear separately with full, indented, syntax-highlighted JSON arguments. They stay valid JSON for copying, including escaped newlines inside command strings. Drafts, your sent prompts and tool results stay plain.

Doom's `:lang markdown` module supplies `markdown-mode`. Without it the shell falls back to plain text; install `markdown-mode` and press `C-c C-v` to enable rendering. To start in source view, set `(setq roam-shell-markdown nil)`. The renderer does not load images or run major modes named in code fences.

## Keys

| Where | Key | Action |
|---|---|---|
| Doom | `SPC o z r` | Browse from the root |
| Doom | `SPC o z s` | Switch open sessions via completion |
| Doom visual | `SPC o z a` | Append selection and file:line to a draft; **does not send** |
| Browser | `RET` / `l`, `^` / `h` | Open, up |
| Browser | `P`, `s`, `t` | Create project in a local folder, create session, list things living here |
| Browser | `gr` (plain: `g`) | Refresh status and ordering |
| Session | `i` / `C-c C-p` | Jump to draft; insert-mode Enter adds a newline |
| Session | Normal `RET` / `C-c C-c` | Submit, queuing a follow-up if busy |
| Session | `C-c C-s`, `C-c C-k` | Steer at the next step, stop the run |
| Session | `M-p`, `M-n` | Earlier/later local input, restoring the draft |
| Session | `C-c C-v` | Toggle Markdown / source |
| Session | `C-c C-m` | Model and thinking level |
| Session | `[m` / `C-c C-o` | Fetch up to 100 older entries |
| Session | `C-c C-u`, `C-c C-r` | Parent workspace, reopen main conversation |
| Either | `q` | Quit window; a buried session stays live |

`M-x roam-shell-compact` asks Roam to compact context. Killing a buffer releases its watch without stopping the agent. `M-x roam-shell-disconnect` ends this client's sign-in. Reopen buffers with `C-c C-r`. If an acknowledgement times out, refresh before resending: the original request may have reached the server.

## Local connection

`run` finds the installed Pi runtime and uses its bundled Node and modules. If more than one version is installed, set `PI_ROAM_RUNTIME` to the **absolute** folder containing `node/` and `pi-roam/`, e.g. via `(setenv "PI_ROAM_RUNTIME" "/absolute/path/to/runtime/hash")`. For a non-default Pi, set this after loading and before connecting:

```elisp
(setq roam-shell-command (list (expand-file-name "~/roam-shell/run") "--pi" "work"))
```

The bridge runs the local **owner** command `pi-roam login --link` (starts the selected Pi if needed, replaces any unconsumed owner link). It redeems the link on IPv4 loopback, holds its own bearer token in memory, and attempts to revoke that sign-in on exit. It neither reads browser storage nor passes credentials to Emacs. No listener or plugin is installed. Use only on a machine where you intend to act as the owner. Sending a prompt can run tools and incur model charges. Diagnostics: `M-x switch-to-buffer RET` then ` *roam-shell-log*` (leading space).

`roam-shell.el` exchanges newline-delimited JSON with `bridge.mjs` over pipes. The bridge uses Chord's WebSocket client and Roam's workspace, provider and conversation contracts. It sends committed history on change and coalesces streaming updates at 75 ms. Emacs waits for command acknowledgements, not for model turns. The bridge imports distribution internals, especially the provider picker; updates to Roam may require changes.

**Prototype limits:** local owner only, text-first main conversation, abbreviated tool results, manual workspace refresh. No provider setup, attachment uploads, subagent tabs, permission dialogs or interactive thing views yet. Drafts are in memory. Refreshing reloads the current history window. If another client changes the main conversation, refresh before sending.

## Tests

```sh
./test
./test -L ~/.config/emacs/.local/straight/repos/markdown-mode \
       -L ~/.config/emacs/.local/straight/repos/evil -l evil --eval '(evil-mode 1)'
```

Requires Python 3 for a loopback streaming model fixture. The script creates and removes a disposable `--dir` Pi. It exercises actual owner login, project/session creation, model selection, submit, partial and committed text, stop while idle, pagination and buffer reuse. Unit tests cover framing, draft preservation, undo, input recall and send failure. To run just those: `emacs -Q --batch -L . -l roam-shell-test.el -f ert-run-tests-batch-and-exit`.
