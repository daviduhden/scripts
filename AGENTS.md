# AGENTS.md

## Scope

This repository provides system-administration utilities for Debian-based
systems, SecureBlue, OpenBSD, Windows, and portable Perl. Agent-facing
documentation lives in this file and `.agents/skills/`; those files are not
runtime code.

Keep guidance tied to the tree. Verify commands, paths, flags, and script
behavior before documenting them. If a requested change is outside the
repository's scope, say so instead of inventing support.

## Layout

| Path | Runtime and purpose |
| --- | --- |
| `debian/` | Bash helpers for Debian-based systems; several require Debian 13 or a supported derivative. `rpi-update-safe.bash` is Raspberry Pi 5-specific and updates firmware and boot files. |
| `openbsd/` | OpenBSD base `ksh` helpers using native tools; not Bash. |
| `debian/sync-website.bash`, `openbsd/sync-website.ksh` | Platform-specific staged website synchronization; public-tree filters are intentionally kept aligned. |
| `perl/` | Portable Perl programs (5.10.1+, core modules; Windows programs may use bundled Win32 modules). `programs.txt` is the public manifest shared by the POSIX and Windows installers. |
| `secureblue/` | Bash helpers for SecureBlue's rpm-ostree environment, user services, and `run0`; `systemd/` holds user-unit templates. |
| `shell/` | Bash helpers that are sourced interactively; they target Linux/SecureBlue and are not standalone programs. |
| `windows/` | Batch installers/launchers and PowerShell utilities; Windows-only. `test-format/` contains `psfmt` and its tests. |
| `tests-format/` | POSIX `sh` validators/formatters, Perl agent-knowledge validation and regression tests, and the Windows batch validator. |
| `tests/` | Perl regressions, Bash integration checks and mock programs under `tests/fixtures/`. These files stay outside installed packages. |
| `Makefile` | Declarative POSIX-sh/BSD make entry points. Install, uninstall, help, and format logic lives in `scripts/manage-install.sh`; keep recipes short and pass paths/lists through the environment. |
| `VERSION` | Installed version metadata (`1.0.0`). |

`make all` installs only `install-perl`. Developer validators and formatters
require the explicit `install-tests-format` target. The OS-specific install
targets install the same command names, and the last installer owns each overlapping command.
`DESTDIR` is supported for staging. SecureBlue user units install under
`${PREFIX}/lib/systemd/user`; developer tools install under
`${PREFIX}/libexec/scripts` (`TESTS_FORMAT_DIR`). Source scripts always carry
an extension; installed command names omit `.bash`, `.ksh`, `.sh`, `.pl`, and `.py`,
and bundled configuration names omit `.yaml`. Developer formatter
configurations live under `${TESTS_FORMAT_DIR}/config` to avoid command-name
collisions. Resolve compatibility symlinks before locating those files.

For shell helpers, prepend `DESTDIR` and skip immutable attributes in staging.
Manage shell and developer tool files through the per-family records. Leave
unrecorded legacy files in place during removal. When interrupted, inspect
the staged program and record before restoring any previous owner.

`install-tests-format` manages a POSIX login snippet in
`${DESTDIR}${TESTS_FORMAT_PROFILE_DIR}` (default profile directory
`/etc/profile.d`). The snippet appends the final `TESTS_FORMAT_DIR` to
`PATH` only if absent. Keep staging paths out of its contents and remove it
through `uninstall-tests-format`. An empty `TESTS_FORMAT_PROFILE_DIR` disables
this integration for either target.

