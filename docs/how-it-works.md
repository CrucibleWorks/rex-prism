# How Prism for Rex works

## Terminal colors

Prism uses terminal color sequences (OSC) instead of Rex's `set_theme` API because the Mac app draws the sequences but did not draw the API change in the tested version. See [Rex notes](rex-notes.md#why-prism-uses-osc).

The module looks up the pane terminal's child process, usually the shell, or the foreground process when there is no child. It checks the tty name and opens the device in a child process, then verifies that the process still uses that tty. It sends resets (OSC 104, 110, 111, 112, 117, 119) before foreground (10), background (11), cursor (12), selection colors (17, 19), and palette (4). It reports open, tty check, write, and timeout failures.

The write has a 2-second timeout so a paused terminal (Ctrl-S) cannot block the action or watcher indefinitely. A timed-out write can leave a partial theme. Resume output with Ctrl-Q before trying again. The watcher does not immediately retry that write; during restart recovery it can keep recovery open for the next watcher start.

Colors live in the running terminal, not in the app's global theme. They can survive an app restart, `reset`, or a redraw, but the watcher must reapply them after a Rex server restart. Prism does not track colors set by other programs. Rex themes supply only the 16 ANSI colors; colors 16 through 255 stay at their defaults. When available, a full Ghostty palette is applied, but Ghostty's cursor-text color is not.

## Themes and picker

Prism discovers `themes.json` inside the installed Rex.app and optionally reads local Ghostty theme files from Ghostty.app or standard `ghostty/themes` directories. It ships no vendor palette. Override the sources with `sources.json` in the store. Theme IDs are `default`, `rex:<id>`, and `ghostty:<name>`.

The picker lists the current known theme, starred favorites, Default, Rex themes, then Ghostty themes, without duplicates. Rex limits the picker to 2,000 items. Favorites sort newest first, then by encoded key on a tie. Adding a favorite already on the list leaves it in place. Default is always offered and cannot be favorited.

Read `warning` in the action result or after an error for trouble with sources, saved themes, the store, session labels, or the picker. A cancelled picker returns nothing unless it has a warning. The watcher logs its own diagnostics and deduplicates repeated warnings for individual entries.

## The store

Each process selects a legacy file path in this order: nonempty `REX_PANE_THEME_STORE`, `$XDG_CONFIG_HOME/rex/pane-themes.json` when `XDG_CONFIG_HOME` is absolute, or `~/.config/rex/pane-themes.json`. Prism replaces a trailing `.json` with `.d`, or appends `.d` otherwise. Relative overrides depend on the process's working directory, not on the checkout.

Auto-apply needs the server and watcher to select the same store. For a nonstandard path, successful local store actions can return `store_notice`, and the watcher logs the selecting variable at startup. This notice names the variable, not its value. It does not detect a mismatch or move any data. `Store (caller)` in status describes only the shell that ran it.

```text
pane-themes.d/
  panes/<key>          block ID -> theme ID
  session-ids/<key>    session ID -> theme ID
  sessions/<key>       session label -> theme ID
  tabs/<key>/<key>     session label / tab label -> theme ID
  favorites/<key>      theme ID -> ordering stamp
  server-instance     last completed Rex server instance ID
  recovered           in-progress restart recovery journal
  legacy-imported.json  exact copy of the legacy file imported
  sources.json        { "rex_themes": "<file>", "ghostty_themes": "<directory>" }
  .tmp/               pending writes
```

Entry files contain a value and newline; the reader strips only the final newline and an optional preceding `\r`. Keys percent-encode bytes outside `a-z 0-9 _ -`, so `rex:t1` is `rex%3At1` and `Work` is distinct from `work` on case-insensitive disks. An encoded key over 240 bytes is refused; for a tab entry this applies to each of its two names. Older Prism versions ignore `tabs/`. Favorite stamps are whole numbers from 0 to 4102444800; an invalid saved stamp warns and sorts as zero. The module writes `sources.json` only on import.

