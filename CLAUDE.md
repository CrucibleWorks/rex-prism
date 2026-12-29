# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Working on Prism

Use the [contribution guide](CONTRIBUTING.md) for branches, pull requests, and the full offline suite. Maintainer development uses separate local Git worktrees; contributors can use a regular clone. The macOS installer symlinks the module into the Rex config, so never edit from the linked checkout or install from a temporary worktree.

## Focused offline checks

Run from the repository root:

```sh
# One named logic case, plus the two pseudo-terminal cases when available
env -u PT_MODULE_DIR PT_CASES=precedence ./test/module_logic.sh

# Config load and action registration, without a running server
env -u REX_KIT_LIVE_SMOKE ./test/module_check.sh

# Installer fixtures, not a real install
./test/install_test.sh
```

Use `./test/module_logic.sh --list-cases` to list ordinary cases without running Rex. The test runner changes directories, so use an absolute `REX_BIN` if setting one. Check for `SKIP`, not just the exit status. Never test against a real home, service, or session. Even `install.sh --dry-run` executes configuration Lua; leave the live smoke disabled.

## How a theme reaches a pane

Read [Rex notes](docs/rex-notes.md) before changing `lua/pane-theme.lua`. The module runs in two processes:

- `setup()` registers five actions on config load. Forward remote actions to the owning server before looking up a process or tty. A forwarded picker can outlast the 10-second reply deadline; a timeout does not tell you whether the action ran.
- `watch()` runs under `rex --autostart=false do --all`: config Lua does not receive the events needed for inheritance and recovery. macOS uses launchd; the [experimental FreeBSD profile](freebsd/README.md) uses a separate service.

Both processes must select the same store. Precedence is pane ID, tab (session label and tab label), session ID, then session label. A tab entry counts only for a tab with one terminal and a name no other tab in the session has, and never for panes brought back by a server restart. Floating terminals have no tab and do not split one. A session change clears pane overrides and the tab entries under its label. Default forgets a choice; a reset pane can inherit again. Writes are atomic per entry, not per session. Don't prune on close events or partial listings: Rex can restore IDs.

Prism sends OSC color sequences to a verified tty because the server theme API did not visibly change colors in the Mac app. Preserve the target and saved-choice rechecks around process lookup. The picker shows a remembered choice, not colors read back from the terminal.

Read [installer ownership and migration](docs/how-it-works.md#ownership-and-migration) before changing the loader. Preserve the literal `rex-kit` markers, action IDs, watcher label, and store paths. Guard `require` so a broken module doesn't disable unrelated configuration, but let `setup()` errors surface.