Debian and SecureBlue install `update-ai-clis` together with its private
`update-ai-clis-linux` entry point. Debian installs agents globally (wrapper
re-execs via `sudo`; `/usr/local/bin` plus `/usr/local/lib/scripts-ai-clis`).
Check Debian Bun and OpenCode against both the signed npm tarball and
the GitHub release for the same stable version and platform before any
version probe of the staged file or change to the launcher.
SecureBlue prefers official Homebrew formulae/casks and publisher taps for
agents and dependencies; tools without an official Homebrew package, such as
Swival, stay in the invoking user's `~/.local` tree. Windows installs agents
and their managed runtimes only in the invoking user's profile; WinGet is not
used to install agents. WinGet maintains jq, ripgrep and Microsoft Coreutils
and removes selected user-scope agent packages by default after migration.
Windows discovers the self-contained `update-ai-clis.ps1` and generates the
`update-ai-clis.cmd` launcher.
Keep the shared selectors, exit codes and summary fields aligned across these
entry points. The public matrix is in [docs/update-ai-clis.md](docs/update-ai-clis.md).
Keep version checks non-elevated on Debian. Check mode must skip package
installation, wrapper publication and daemon updates. Compare daemon versions
to the verified local CLI even when the CLI itself needs no update. Use Codex's
local-package update mode and preserve stopped OpenCode services. Verify the
result after a replacement or restart under the invoking account. Bun is opt-in.

`update-xerj` shares those selectors and registers only xerj's stdio MCP
server for installed clients. Keep optional GitHub release asset
verification ahead of extraction or installation on every platform. A
successful replacement must leave no backup of the previous xerj executable.
Debian and SecureBlue install the
`xerj-clients` dispatcher and `xerj-config` helper alongside the updater.
Debian client configuration runs under the invoking account. The protocol
and configuration matrix is in [docs/update-xerj.md](docs/update-xerj.md).

Keep `simplex-recovery` beside the SimpleX updater. Both delivery modes
share Relay rehearsal and activation checks. Separate SMP/XFTP snapshot
trees as `config` and `state`. Rehearse PostgreSQL as the ordinary database
owner and compare the ordered SQLite migration names in both stores.
Only allow explicit SimpleX source pins for build-only checks. Keep build
evidence separate from installation records. Check a previously running
Ianus unit for delayed failures before publishing its new revision.

Use require_cmd for SimpleX and Ianus executables and the Debian package-status
helper for libraries, headers, certificates and build metapackages.
Keep package installation out of SimpleX read-only checks and retain the
first-install service guard when updating Coturn itself.

The global `update-haskell` command installs under `${SBINDIR}` so
the VPS3 cron path `/usr/local/sbin/update-haskell` survives reinstallations.
Manage it with the Debian install records and honor `DESTDIR`. Keep cron,
logrotate, and the build account site-owned. This command follows stable
GHCup latest tags for the shared toolchain. It leaves the pinned private
SimpleX and Ianus build toolchains independent.

Keep the Ianus deployment assets in the root-owned checkout. Build and test
a separate copy under the transient build user. Install pinned GHC and Cabal
through GHCup inside each build unit's private state. Verify the GHCup binary
against the published architecture-specific digest and use pinned metadata.
Ianus, SimpleXMQ master, and Chat Relay master use GHC 9.14.2 and Cabal
3.16.1.0. Keep one pair of version pins for both SimpleX build units.
Keep Ianus's toolchain versions in its
installed record and reject Ianus revisions that require the old compiler.
Run Ianus source preparation before deciding to skip a build. Both SimpleX
master branches can advance independently of the Ianus revision. Keep the
installed source record separate from candidates produced by `--build-only`.
Only restart a previously active Ianus service after successful installation.
Treat `--postgresql` as a build and deployment choice. Include the backend
in the Ianus revision stamp and check all three packages before publishing.
Use the PostgreSQL credential in the packaged unit and preserve site TOML.
Reject an existing SQLite link archive even with PostgreSQL chat and agent
schemas. Keep build-only independent of installed state.

