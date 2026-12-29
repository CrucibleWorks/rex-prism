# Rex notes

These notes describe behavior recorded for Rex 1.0.1 (API revision 31), not a compatibility guarantee for later versions. See the [Rex documentation](https://www.superlogical.com/rex/docs).

## Terminology and CLI

A session contains windows (tabs), and a window contains blocks (panes). The client is the app. CLI targets are `-s` for session, `-w` for window, `-b` for block, `-C` for client, and `-S` for server.

`rex do` runs an action or Lua script. `rex api ls`, `rex api describe`, and `rex api call` expose the server API. `rex config check --json` runs the config Lua and reports `actions`, `resume_rules`, and `diagnostics`; a load failure returns exit status 1. `REX_CONFIG` can select a different file for the check. `rex config reload` makes the running server load its config again.

Outside a Rex terminal, `rex` may not be on `PATH`. The app adds it inside its terminals. On macOS the executable is in `Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex`, usually under `~/Applications` or `/Applications`. Quote the path. Use `rex version`, not `rex --version`. `--autostart=false` prevents a CLI command from starting Rex.

## Servers and config

Each Rex server has its own config, actions, and workspaces. The [command palette](https://www.superlogical.com/rex/docs/reference/mac-actions#action-client-palette-toggle) (`Cmd+Shift+P` by default on macOS) follows the focused pane's server. Install Prism on the server that owns the panes to be themed. See [Remote sessions](../README.md#remote-sessions) for forwarded picker timeouts.

Quitting the app does not stop the server. Stopping the server ends running sessions and their processes. Restored sessions can return with the same session and block IDs. A new server process has a new `instance_id`; the watcher uses it to detect restarts.

`rex server status --json` and `rex whoami --json` do not report the server's config path. The typed `server.status` API reply includes `instance_id`, `config.generation`, and `config.hash`. Generation counts load attempts, including failures. The hash covers the config and modules it loaded, not just `init.lua`. For a changed `init.lua`, the installer looks for the same instance, a higher generation, and a changed nonempty hash after reload. This does not establish which file the server read.

## Config, actions, and scripts

- `rex.action` registers actions while the config loads. `rex.on` in `init.lua` does not receive events; handlers run in a script started with `rex do --all`. Prism uses a separate watcher for that reason.
- `rex.log` does not record messages from config or actions. Look for `warning` in an action result or after an error. The watcher has its own log.
- `rex.ui.pick` is available only inside an action and shows at most 2,000 items. `rex.sleep` is not available in config; `rex.after` is available in scripts.
- Rex runs Lua 5.1 in this version. `rex do -e` exposes `loadfile`, `loadstring`, `debug`, and `package`. Use Rex's config check to validate its config without needing a separate Lua executable.

A session label can change while the ID stays the same. Workspace tools that reopen by name can create a fresh session ID, so the saved label, not the old ID, can carry over the session theme. Renaming a session does not move the saved label entry.

`session.view` returns the session label and its windows, each with a label and layers of blocks. A layer has a `kind`; a `floating` one lies over the tab, as the rex-workspaces window does, and Prism does not count its panes as the tab's. The view holds only blocks in a window; `session.list_blocks` also lists detached ones. In Rex 1.0.1 and the 1.1 preview, `window_label_changed` and `session_label_changed` arrive before `session_view_changed` for the same change, so a view read in the handler can still have the old name. Prism reads it again until it shows the new one.

## Why Prism uses OSC

The `com.superlogical.terminal.set_theme` API can change server terminal state without a visible color change in the Mac app. This was also observed after taking ownership of the block with `session.own_block`. The Mac app does render OSC color sequences sent as terminal output, so Prism writes those to the pane's tty. See [How it works](how-it-works.md#terminal-colors).

The Rex “Shell icon theme: Use theme” setting follows the app theme. Pane colors do not change sidebar or tab icons.
