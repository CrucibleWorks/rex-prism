# Experimental FreeBSD setup

This manual profile is only for an existing self-managed personal Rex server on FreeBSD 14.3, already running as root. It is not a recommendation to run Rex as root. It assumes `/usr/local/bin/rex`, `HOME=/root`, and the default config and store under `/root/.config/rex`, with no endpoint, config, or store overrides. Shared servers and non-root installations are not covered. The macOS `install.sh` is not used here.

## Install by hand

1. Use a trusted checkout. Back up the Rex config and store, including any legacy `pane-themes.json`, along with existing watcher and boot configuration. Record what you add. Confirm there is no other pane-theme watcher for this server.
2. Check all destination paths and their parents. Stop if a path is a symlink (including a dangling one), has the wrong type, or is writable by an untrusted user. Do not edit hard-linked files. Create missing directories with trusted ownership and keep `/root/.config/rex` private.
3. From the checkout root, copy the files below with `install -o root -g wheel -m MODE`. `install` can replace existing files; check that each destination is absent immediately before copying and resolve conflicts by hand.

   | Source | Destination | Mode |
   | --- | --- | --- |
   | `lua/pane-theme.lua` | `/root/.config/rex/pane-theme.lua` | `0644` |
   | `freebsd/rex_pane_theme` | `/usr/local/etc/rc.d/rex_pane_theme` | `0755` |
   | `freebsd/watch.sh` | `/usr/local/libexec/rex-pane-theme-watch` | `0755` |
   | `freebsd/init.lua` | `/root/.config/rex/init.lua` (only if absent) | `0600` |

   For example, after checking the module's parent directory:

   ```sh
   test ! -e /root/.config/rex/pane-theme.lua &&
     test ! -L /root/.config/rex/pane-theme.lua &&
     install -o root -g wheel -m 0644 lua/pane-theme.lua /root/.config/rex/pane-theme.lua
   ```

   If `init.lua` already exists as a regular file, keep the backup and edit the file yourself. Use the setup line from `freebsd/init.lua` once, replacing any previous pane-theme setup call instead of adding a second one. Leave unrelated config alone.

## Supply a palette

There is no Rex.app bundle on this server and Prism ships no palette. For Rex themes, place a trusted, standalone Rex-format `themes.json` at `/root/.config/rex/themes.json`. In `/root/.config/rex/pane-themes.d/sources.json`, add the following key. Back up an existing file and merge the key, preserving other settings.

```json
{"rex_themes": "/root/.config/rex/themes.json"}
```

- **No legacy file:** reuse the existing real `pane-themes.d` directory, or create it privately if absent. The module creates entry subdirectories when needed.
- **Legacy file, no store directory:** do not create `pane-themes.d` just to add this setting; an existing directory skips import. Let Prism import the file on first store access, such as watcher startup. Confirm that `pane-themes.d/legacy-imported.json` matches the original before adding `sources.json`. If import fails, leave the original in place and fix the reported problem. Restart the watcher after configuring the palette.
- **Both already exist:** back up both. Prism uses the directory and does not reimport the legacy file. Resolve unexpected differences before changing the sources.

Keep palettes, saved themes, and favorites out of the checkout. See [The store](../docs/how-it-works.md#the-store).

## Activate

Check the config before reloading. This runs your Lua and is not a sandbox:

```sh
/usr/bin/env -i HOME=/root PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin \
  /usr/local/bin/rex --autostart=false config check --json
```

Proceed only if the check succeeds, `pane_theme` and `pane_theme_watch_restart` appear in `actions`, and the personal Rex server is already running with the default root config and store:

```sh
/usr/bin/env -i HOME=/root PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin \
  /usr/local/bin/rex --autostart=false config reload
```

The watcher is disabled by default. For boot activation and normal `service` commands, set `rex_pane_theme_enable=YES` in `/etc/rc.conf.d/rex_pane_theme`. If it already exists, verify that it is a regular file, back it up, and edit only that setting. Do not follow a link. Start and check the watcher:

```sh
service rex_pane_theme start &&
  service rex_pane_theme status
```

The watcher never starts Rex. Its supervisor retries an exited watcher after 10 seconds. Service status checks the supervisor, not the Rex connection or whether colors are being applied. Check syslog for `rex_pane_theme` and verify a palette on a test pane before relying on it. Use `service rex_pane_theme restart` or **Pane Theme: Restart Auto-Apply** to restart the watcher only. Do not launch a second watcher or remove an active supervisor's PID file.

## Roll back or update

Run `service rex_pane_theme stop` and confirm the watcher stopped before disabling the boot setting. Restore the previous `init.lua` or remove only the setup line you added, then check and reload on the already-running server. Remove only your installed copies after checking that nothing still uses them. Keep palettes, stores, and backups. There is no need to restart Rex.

For an update, back up and replace only your verified copies while the watcher is stopped. Check and reload the config, then start the watcher again. On an appliance, edits to config or `/usr/local` may not survive an upgrade or reboot. Check what the appliance persists and keep a separate backup and install record.