`update-simplex-servers` tracks SimpleXMQ for `smp`, `xftp`, and `all`,
and SimpleX Chat for `chat-relay`. With `--postgresql`, `all` selects
only SMP and XFTP in release mode. Master mode also builds Chat Relay
with PostgreSQL. Check both STORE_LOG modes for SMP and store_files
for XFTP before activation. Keep PostgreSQL backups separate from local
snapshots and Apache publication explicit in this mode.
In default master mode, `all` also updates an
existing Chat Relay using its own transient build unit and offline migration
rehearsal. Its installed revision record binds the commit to the binary hash
plus the backend and toolchain versions. A compiler change triggers a rebuild. Keep
release assets and architecture
spellings tied to their upstream repositories. For SimpleXMQ, select numeric
tags semantically across all GitHub release pages, including numeric tags
marked prerelease, while excluding draft and development releases. Updates
of an existing SMP/XFTP unit without setup options take a cold snapshot and
preserve site-owned configuration and systemd policies. A failed candidate
startup requires checking persistent-state compatibility before rollback.
On VPS3, `--refresh-apache` checks the generated page against the selected
release and calls the existing `simplex-site-refresh.service`. Use `--check`
to compare official release digests without elevation or changing a service.
Keep the
allowlist and credential checks in the publisher, and leave Apache running.
The optional `--build-master` mode resolves a full upstream commit, builds
both requested targets in a resource-limited systemd unit with a dynamic
user, and checks artifacts before stopping services. Cabal executes probes
inside the private build state. Keep its ExecPaths exception scoped to that
transient unit and directory. Keep Git validation
enabled and use the exact SQLCipher gitlink when fetching its shallow history.
Refresh the generated pages with the existing Apache publisher.
The relay uses
`simplex-relay.service`. Keep SQLite data in `/var/opt/simplex-relay`.
With PostgreSQL, use the dedicated local peer-authenticated `simplex_relay`
database and rehearse migrations in a temporary socket-only cluster before
activating the candidate. Keep the saved database dump alongside the cold
filesystem snapshot. Refuse in-place backend changes.
SMP and XFTP setup stage their INI and certificates for clearnet, Tor-only,
or dual-network deployments. In dual mode one server identity advertises
the public DNS name first and the onion name second. Keep the legacy
`tor.conf` loopback policy for Tor-only setups and never reuse it for dual
mode. Repeated setup must match the installed policy and transport addresses.
`webrtc` uses Debian's Coturn package and guards first-install service
startup until package configuration has completed and the unit is disabled.
Keep the guard retryable across an interrupted package installation.

## Conventions

- Open scripts with a short statement of purpose and their main effect or
  constraint. In the body, use comments for decisions, data boundaries and
  ordering that readers cannot infer from the next line. Let complexity
  determine the detail. Keep caller contracts, test isolation and safety
  guarantees explicit, and keep long usage guides in platform documentation.
  When shortening a header, check the user-facing options, default paths,
  and operational effects against the implementation and the platform guide.
- Preserve the copyright/license header that points to `LICENSE`. Do not edit
  `LICENSE` or copyright notices unless the task explicitly requires it.
- Shell scripts use tabs and `shfmt -s` style. Perl uses 4-space indentation
  and an 80-column limit. Makefile recipes use tabs.
- Bash scripts in `debian/` and `secureblue/` generally use
  `set -euo pipefail`, reset `PATH`, define `log`/`warn`/`error`, use
  `require_cmd`, and expose `main "$@"`. `secureblue/postinstall.bash`
  intentionally uses `set -uo pipefail` because it is interactive.
- Scripts whose entire operation requires root re-exec themselves through
  `sudo` in `debian/` or `run0` in `secureblue/`, preserving the original
  arguments and documented environment settings. Scripts that elevate only
  individual commands keep using `detect_root_cmd`/`run_root`.
- `openbsd/` scripts use `#!/bin/ksh`, `print`, and `typeset`. The project
  validator rejects `local`, `declare`, `readarray`, `mapfile`, `shopt`,
  unguarded `set -o pipefail`, here-strings, process substitution, and
  `$'...'` in that tree.
- `tests-format/` scripts use `#!/bin/sh` and POSIX constructs.
- `tests-format/validate-perl.sh` checks syntax, Perl::Critic, and formatting;
  only `--format` rewrites sources. `validate-python.sh` validates external
  Python trees with Ruff; `make test-python` also runs it on this tree. Ruff
  is required only when Python files exist.
- Platform CI runs shellcheck in strict mode, so shellcheck info and warning
  findings must be fixed rather than suppressed. Restricted-PATH tests must
  provide every external command the validators call; OpenBSD has no `printf`
  shell builtin.
- Keep the canonical agent validator tidy with both the CI distribution's
  `perltidy` and newer releases; avoid formatting constructs whose line
  breaking differs between versions.
- Windows batch files use CRLF, `DisableDelayedExpansion`, quoted paths, and
  `exit /b %ERRORLEVEL%` in launchers. PowerShell formatter/tests require
  PowerShell 7; the installer uses Windows PowerShell for registry and syntax
  checks.
