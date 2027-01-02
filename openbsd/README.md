# OpenBSD scripts

These helpers target OpenBSD and use its base `ksh` and native tools. Install
from the repository root with `make install-openbsd`; installed command names
omit `.ksh`. System upgrades, log cleanup, and deployment changes need the
appropriate root permissions. User history cleanup uses the current user's data.
`sync-website.ksh` uses the auxiliary `rename-link.pl` helper for atomic symlink
replacement; it is installed beside the command without its source extension
and is not user-facing.

| Script | Purpose and usage |
| --- | --- |
| [ai-purge-history.ksh](ai-purge-history.ksh) | Deletes Codex, Copilot, and Claude Code sessions and project-local Swival history/state; preserves configuration and credentials. Crush data is preserved unless `--include-crush-data` is given. Supports `--dry-run`/`-n` or `DRY_RUN=1`. OpenCode session cleanup requires an available CLI. |
| [clean-logs.ksh](clean-logs.ksh) | Removes `.gz` logs under `/var/log` and `.old` files older than seven days under `/var/log`, `/var/tmp`, `/tmp`, and `/etc` by default. Each walk stays on its starting filesystem. Use `--dry-run` to preview, `--older-than DAYS` to change the age, and `--force` for permanent deletion. |
| [sudo-wrapper.ksh](sudo-wrapper.ksh) | Routes `sudo` to `doas` and handles `visudo` and `sudoedit`. The install target creates matching symlinks; configure `doas` permissions separately. |
| [sync-website.ksh](sync-website.ksh) | Synchronizes the configured website from GitHub through `gh`, Git, or a ZIP fallback, fixes permissions, and restarts its service. |
| [sysupgrade-current.ksh](sysupgrade-current.ksh) | Upgrades to an OpenBSD snapshot and schedules post-upgrade tasks through `/upgrade.site` and `/etc/rc.firsttime`, including configuration maintenance, `dbupdate` system databases, package upgrades, Lynis auditing, and system reporting. `--skip-audit` omits the first-boot Lynis audit; `--help` shows usage. |
| [update-crush.ksh](update-crush.ksh) | Installs the latest OpenBSD Crush binary after Sigstore and checksum verification. Requires the `cosign` package and the installed `release-verify` helper. Keeps a uniquely named copy of the previous binary and updates DeepSeek configuration under the selected account. Usage: `update-crush.ksh [USER]`. The default user is root. |

Claude Code cleanup removes local prompt history and conversation and subagent
transcripts under `CLAUDE_CONFIG_DIR` (default `~/.claude`). Settings, login
credentials, and project auto memory are preserved. See the
[Claude directory reference](https://code.claude.com/docs/en/claude-directory).

Use `--codex`, `--copilot-cli`, `--claude`, `--opencode`, or `--swival` to
select one or more agents. No selector or `--all` selects the default agents.
Use `--crush --include-crush-data` to select only Crush and remove its entire
data directory. Preview with `--dry-run`. OpenCode session cleanup needs `opencode` and `jq` on
`PATH`. It uses the CLI to delete sessions in the current project on OpenCode
2, and clears local prompt recall. The SQLite database, its companion files,
and authentication data stay in place. The preview does not launch OpenCode.
[OpenCode session commands](https://opencode.ai/docs/cli/commands/#session) ·
[OpenCode credential storage](https://opencode.ai/docs/cli/providers/#storage)

For Swival cleanup, use an absolute project path without symbolic links
or trailing slashes. Preview and removal reject a linked `.swival`
directory, linked ancestors or links in the selected history entries.
Keep the project idle during cleanup. The tool works relative to the
verified state directory and preserves unrelated configuration files.

Example from the repository root:

```sh
ksh openbsd/clean-logs.ksh --dry-run
ksh openbsd/sysupgrade-current.ksh --skip-audit
```

Newly generated first-boot tasks store package, audit and information
reports in `/var/log/scripts-sysupgrade`,
which is private to root.

Inspect deployment settings before running `sync-website.ksh`. For history
cleanup, `SWIVAL_PROJECT_HOME` selects the project whose `.swival` state is
removed. The upgrade helper targets snapshots rather than stable releases.

The website synchronizer filters known repository-only documentation, Git
metadata, agent instructions, development settings, tests, caches, and editor
backups from staged source and the public document root. It removes these known
paths from earlier deployments while preserving the active `.sync.lock` and
public site assets. Test changes with temporary trees; never use the live
document root for validation.

## Website publication modes

Run the publisher explicitly as root. All downloads and publication steps
run as the invoking account, using its Git and GitHub CLI credentials. The
source order is `gh`, HTTPS Git, then ZIP. `GH_HOST` and `REPO_SLUG` select
the source. The script uses `release-verify` to capture and
validate a private publication snapshot. The static tree must be root-owned,
contain only regular files and directories, and deny write access to the
web-service account. Keep service-writable data outside the static tree.

`sync-website.ksh` keeps its compatible in-place copy mode by default. Its
mutex now lives beside the configured document root as `.<docroot>.sync.lock`,
outside the public tree. Locks are never stolen by PID: after an abnormal exit
such as SIGKILL, an administrator must verify that no deployment is active
before removing the lock. Normal exits and handled signals release only this
run's PID file and empty lock directory; INT and TERM terminate the run.

`--check-atomic` checks whether the document root is an existing symlink to a
directory. After configuring the web server and that symlink, `--atomic`
stages a sibling release, filters private files, sets ownership and modes,
and replaces the document-root symlink atomically through base Perl
`rename` (OpenBSD `mv` has no `-h` or `-T` option).
The new link points to a sibling by relative name so it resolves inside
httpd's default `/var/www` chroot. Configure the initial link the same way.
Post-publication failure restores the exact previous link and attempts to restart
the restored service. Previous releases are retained for operator-managed
recovery and pruning. The same-filesystem parent directory must be controlled
by the administrator. `--check-atomic` only checks the filesystem prerequisite;
it cannot prove that the web server permits symlinks or serves the intended
virtual host. Validate that server configuration before enabling this mode.

A legacy `.sync.lock` inside the document root also blocks synchronization.
Before upgrading the locking scheme, verify that no old deployment is active
and remove its stale lock explicitly; the new script never removes it.