**Precedence:** pane ID, then tab, then session ID, then session label. Panes brought back by a server restart skip the tab step. A missing or empty entry is absent. Pickers can fall back past an unreadable entry with a warning; the watcher and the Set Theme actions' final checks do not treat unreadable deciding entries as absent. A session theme is saved by ID and, when possible, by label. Sessions sharing a label can inherit the same theme. A long label or failed lookup can leave only the ID entry; a failed lookup on reset can leave the label entry in place. Check the result before relying on a theme carrying over to a workspace reopened under the same label.

**Tabs:** a pane theme is also saved under the session name and tab name, because a workspace reopened by name has the same names but new IDs. Prism uses a tab entry only when both names are set, the tab holds exactly one terminal pane, and no other tab in that session has the same name. Otherwise it does not use or save one: a split tab, or two tabs with one name, reopens in the session theme or default colors. Floating terminals do not count: one over a tab, such as the rex-workspaces window, does not split it, and a theme picked in one is saved for that pane only. Splitting a tab removes its entry; when one pane is left, the watcher saves that pane's own theme again, if it has one. The result of `pane_theme` has a `tab` field when a tab entry was saved or forgotten. A tab that cannot be read, a name that is too long, or a failed tab save is a warning; the pane choice still stands. Entries for old names stay, so a new tab opened under a remembered name gets that theme. Sessions sharing a label share their tab entries: while two are open, a tab theme forgotten in one can be saved again from a pane in the other, and a workspace opened later under that name gets it; a tab split in one also removes the entry of the other's tab of that name.

**Default:** resetting a pane forgets its override and its tab's entry, also in a split tab, and writes terminal defaults once. It can pick up its session theme on a later auto-apply. Setting a session theme clears the session's pane overrides and every tab entry under its name before painting; resetting the session also forgets its saved session choices. Neither operation promises a simultaneous change across all panes.

**Writes and results:** a write publishes one entry by rename from a unique file in `.tmp/`. Forgetting removes it. There is no store lock; for one entry the later operation wins. A pane theme saves the pane entry, then the tab entry. A reset clears the tab entry both before and after the pane entry, and a session change does the same around its pane entries, so the watcher does not bring back a forgotten theme it was copying at that moment. A tab renamed just while its pane is reset can keep the theme under its new name. A session change also forgets the tab entries before it lists the panes to clear, so it includes a pane that opens meanwhile. When the watcher takes back an entry it made, it moves the file aside and checks it first; a newer choice is put back. Session changes are not transactional, and a saved choice can outlast a failed paint. After finding the tty, the Set Theme actions recheck the pane entry and, unless a new pane override was saved, the session ID entry. They do not recheck label entries. A detected newer choice goes in `skipped`; an unreadable deciding entry prevents the write. The final check and tty write are not atomic, so a concurrent action can still be overwritten on screen. In a session result, `applied` is the chosen theme, `blocks` lists panes actually written, and `note` or an error reports a persistence failure. A skipped pane action does not claim to have applied, remembered, or forgotten the theme.

**Legacy import:** if the store directory does not exist, Prism can import an existing `pane-themes.json` on first access, staging the new store before renaming it into place. It preserves the original and records an exact copy in `legacy-imported.json`. It reports skipped entries and preserves imported favorite order. A parse failure is reported and may leave a `.corrupt-<time>` copy. Changes to the legacy file after import, or a missing imported copy, are reported, not imported over the current store. Do not create an empty store directory if you still need the import. Back up both forms during migration. Saved pane, session, and favorite entries are not automatically pruned; Rex can restore IDs after a move, undo, or restart.

## The watcher

On macOS, a launchd job with label `local.rex.pane-theme-watch` uses a plist in `~/Library/LaunchAgents/`. It runs `rex --autostart=false do --all`, prepends `~/.config/rex/?.lua` (with the home directory expanded) to the Lua search path, and calls `require('pane-theme').watch()`. Unlike in managed `init.lua`, this `require` is not guarded. The watcher never starts Rex. launchd can retry an exited watcher while `~/Library/Application Support/rex/server.sock` exists, with a 10-second throttle. The watcher log is `~/Library/Logs/rex-pane-theme-watch.log`; Prism does not rotate or cap it.