- Reuse the existing helper names and patterns instead of adding a second
  logging, elevation, or install mechanism.
- Most scripts do not implement `--help`; do not assume it exists.
- Keep Python confined to the standalone SimpleX Relay migration check.
  Do not embed Python in shell scripts. Do not embed Perl source in Bash, sh, or Perl
  scripts with `-c`, `-e`, `-n`, or a heredoc. Use native shell tools or a
  standalone Perl helper program. A helper must be installed by the relevant
  Makefile target and discovered relative to the invoking script. Existing
  examples are `scripts/release-verify.pl`, `debian/bootargs.pl`,
  `secureblue/xerj-config.pl`, and `openbsd/rename-link.pl`. Test doubles that
  must be Perl programs belong in `tests/fixtures/`, not in a heredoc.
- Compare ZIP release entries with private, staged files using
  `release-verify zip-compare-entry`. Limit the entire stream and require
  a single match. Never extract paths from a ZIP into an installation.
- Do not write predictable temporary or log paths under `/tmp`; use
  `mktemp`, `umask 077`, and a cleanup trap where appropriate.

## Commands

Run these from the repository root. All of them exist in the `Makefile`.

```sh
make help
make check
make format
make test
make test-validate
make test-manpages
make test-regression
make test-storage
make check-permissions
make check-agent-knowledge
make fix-permissions
make install-debian
make install-openbsd
make install-secureblue
make install-shell
make install-perl
make install-tests-format
```

`make check` runs agent-knowledge validation and contract tests, shell,
Perl, Makefile, permissions, correctness, and manual-page checks.
The permission check skips Git-ignored artifacts; normalize modes once with
`make fix-permissions` after a clone with a restrictive umask.
`make test` completes validation before isolated regression tests, including
validator/installation, Perl, and website synchronization regressions; this
ordering also holds with parallel make. Perl tests use temporary trees and
core modules. Windows checks have their own native CI job.

Read-only checks that do not apply formatting:

```sh
/bin/sh tests-format/validate-correctness.sh --target all .
/bin/sh tests-format/fix-permissions.sh --check .
shfmt -l -s .
perltidy -npro -ast -se -o /dev/null perl/normalize-files.pl
perltidy -npro -ast -se -o /dev/null perl/ssh-menu.pl
```

`validate-shell.sh`, `validate-perl.sh`, and `validate-make.sh` accept
`--check` (default), `--format`, and `--strict` before the root directory.
Check mode does not rewrite sources or caches; logs use safe temporary files
and remain under `${TMPDIR:-/tmp}`. Only `--format` applies formatting; drift
still exits 2. `make format` invokes all four formatters, including Ruff via
`validate-python.sh`. Python checks disable caches; Python format mode also
runs `ruff clean`. Strict mode fails
on missing optional tools or Perl modules, while platform-inapplicable Make
checks remain explicit skips.
The Makefile validator evaluates make only with `--make-dry-run`; use that
option on trusted input because even dry-run parsing can execute commands.
Perl syntax checks likewise execute compile-time blocks in trusted sources.

Run `make test-storage` separately in a disposable Linux workspace as an
ordinary account with PostgreSQL tools and sqlite3 on PATH. The manual
Linux job runs this integration check. Preserve both manual triggers and
independent dispatches. Use the same service contract CSV on Linux and
Windows and run the Windows service probe under 5.1 and 7.

Windows validation must run on Windows:

```bat
windows\install-windows.bat --dry-run
tests-format\validate-windows-installer.bat
```

```powershell
.\windows\test-format\psfmt.ps1 -c .
pwsh -NoProfile -File .\windows\test-format\tests\run-tests.ps1
```

## Safety and testing

- Do not run scripts that modify the host as part of an agent task. This
  includes package installs, `sudo`/`doas`/`run0`, service changes, firewall
  rules, `/etc` rewrites, history purges, and deployments. Review the code and
  run static checks instead.
- `debian/rpi-update-safe.bash` runs the official updater as root with rebooting
  disabled, then runs `depmod` and may replace the selected Raspberry Pi 5 DTB
  and initramfs under mounted `/boot/firmware`. Its backups cover replaced boot
  files, not all updater or module changes. Never execute it for validation.
