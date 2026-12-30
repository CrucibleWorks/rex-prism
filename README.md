<img align="left" src="docs/assets/prism.svg" width="40" height="40" alt="">

# Prism for Rex

**Give each Rex pane its own theme, or set one for the whole session.**

[Pane demo](#pane-themes) · [Session demo](#session-themes) · [Install on macOS](#install-on-macos)

Prism leaves Rex's global theme, sidebar, and tab icons alone. It is an independent community project, not affiliated with Superlogical.

macOS is the primary platform. There is also an [experimental FreeBSD 14.3 profile](freebsd/README.md) for an existing self-managed personal Rex server already running as root. It is not a recommendation to run Rex as root.

## Pane themes

![Setting pane themes and reusing a favorite](docs/assets/pane-themes-and-favorites.gif)

On macOS, focus a pane, press **Cmd+Shift+P** to open the command palette, type `pane`, and pick a theme with **Pane: Set Theme…**.
Use **Pane: Add Theme to Favorites** to star the pane's current theme, then pick that starred theme for a new pane.

## Session themes

![Purple Rain applied to two tabs and inherited by a third](docs/assets/session-themes.gif)

Choose **Session: Set Theme…** to apply a theme to every terminal pane across the session's tabs and clear pane overrides. With the watcher running, new splits and tabs inherit the theme.

## Install on macOS

You need [Rex](https://www.superlogical.com/rex/docs/installation), Git to clone and update, and the macOS tools `launchd`, `plutil`, and `/usr/bin/lockf` with descriptor support. No third-party Rex modules or theme apps are required. Prism finds the themes bundled inside Rex.app and can also find themes from a local Ghostty installation. Prism ships no vendor palette.

Clone into a permanent location and review the installer before running it:

```sh
git clone https://github.com/CrucibleWorks/rex-prism.git &&
  cd rex-prism
```

**The dry run executes your Rex config Lua. It is not a sandbox.** It does not apply the installer plan, but config code can still reach real files through absolute paths or the staged module symlink. Preview the changes:

```sh
./install.sh --dry-run
```

Review the plan and any diagnostics before you install:

```sh
./install.sh
```

The installer links `~/.config/rex/pane-theme.lua` to the module in this checkout, adds a managed setup to `~/.config/rex/init.lua` if needed, and installs a launchd watcher. It checks the config before and after applying changes and attempts to reload a running Rex server. Keep the checkout in place while it is linked. The installer looks for `rex` on `PATH` and in the usual Rex.app locations; set `REX_BIN` to the executable path if needed. If the installer refuses the config, see [Installer checks and rollback](docs/how-it-works.md#installer-checks-and-rollback) rather than forcing changes.

### Moving an existing installation

Back up your Rex config, watcher configuration, and data, including `pane-themes.d/` and any legacy `pane-themes.json`. Run `./install.sh status` and `./install.sh --dry-run` from the new checkout and check which module link, config, and watcher the installer plans to change. It can replace a link to another checkout, but do not assume the install will succeed or override safeguards. Keep the old checkout while anything still links to or loads it. Confirm the new link and watcher state after installing. Do not delete the store to migrate: its path and format are unchanged.

## Actions

Open the Rex command palette and choose an action:

| Action | ID | What it does |
| --- | --- | --- |
| Pane: Set Theme… | `pane_theme` | Sets and remembers a theme for the focused pane, and for its tab's name when the tab has one terminal pane and no other tab in the session has that name. |
| Session: Set Theme… | `session_theme` | Sets a theme for the session, clears its pane and tab themes, and lets new panes inherit it. |
| Pane: Add Theme to Favorites | `pane_theme_favorite` | Adds the pane's current known theme to the favorites near the top of the picker. |
| Pane: Remove Theme from Favorites… | `pane_theme_unfavorite` | Removes a favorite without changing any pane colors. |
| Pane Theme: Restart Auto-Apply | `pane_theme_watch_restart` | Restarts the watcher, not the Rex server. |

Reopen the pane picker to see an available saved theme at the top: **Current · pane** for a pane override, **Current · tab** for a match by tab name, **Current · session** for a match by session ID, or **Current · session name** for a match by name. The label shows what Prism remembers, not colors detected in the terminal.

Choose **Default** to reset colors and forget the choice at that scope. A pane reset does not remove the session theme; the pane can inherit it again later. To clear the session theme and its pane overrides together, choose **Default** in the session action. Check the action result if a choice could not be saved or applied.

The first four actions accept an explicit `theme` argument without opening a picker or inferring the current theme. The restart action takes no argument. Theme IDs are `default`, `rex:<id>`, and `ghostty:<name>`. For example, to reset the selected pane from a Rex terminal:

```sh
rex do pane_theme theme=default
```

### Remote sessions

If you have several Rex apps connected to the same server, the picker can appear on another device. [Rex asks connected apps](https://www.superlogical.com/rex/docs/customize/custom-ui#which-apps-are-asked) and uses the first answer.

Install Prism on the Rex server that owns the pane, not just on the Mac displaying it. Actions forward to that server, including watcher restart, because the pane's terminal device and saved state are on that machine. A forwarded picker can outlast the 10-second reply timeout while you are choosing. A timeout does not confirm whether the action ran. Dismiss any still-open picker and check the pane and its saved choice before sending another action. Use an explicit `theme` argument with a theme ID available on the owning server to avoid waiting for the remote picker; do not retry blindly.

## Status, update, and uninstall

```sh
./install.sh status
```

Status reports the module link, Rex config references, watcher registration, and caller's store. Its offline module load check runs only for a link that resolves to this checkout. It does not run your `init.lua`, confirm watcher health, or prove that the server and watcher use the same store.

To update the linked checkout, use a fast-forward-only pull and review a new dry run:

```sh
git pull --ff-only &&
  ./install.sh --dry-run
```

A pull can change the linked module immediately. After reviewing the plan, run `./install.sh` again to reload a running server and start or restart the watcher.

To reverse the install, preview with `./install.sh uninstall --dry-run` (the Lua caveat still applies), then run:

```sh
./install.sh uninstall
```

Uninstall leaves saved themes, favorites, legacy data, and backups in place. It removes the managed setup and, when checks allow, this checkout's module link and the watcher. Custom config references can keep the link and watcher in place; verify status before deleting the checkout. Use **Default** first if you want to reset colors in running panes. See [Uninstall checks](docs/how-it-works.md#uninstall-checks).

## Contributing

See the [contribution guide](CONTRIBUTING.md) to report a bug, submit a pull request, or run the offline tests. For suspected vulnerabilities, use the [private reporting instructions](SECURITY.md).

## Limits and reference

- App restarts do not normally clear pane colors. A Rex server restart does; the watcher tries to restore remembered themes. Colors set outside Prism are not tracked.
- Rex themes supply 16 ANSI colors. Ghostty themes can supply a full palette; their cursor-text color is not applied.
- A workspace closed and reopened under the same session and tab names, for example with rex-workspaces, gets its pane themes back for tabs with one terminal pane and a name no other tab in the session has. Split tabs and tabs sharing a name reopen in the session theme, if one was saved under the session name, or in default colors. Floating terminals do not count as panes of a tab.
- A workspace opened right after a Rex server start, before the watcher runs, opens without its tab themes that time. They stay saved unless you split the tab; close and reopen the workspace to get them.
- Prism keeps the theme of an old tab name. A new tab opened under that name in a session of the same name gets it; choose **Default** in that tab to forget it.
- Two open sessions with one name share the themes of their tab names. A theme you reset in one can be saved again from the other, and shows up when a workspace of that name is opened later. Splitting a tab in one also forgets the theme saved for the other's tab of that name.
- [How it works](docs/how-it-works.md) covers the store, watcher, installer, and troubleshooting. [Rex notes](docs/rex-notes.md) explains the relevant Rex behavior. See also the [changelog](CHANGELOG.md).

## License

Prism is available under the [MIT License](LICENSE). Rex, Ghostty and their themes are not included and have their own licensing terms.