**New panes:** the watcher queues events while checking for a server restart. A block in the initial listing can still have a new event, and a pane moved during startup can look new. The watcher polls for later panes in new and restored sessions. Failed listings, unreadable entries or labels, unavailable themes, and terminals not yet ready get bounded retries. A failed listing is not an empty session. A pane whose program exited is not retried. Only recognized `not_found` or `session_not_found` error codes count as closure, not arbitrary error text. The watcher rereads the saved choice after finding the tty and again if it had to fetch the label. There is still a race before the terminal write; reapply the intended theme if needed.

**Tab themes:** when a new pane has no entry of its own and its tab has one, the watcher first creates the pane entry, without replacing one that appeared meanwhile, and checks the tab entry again. If the tab entry changed, it takes its own pane entry back and looks again. From then on the theme belongs to the pane and survives renames, splits, and server restarts. If the session view cannot be read, the watcher retries and does not fall back to a session theme.

**Keeping names in step:** the watcher makes the tab entry equal to the pane entry for each qualifying tab whose pane has one, and removes the entry of a split tab whose name no other tab in the session has. It does this when it starts, which covers themes picked before this feature, and for one session when a tab or the session is renamed or a pane appears or closes. It waits until Rex's session view shows the change, for up to about 5 seconds. A rename that never shows up is logged; a pane that never does, such as a detached one, is left out. Panes that open or close together share one check; an entry of a split tab is removed on the first view that shows the split, without waiting for the other panes. This never paints a pane and never holds up restart recovery.

**Restart recovery:** a missing or changed `server-instance` starts recovery. In addition to the initial listing, two passes are scheduled after configured delays of 3 and 10 seconds to catch restored panes. These are not completion deadlines. `recovered` journals the instance ID and handled block IDs, including blocks with no remembered choice. The initial listing and the two passes never take a theme from a tab name: a pane that got its theme that way already owns it, so the entry would be another pane's. Sessions and panes announced as new while the watcher starts or recovery runs still use their tabs. A workspace opened after a server start but before the watcher runs cannot be told from a restored one: it opens without its tab themes that time, and the saved entries stay for the next. A watcher resuming recovery on the same instance skips recorded blocks if the journal is readable. Closed or exited panes do not block completion and are not journaled. The watcher saves the instance only after both passes succeed and no unresolved work remains, then removes the journal. A timeout, exhausted retry, stopped watcher, or failed journal write can lead to another attempt or repaint at next start. If the store cannot be opened after retries, the watcher skips the restart check and still handles queued events. A watcher restart with an already saved instance does not itself repaint existing panes.

## Installer checks and rollback

### Ownership and migration

The macOS installer links `~/.config/rex/pane-theme.lua` to the checkout and uses this managed stanza in `init.lua`. The old literals are for install and upgrade compatibility:

```lua
-- rex-kit:begin pane-theme (managed by rex-kit install.sh; keep these 3 lines together)
do local ok, pt = pcall(require, "pane-theme") if ok then pt.setup{} end end
-- rex-kit:end pane-theme
```

Only `require` is guarded; an error in `setup` still fails the config load. The installer can update an older stanza or convert a recognized standalone top-level `require("pane-theme").setup{}`. A pre-guard installer may refuse the current stanza as edited. If downgrading and restoring an `init.lua.bak-*` backup, inspect it for newer edits to keep.

The installer plans changes from a copy and preserves unrelated config bytes. It may keep custom setup that already registers all five actions. It refuses an edited or partial managed stanza on install, and uninstall does not strip it as managed setup. If the scanner cannot follow the file, it refuses; this does not prove Rex would reject the file. If `init.lua` is a symlink and needs an edit, the installer neither replaces it nor writes through it. Review and edit its target yourself. It also refuses caller `REX_CONFIG` or `XDG_CONFIG_HOME` values that select a different config; that does not check the server's environment.

Install and uninstall take a nonwaiting descriptor lock on the home directory (`/usr/bin/lockf -s -t 0 9`). It excludes cooperating installers, not editors, older installers, or other writers. An inherited descriptor can keep it open. A legacy `.rex-kit-install.lock` prompts a refusal with no stale-PID takeover. Inspect it and remove it only after confirming no old installer is running. `status` and `--dry-run` do not take the lock.