- If execution is explicitly requested, use the script's existing dry-run
  flag when present (`clean-logs.bash --dry-run`, `ai-purge-history --dry-run`,
  `install-windows.bat --dry-run`) and a disposable target. Never test
  deletion on real data.
- Distinguish these levels in your report:
  - static analysis: validators, `shellcheck`, `perl -c`, `PSScriptAnalyzer`;
  - formatting: shfmt/perltidy/mbake, which may rewrite files;
  - tests: `make test` and the Windows test runner;
  - real execution: running the system-changing script itself.
- Record the exact command and result. Report skipped optional tools as
  skipped, not passed.
- All GitHub Actions workflows must use `workflow_dispatch` as their only
  trigger. Platform Validation
  runs isolated Ubuntu, Debian 13, Windows, and OpenBSD 8.0 checks. Actions
  use verified commit hashes; updating them requires
  checking the upstream repository/ref. Do not claim a platform was tested
  until that job actually ran successfully.
- The optional `compare_releases` job on `main` compares public release
  files in a private runner directory. Use no installation, credentials
  or version probes in that job. Keep network access out of the offline
  regression suite.
- Reserve `tests/test_isolated_build.bash` for the separate GitHub-hosted
  Ubuntu VM in Platform Validation. The supervisor needs system manager
  access. Run synthetic workers as dynamic users with private networking
  and verify cleanup on success and failure. Keep the offline mocks in
  `make test-regression`.
- Before changing a script, read its platform README and check `git status`.
  Do not revert, reformat, or commit unrelated changes.
- Website sync stages a repository checkout outside the document root. Debian
  uses a shallow clone under `/var/tmp` and excludes `src/.git` before making
  the publication snapshot so Git and LFS metadata do not consume its budget.
  Invoke either publisher explicitly as root. Debian uses `GH_USER` (default
  `admin`) for `gh` and its LFS checkout. Debian fallbacks and all OpenBSD
  methods use the invoking account. Keep ZIP as the last source method.
  Both implementations filter known GitHub/agent documentation, VCS metadata, development
  settings, tests, and caches before copying. Both implementations also remove
  only those known stale internal paths from the existing document root;
  preserve the active `.sync.lock`, public content, and linked maintenance
  scripts. Keep the exclusion lists equivalent across Debian and OpenBSD, and
  validate both initial and update paths against temporary trees only.
  `tests/test_sync_website_filters.pl` exercises rsync and copy fallback paths
  when their tools are available, verifies stale-file cleanup and lock
  preservation, and never sources the full deployment scripts.
- When testing OpenBSD certificate renewal, mock all three acme-client
  outcomes: changed (0), failure (1), and current (2). Only a changed
  certificate requires the additional post-renewal service restart.
- Do not commit, push, or tag unless asked. Change `VERSION` only for an
  intentional release.

## Skills

| Skill | Use when |
| --- | --- |
| [platform-script-maintenance](.agents/skills/platform-script-maintenance/SKILL.md) | Adding or updating scripts under `debian/`, `openbsd/`, `secureblue/`, or `shell/`, or changing install lists, modes, or platform docs. |
| [shell-and-perl-quality](.agents/skills/shell-and-perl-quality/SKILL.md) | Editing shell or Perl code, quoting, portability, formatting, or lint findings. |
| [windows-powershell-maintenance](.agents/skills/windows-powershell-maintenance/SKILL.md) | Editing anything under `windows/`, batch launchers, the installer, or `psfmt`. |
| [system-change-safety](.agents/skills/system-change-safety/SKILL.md) | Reviewing or changing privileged, destructive, deployment, service, firewall, or configuration-writing code. |
| [script-tests-and-formatting](.agents/skills/script-tests-and-formatting/SKILL.md) | Changing `tests-format/`, Makefile test targets, regression tests, or formatting policy. |

## Continuous Agent & Skills Maintenance

Agent instructions and skills are living repository artifacts.

Every repository modification MUST include an agent/skills synchronization step.

Before completing any task, inspect the applicable AGENTS.md and SKILL.md files, update the affected instructions, and validate their consistency with the implementation.

