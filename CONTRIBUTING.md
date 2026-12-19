# Contributing to Prism for Rex

## Issues and pull requests

For a suspected vulnerability, follow the [private reporting instructions](SECURITY.md) before sharing any details.

Use [GitHub Issues](https://github.com/CrucibleWorks/rex-prism/issues) for public bugs and proposals. For a bug, include steps to reproduce,
what you expected, what happened, your OS version, and the output of `rex version`. Share only relevant, sanitized excerpts: remove secrets,
usernames, hostnames, local paths, session names, and any private config or saved theme data.

Start a topic branch from `main` of the [upstream repository](https://github.com/CrucibleWorks/rex-prism), in your fork or in the upstream
repository if you have write access. Check the remote URL rather than assuming `origin` is upstream. Worktrees are optional.
Work outside the installed checkout: Rex's module symlink can make local edits take effect on the next reload or watcher restart.
Don't install from a temporary worktree.

Open a GitHub pull request to upstream `main`. Explain the change and include the commands you ran, their results, and any skipped checks.
Use GitHub issue numbers for commit references when applicable, for example `fix(watcher): #42, retry a late pane`. Link the issue in the PR;
use `Closes #42` only if the PR resolves it. Trivial corrections don't need their own issue.

## Run the offline tests

Use a trusted checkout on macOS with the system Bash 3.2 and bundled tools `md5`, `plutil`, and `/usr/bin/lockf` with descriptor support.
Install Rex.app for its embedded Lua runtime and Python 3 for the pseudo-terminal tests. There is no build step. From the repository root:

```sh
env -u REX_KIT_LIVE_SMOKE -u PT_CASES -u PT_MODULE_DIR ./test/run.sh
```

The runner uses disposable test data and stand-ins for live services. Rex runs Lua and config checks without a running server. Without Rex,
some installer checks use a stand-in and the cases that need real Lua are skipped. The pseudo-terminal cases can also skip if Python 3 or a
pseudo-terminal is unavailable. Check `SKIP` lines even when a suite prints `PASS`; report what actually ran. The FreeBSD test checks launch
arguments in a fixture, not a running FreeBSD service.

The `macOS offline tests` check downloads a pinned Rex CLI, verifies its checksum, then runs the suites in a disposable home. It requires
all listed Lua cases, both pseudo-terminal checks, and a case-insensitive temporary volume. Only the disabled live smoke may skip.
To run the same checks locally without downloading Rex, use a trusted absolute path to the executable. For example:

```sh
/bin/bash test/ci_offline.sh '/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex' 1.0.1
```

Never test the installer against a real home: even `--dry-run` executes Rex config Lua and is not a sandbox. Leave the live smoke disabled;
it creates a Rex session and writes to the live theme store. Do not restart real Rex servers or change live services to run tests. The
[experimental FreeBSD 14.3 profile](freebsd/README.md) is only for an existing self-managed personal server already running as root, not for
shared servers or routine contribution checks.