If replacing an existing module link, record its target and review the new plan and all checks before applying. A foreign link may be replaced; a link pointing to a directory is refused. Keep the old checkout until nothing loads or links to it. The new link does not move the store or migrate a legacy file a second time.

### What validation proves

- Before install, `rex config check --json` loads the proposed config in scratch and checks for all five action names. After applying changes the installer checks a fresh private copy against the plan. The scratch area includes a module symlink and copies of support files (including dotfiles), excluding standard store and legacy data, backups, installer temp files, and the legacy lock. Included trees allow only regular files and directories, with a 16 MiB total logical file-size limit checked before and after copying.
- These checks execute Lua, even in a dry run. They are not a sandbox. For example, writes via `$HOME` or the staged module symlink can reach real files. A real server reload also runs Lua, and rollback cannot undo arbitrary Lua side effects.
- If server status fails and the expected socket is absent, the installer treats the server as offline. If status fails and the socket exists, state is unknown. Unknown state blocks a planned `init.lua` change before apply or triggers rollback at reload time; if `init.lua` is unchanged it skips reload in that state. When reloading a changed `init.lua`, the installer looks for the same instance ID, increased generation, and a changed nonempty config hash. The hash and generation do not identify a config file. For a reload without an `init.lua` change, usable generation metadata must still advance, but a new hash and same-instance evidence are not required.

### Uninstall checks

Uninstall checks the remaining config and staged Lua helpers for dependencies before removing anything they may still need, regardless of who owns the module link. A reference to `pane-theme` counts even in a comment or different case. If there are no references, it probes a staged load without the module link for requests via `require`, `dofile`, and `loadfile`. This can catch computed names, absolute paths, and requests under `pcall`, but not every custom loader, `loadstring` evaluation, or deferred action.

If there is a dependency or the probe is inconclusive, the module and watcher stay. Only the managed setup is removed, and only if the candidate config passes. An unfinished scan or missing Rex can cause a refusal before apply. Foreign links and regular module files are left alone. Saved themes, favorites, sources, legacy data, and backups are not removed.

### Watcher state and incomplete undo

The installer distinguishes a loaded launchd job, an assumed absent service (`launchctl print` exit 113), and unknown state. It refuses to replace a linked plist or stop a loaded watcher without a regular recovery plist. After bootout it waits for confirmed absence; the poll is bounded, but individual `launchctl` calls are not timed out. After bootstrap it checks registration, not watcher health.

On an apply failure or INT/TERM, the installer attempts rollback. It keeps backups of replaced regular files, checks expected bytes or link targets before undo, and leaves detected independent edits in place. It reports incomplete rollback rather than promising a full restore. It will not bootstrap over an unconfirmed prior job stop or restart a prior job on a known module conflict. A rollback reload, if requested, is not verified. Avoid changing the config or job independently during install or uninstall.

If the final watcher kickstart fails or the job cannot be confirmed after the config has been checked, install can fail while leaving the checked files in place. Check status and job state before retrying.

## Troubleshooting

- **Watcher missing or colors not restored:** start with `./install.sh status`. On macOS, inspect the job and watcher log. A registered job is not necessarily running, and a query error is not proof it is absent. Check the module link and `Module load` result. For a loaded watcher after fixing module or store problems, use **Pane Theme: Restart Auto-Apply**. If rollback was incomplete, follow its recovery report only after verifying the job and plist; do not bootstrap over a loaded job.
- **Server state unknown or reload could not be verified:** inspect `rex --autostart=false server status` and how the server was launched. A stale socket can outlive a crashed server. Retry after establishing server state and the config it should use.
- **No saved colors or missing theme:** check the action's `warning` or `note`, the watcher log, both processes' store selection, and `sources.json` in that store. If import failed, keep the original file and inspect any reported corrupt copy. Later edits to the old file are not imported over an existing store.
- **Remote picker timed out:** the action is forwarded to the owning Rex server before any selection. Check the remote pane before retrying and use an explicit `theme` argument to avoid the picker delay. See [Remote sessions](../README.md#remote-sessions).

To query the macOS watcher registration:

```sh
launchctl print "gui/$(id -u)/local.rex.pane-theme-watch"
```