A code change without the corresponding agent knowledge maintenance is considered incomplete.

Never claim completion when the synchronization step has been skipped or has failed.

This review is required after every change to code, configuration, dependencies, features, bug fixes, refactors, tests, workflows, documentation, or repository architecture. At task end, inspect the root and nested `AGENTS.md`, `.github/agents/*.agent.md`, `.agents/skills/**/SKILL.md`, `.github/skills/**/SKILL.md`, `.claude/skills/**/SKILL.md`, and any tool-specific instruction files present (including Cursor and Copilot files). The current repository has one root `AGENTS.md`, five skills under `.agents/skills/`, and manual workflows at `.github/workflows/agent-knowledge-validation.yml`, `.github/workflows/dependency-review.yml` and `.github/workflows/platform-validation.yml`. No specialized agent definitions exist.

Map changed paths to the instructions whose scope covers them, then read the applicable skill(s) and their linked references. Update an existing skill when its procedures, tools, assumptions, validation, or reusable knowledge change. Create a skill only when a durable responsibility has no suitable existing skill. Update specialized agent instructions when their workflow or responsibility changes. Remove obsolete or conflicting guidance and verify that changed local references still resolve. Do not add cosmetic edits, timestamps, or task-specific notes solely to satisfy this rule.

Before declaring a task complete:

1. Make a relevant, substantive update to at least one agent instruction or skill for every project change. If no reusable change is warranted, record the reason in the relevant operational documentation; do not silently omit synchronization.
2. Check changed guidance against the implementation, examples, commands, paths, validation behavior, and cross-references.
3. Run `make check-agent-knowledge` (or `perl scripts/validate-agent-knowledge.pl --scope worktree`) and the checks appropriate to the changed code. The automated check verifies structural conditions and local references; semantic relevance still requires agent review.
4. If synchronization or validation cannot be completed, state the exact limitation and mark the task incomplete. Do not claim completion.

This applies to edits to AGENTS.md, skills, agent definitions, and these rules as well. Perform one complete synchronization review at task end; rerun the check only after correcting a detected failure.

### Mandatory definition of done

- [ ] Repository changes implemented.
- [ ] Relevant agent instructions reviewed.
- [ ] Relevant skills reviewed.
- [ ] Affected AGENTS.md / SKILL.md files updated.
- [ ] Obsolete knowledge removed.
- [ ] New reusable knowledge incorporated.
- [ ] Agent and skill references validated.
- [ ] Automated maintenance checks passed.
- [ ] Final synchronization status reported.

Final reports must include an **Agent & Skills Synchronization** section with agents and skills reviewed, instruction files updated, knowledge incorporated or corrected, validations actually run, and final status `PASS` or `FAIL`.

### Shared Agent Knowledge Validation Contract

Use `perl scripts/validate-agent-knowledge.pl --scope worktree` for local
changes and `prove tests/agent_knowledge_validator/test_validator.pl` for its
contract tests. The validator requires Perl 5.14+ (JSON::PP core) and Git, uses only core
modules, and publishes contract version `1.0.0`. All
adopting repositories share the same CLI, AK001-AK006 identifiers, output
schema, and exit codes (`0` pass, `1` policy failure, `2` execution/configuration
error). For a branch review, pass both revisions with
`--scope range --base BASE_REF --head HEAD_REF`; compare from their merge base.

For validator output changes, check both the human and machine formats.
Keep control characters in file names escaped in terminal output and
preserve the original paths in decoded JSON. Neither rendering mode changes
the status or exit code. Include Unicode separators as well as ASCII
controls when checking this distinction.

Read [Agent Knowledge Validation Contract](docs/agent-knowledge-validation.md)
for the complete rules, JSON schema, optional repository configuration,
warning semantics, and extension process. AK004 and AK006 can require human
review; their warnings do not prove or disprove semantic correctness. Keep the
canonical script and black-box unittest suite byte-identical across adopting
repositories. Repository-specific requirements belong in the documented TOML
configuration or a stable `AKX...` extension, never in a private fork of the
shared rules. The manual GitHub workflow runs the same tests and worktree command;
it does not edit files or require secrets.
