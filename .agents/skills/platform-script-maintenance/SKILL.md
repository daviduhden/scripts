---
name: platform-script-maintenance
description: >-
  Add or update Debian, OpenBSD, SecureBlue, or interactive shell scripts in
  this repository. Use when changing files under debian/, openbsd/,
  secureblue/, or shell/, or when updating Makefile script lists, install
  targets, file modes, or platform READMEs.
---

# Platform script maintenance

## When to use

- Adding, removing, or renaming a script in `debian/`, `openbsd/`,
  `secureblue/`, or `shell/`.
- Changing an install target, `BINDIR`, `PREFIX`, or a script list in the
  `Makefile`.
- Updating a platform README or documenting a script's privileges.
- Porting behavior between platforms.

Read `AGENTS.md`, the platform README, and the nearest similar script before
editing. Check `git status --short` so you do not mix your changes with
unrelated work.

## Choose the right runtime

| Directory | Shebang / form | Notes |
| --- | --- | --- |
| `debian/` | `#!/bin/bash` (one uses `#!/usr/bin/env bash`) | Bash 4+ features; GNU utilities. |
| `secureblue/` | `#!/bin/bash` | Bash, `run0`, rpm-ostree, Homebrew, systemd user units. |
| `openbsd/` | `#!/bin/ksh` | OpenBSD base `ksh` and native tools. No Bashisms. |
| `shell/` | no shebang; sourced by Bash | Interactive helpers; `# shellcheck shell=bash`. |
| `tests-format/` | `#!/bin/sh` or Perl | POSIX `sh` for validators. |

Do not copy a Bash script into `openbsd/` and change only the shebang. Translate
GNU options, paths, privilege tools, and service commands. Do not add `sudo`,
`systemctl`, `run0`, `apt`, or `/etc/systemd` to OpenBSD code.

Interactive Bash environment settings belong in `shell/environment.bash`. Keep
terminal-dependent settings independent of Homebrew availability.
Preserve explicit pipx interpreter choices. Changing `PIPX_DEFAULT_PYTHON`
only affects new environments. Keep the Linuxbrew mbake migration in
`sysupgrade-all`, before `pipx upgrade-all`, and query `PIPX_LOCAL_VENVS`
through pipx so custom locations work. Never run package operations while
sourcing shell files or installing them.

## Procedure

1. Classify the change: new script, behavior change, packaging change, or
   documentation only.
2. Read a nearby script that already solves the same class of problem. Reuse
   its helpers (`log`, `warn`, `error`, `require_cmd`, `require_root`,
   `detect_root_cmd`, `run_root`) instead of inventing parallel ones.
3. Keep the copyright/license header that points to `LICENSE`.
4. For a new executable script:
   - add the correct shebang and set mode `0755`;
   - add it to the appropriate `*_SCRIPTS` list in `Makefile`;
   - add it to the platform README table;
   - for a public Perl program, add it to `perl/programs.txt` instead of a
     shell list;
   - update the install description if command names change.
5. Honor `DESTDIR` in new install rules and add a matching `uninstall-*`
   target. Developer tools belong under `${PREFIX}/libexec/scripts`, units
   under `${PREFIX}/lib/systemd/user`, and runtime commands in `BINDIR`.
   Keep Makefile recipes declarative; add install/uninstall/help/format logic
   to `scripts/manage-install.sh` and pass lists/paths through the environment.

6. Keep the target's conventions:
   - Bash: `set -euo pipefail`, quoted expansions, `main "$@"`.
   - Global root: re-exec through `sudo` (Debian) or `run0` (SecureBlue)
     while preserving `SCRIPT_ARGS` and documented environment settings;
     partial-root scripts keep `detect_root_cmd`/`run_root`.
   - ksh: `set -eu`, `typeset`, `print`, guarded `pipefail` if needed.
   - POSIX `sh`: no arrays, `[[ ]]`, `local`, or `pipefail`.
7. Make update scripts idempotent. Check installed versions, upsert
   configuration keys, and do not duplicate PATH or firewall entries.
   Keep shell aliases that request unrestricted assistant modes under distinct
   opt-in names so sourcing the aliases preserves ordinary CLI invocations.
   Define Bash agent aliases once in `shell/aliases.bash` and use `command`
   to bypass shell functions. Keep `JavaScriptCoreUseJIT=1` scoped to the
   base OpenCode alias on SecureBlue and reuse it in `opencode-auto`.
   The interactive Bash version probe recognizes this exact alias, resolves
   the executable on PATH and applies its JIT setting before checking the version.
   Check the vendor's current flag semantics
   before documenting approval behavior. Crush's `--yolo` retains its
   dangerous-command blocks. Swival's `--yolo` abbreviates
   `--files all --commands all`. Describe the vendor's specific controls.
   Replace existing command files or links at install time. Verify wrapper link
   ownership before removal and profile ownership before replacement or removal. Keep staged links valid after relocation.
   The Debian, OpenBSD, SecureBlue, Perl, Shell and developer installers track installed
   file contents in `.scripts-install` under each destination. Keep preflight
   checks ahead of publication. Acquire the bin lock before the SecureBlue
   unit lock. Transfer a same-name command’s record under the bin lock so the previous platform cannot uninstall it. Restore the prior file and ownership if publication fails.
   Uninstall must leave modified and unmanaged
   files in place. Only SecureBlue service units require `ADOPT_LEGACY=1`
   for adoption of an identical untracked file.
8. For privileged or destructive code, follow `system-change-safety` before
   writing the implementation.
   When adding a Debian package for a service that requires site configuration,
   inspect its unit and maintainer scripts. Coturn's package enables and starts
   the unit on first installation. Preserve the updater's retryable startup
   guard until APT succeeds and the unit has been disabled.
   For SimpleX SMP/XFTP, publish configuration only after the network policy
   is in place. Keep Tor-only IP filtering separate from the Tor dependency
   used by dual-network services. A local TCP probe establishes local
   listening; an onion SOCKS probe establishes onion reachability.
9. Run the validations below. Do not run the script against the host.
   For website sync changes, exercise the source filtering and stale-path
   cleanup against temporary source and destination trees, including a
   destination with an active `.sync.lock`. Keep the known internal-path list
   aligned between Debian and OpenBSD and retain public content files.

## Validations

Python platform validation installs the Ruff version pinned in
`.github/workflows/platform-validation.yml`. Use that version when reproducing
its lint and formatting results locally.

Static, read-only:

```sh
/bin/sh tests-format/validate-correctness.sh --target debian .
/bin/sh tests-format/validate-correctness.sh --target openbsd .
/bin/sh tests-format/validate-correctness.sh --target secureblue .
/bin/sh tests-format/fix-permissions.sh --check .
shfmt -l -s .
```

`--target secureblue` also scans `shell/`. `--target all` covers all three
trees; it scans `shell/` once through the secureblue family.

Formatting and full suite:

```sh
/bin/sh tests-format/validate-shell.sh .
make test
```

`validate-shell.sh` defaults to read-only `--check`; use `--format` explicitly
when applying formatting. `make test` checks before running regressions. If an optional
tool is missing, report the check as skipped rather than passed.

## Common problems

- Release updates must verify their documented trust boundary before activation.
  Go stages a fresh checked tree and retains `.go-backup.*` for recovery;
  msedit requires the exact GitHub asset digest; btop fallback archives require
  one bounded source root without links or traversal. These helpers use core
  Perl modules (`JSON::PP`, `Archive::Tar`) or native tools; Python is not
  used. Argon requires operator-pinned digests or explicit
  `--trust-upstream`; reviewed local scripts can avoid downloads. Never
  validate by executing their administrative entry points.
- Install `debian/isolated-build.bash` beside the btop and Lyrebird
  updaters. Keep the worker program limited to trusted Bash function
  declarations and pass release data as arguments. The btop fallback
  verifier must be read-only for the worker. Resolve its existing path
  before setting `LoadCredential` because systemd rejects the parent
  component in the source-tree path. Keep the version probe unprivileged
  and independent of package installation. Read its output to EOF and
  reject a failed unit even when it printed a version first.

- Build the SecureBlue Arti binary from `crates/arti` in a non-recursive
  checkout. Cargo's Git installer also fetches the test corpus, whose pinned
  revision can be unavailable even for a release tag.
  Keep SQLite dynamically linked. With Homebrew, resolve the sqlite formula
  for Cargo's SQLite headers and libraries and include its stable opt/lib
  directory alongside OpenSSL in the installed binaries' runtime path.
- For Arti and oniux builds using Homebrew OpenSSL, pass the keg prefix to
  Cargo via `OPENSSL_DIR` and prepend its pkg-config directory. Use the same
  keg for the installed binary's runtime library path.
- Arti installation preserves existing TOML unless `--replace-config` is
  selected. TOML validation and unit rendering are delegated to the standalone
  `secureblue/arti-config.pl` helper (installed with the SecureBlue target),
  never an embedded heredoc. Validate the rendered systemd unit before
  publishing and exercise activation rollback with mocked systemctl. Escape
  complete systemd arguments, including `%` specifiers and `$` expansion in
  Exec directives; socat socket paths cannot contain commas.
- Website sync locks are siblings of the document root and fail closed on
  existing locks. Atomic mode requires an already configured symlink docroot;
  `--check-atomic` checks this prerequisite only. Keep Debian's GNU `mv -T`
  and OpenBSD's base-Perl `rename` publication behavior distinct. Never migrate a
  production directory to a symlink automatically during validation.

- `secureblue/update-xerj.bash` installs the static musl release per user in
  `~/.local/bin`, without rpm-ostree layering or run0. Verify the archive's own
  SHA-256 and exact checksum filename before reading the expected binary.
  Check that the staged executable reports the selected tag before replacing
  the installed binary.
  The POSIX updaters share `xerj-clients` and `xerj-config`. Install both
  helpers with Debian and SecureBlue. Select all installed clients by
  default, validate explicit selectors before downloading, and keep
  `--binary-only` independent of client configuration. On Debian keep all
  client commands, discovery and config writes under the invoking account.
  Register only stdio MCP and follow the versioned schemas and user scopes
  in the [configuration matrix](../../../docs/update-xerj.md). OpenCode V2
  uses `mcp.servers`. Stage file edits beside their destination, preserve
  unowned registrations and existing backups, and keep credentials out of
  persistent configuration and arguments. Validate with temporary user
  directories and mocked installation operations.
  Resolve its default version with curl HEAD, HTTPS-only redirects and
  `url_effective` from the public release URL, without the GitHub API. Validate
  the complete repository/tag URL before constructing asset names; pinned
  versions bypass discovery. `perl tests/test_delivery_transactions.pl`
  covers discovery, rejected redirects and failures with mocked curl and
  temporary install paths, including preservation of an existing binary.

- `debian/update-xerj.bash` selects the official amd64 or arm64 Debian
  package via `dpkg --print-architecture`. Verify the published checksum and
  the package's name, architecture, and version before passing it to APT.
  Upstream uses Debian's `~` for prerelease package versions. If the native
  package's glibc floor exceeds the host version, package the verified
  official static musl build locally using `dpkg-deb`. Do not raise the
  installed glibc floor to fit an application release. Use the shared
  `release-verify` helper for bounded member extraction. The optional GitHub
  release attestation check must fail closed and verify each upstream
  artifact used by the run before installation.

- Exercise the common updater options with offline fixtures. Check mode must
  bypass elevation, package installs, Homebrew updates and tap creation.
  Treat Bun as an explicit target and keep it outside the default agent list.
  Keep xerj release verification before publication. Test a replacement with
  an existing binary and check that no backup file appears in its directory.
- Debian repository installers must bootstrap the downloader and GPG from
  the base repositories before fetching or checking a signing key. Account
  for external decompressors invoked by tar.
  For the GnuPG repository, select the development channel with the
  `-devel` suffix in the repository URI. Both channels use the plain Debian
  codename in the deb822 Suites field and the same pinned package signing key.
- Maintain jq and ripgrep once under the updater lock on Debian (APT) and
  SecureBlue (Homebrew core), including when agents are current. Verify the
  ripgrep executable as `rg` and keep check-only runs read-only.
- For missing runtime commands, use the installed sibling
  `ensure-runtime-command` or its checkout source in `scripts/`. Map
  command names explicitly to APT packages or Homebrew formulae. Check
  the resulting executable and keep the formula bin directory available
  to the caller. Request conditional dependencies only on their active path.
- The Debian and SecureBlue `update-ai-clis` wrappers use the same private
  Linux helper. Debian installs globally: its wrapper re-execs the whole
  helper through `sudo`, the helper requires root there, publishes launchers in
  `/usr/local/bin` with releases in root-owned
  `/usr/local/lib/scripts-ai-clis` (mode 0755 so every user can run them) and
  never edits user profiles. SecureBlue refuses root and prefers official
  Homebrew formulae/casks or publisher-maintained taps for supported agents
  and dependencies. Keep tools without a supported Homebrew package, such as
  Swival, in the invoking user's `~/.local` tree while using Homebrew for their
  available dependencies (uv for Swival). Keep the helper in both installer
  lists and keep the installed-name and checkout-relative lookup working.
  Verify every selected executable before recording a successful result.
  For Debian Bun and OpenCode keep both distribution checks mandatory.
  Use the registry signature and integrity value, then require identical
  bytes from the matching GitHub tag and digest-checked release asset.
  Check the baseline variant separately from the other x64 builds.
  Cover selectors with a hyphen in Bash associative maps after formatting.
  Keep the managed PATH directories user-owned or administrator-controlled,
  and check which executable a new session resolves before claiming it is
  available. Probe SecureBlue Bash with an interactive login because its
  interactive startup adds Homebrew to PATH. Run the bounded Bash probe in
  its own session so terminal job control cannot suspend it. Exercise the
  probe from a pseudoterminal as well as the piped test harness.
  Leave protected profiles alone
  when the probe already sees the expected executable.
  Use the tests in [test_ai_cli_updates.pl](../../../tests/test_ai_cli_updates.pl)
  for offline selector, version, conflict and failure coverage. The Copilot
  CLI version banner ends its SemVer token with a sentence period.
  Swival uses uv with a private managed Python. Use Homebrew core uv on
  SecureBlue and the verified official Astral archive on Debian. Bind the
  selected Swival wheel to the official PyPI metadata and its hash. Keep
  system Python, Swival profiles, and optional sandbox installations separate
  from agent delivery.

- Swival's user MCP configuration is TOML under the XDG configuration root.
  Register only the xerj stdio command. Validate staged TOML with the client
  in an isolated config directory and preserve inference and sandbox settings.

- `secureblue/setup-clamav.bash` must not write `ScanOnAccess`: that directive
  only applies to ClamAV <= 0.101. Current releases enable on-access scanning
  through `OnAccessIncludePath`, with `clamonacc` performing the scans, so
  reruns must also delete the obsolete directive left by older configurations.
  Keep `/var/log/clamav` root-owned and non-writable by the service.
  Check existing directory ownership and mode after migration. Keep
  `clamd.log` in its daemon subdirectory under the existing SELinux
  mapping. Only that directory uses the resolved service identity for
  rotation. Keep the previous daemon logs in the root-managed rule.
- A script was added to the directory but not to `*_SCRIPTS` or the README.
- A source script is missing its extension, or an installed name still
  contains `.bash`, `.ksh`, `.sh`, `.pl`, or a bundled `.yaml` suffix.
  Source files always carry an extension; install targets strip it.
- Two OS-specific targets were installed into the same `BINDIR`; they share
  command names and cannot coexist.
- `install-secureblue` installs units under `${PREFIX}/lib/systemd/user`
  (`SYSTEMD_USER_UNIT_DIR`) and never deletes `${BINDIR}/systemd`.
- A new inline `perl -e`/`-n`/`-c` program appeared in
  a shell script; move it to a focused helper installed by the target.
- An option that changes an OpenBSD first-boot task was not carried into the
  generated `/upgrade.site` and `/etc/rc.firsttime`. Quoted here-documents do
  not interpolate, so write the policy variable outside the block and define
  it before `main` runs; patch an older managed block only at its known call
  site. Keep the option documented in the platform README.
- GNU-only options in `openbsd/`: bare `mktemp`, `sort -V`, `sed -r`,
  `readlink -e`, `find -printf`, `xargs --null`.
- Linux commands or paths in `openbsd/`: `systemctl`, `apt`, `run0`,
  `/etc/systemd`, `/proc`, `/etc/os-release`.
- Bashisms in `openbsd/`: `local`, `declare`, `readarray`, `mapfile`,
  here-strings, process substitution, `$'...'`.
- Missing executable bit or a shebang on a sourced `shell/` helper.
- The correctness validator audits only high-confidence patterns inside
  here-documents (remote pipe to shell, unguarded `rm -rf`, recursive
  `chmod`/`chown`, `find /`, bare `mktemp`). Review other generated code
  manually.

## Maintenance & Continuous Learning

After using this skill to modify the repository, review this skill and the
applicable agent instructions as part of the task's final synchronization
step. Update this skill when procedures, tools, configuration, assumptions,
validation commands, or reusable knowledge have changed. Correct guidance
that proved inaccurate and keep examples and validation steps aligned with
the repository. Add only knowledge that will help future work; omit
execution-specific notes and cosmetic edits. Review affected specialized
agent instructions for consistency and run
`make check-agent-knowledge` (or
`perl scripts/validate-agent-knowledge.pl --scope worktree`). The automated check
covers structure and resolvable local references; semantic relevance still
requires review. Report the synchronization result in the final summary and
do not claim completion if it was skipped or failed.

## References

- [Root agent instructions](../../../AGENTS.md)
- [Makefile](../../../Makefile)
- [Debian scripts](../../../debian/README.md)
- [OpenBSD scripts](../../../openbsd/README.md)
- [SecureBlue scripts](../../../secureblue/README.md)
- [Interactive shell helpers](../../../shell/README.md)
- [Correctness validator](../../../tests-format/validate-correctness.sh)

Use a fresh Cabal project build directory for each SimpleXMQ checkout.
The embedded Git revision can otherwise survive an incremental build. Keep
Cabal's dependency store separate. Install `debian/ghcup-build.bash` as
`ghcup-build` alongside the updaters. Pass it to each transient build unit
as a systemd credential so it is readable with ProtectHome enabled. Keep
GHCup, its tools and the Cabal store in the unit's own state. Verify the
GHCup binary against official checksums and verify pinned metadata includes
both requested versions before changing the pins.
Keep GHC and Cabal pins equal for Ianus, SimpleXMQ and Chat Relay.
Use the private build state for candidate manifests and Cabal plans.
Explicit MQ and Relay commits are for build-only reproduction. Test
both source and installed recovery helper lookup after changes.
Check Ianus activation before recording the installed revision.
For Ianus, compare the revision, binary checksum, backend and pinned tool
versions, then verify the freshly prepared
`vendor/current/sources.lock` against its snapshot name and installed record.
Check both SimpleX entries. Only use the preparation script digest for older
projects with the pinned vendor layout. Scope GHCRTS to the build command
so the unit tests and version probe use compiled defaults. Compile the
integration suite but reserve its execution for a private lab.

Compare the Ianus updater's `check_storage` allowlist with the selected
revision's `config/ianus.toml` and `src/Ianus/Config.hs`. Test both backends
with and without optional keys in `tests/test_release_updates.pl`. Leave
`require_existing_identity` enforcement to Ianus and preserve the site value.

For Ianus revisions with LinkRegistry/Postgres.hs, run the checkout's
`build-record.py check-backend` under the build user on the dry-run and
compiled plans. Pass the explicit temporary plan path. Set `-Werror` for the
Ianus package in the selected project's local configuration so build, test
and list-bin agree and vendored packages retain their own warning policies.
Never retry a failed check with the older jq
path. Bump BUILD_POLICY when existing installation stamps cannot establish
that a new build requirement was met.

For PostgreSQL, exercise release asset names and INI mismatches with
`prove tests/test_release_updates.pl`. Check the actual Cabal flags in
the transient unit. SimpleXMQ servers require server_postgres in addition
to client_postgres. Ianus uses its own project file for every Cabal step.
A matching version banner cannot distinguish SimpleXMQ server backends.
Bind a PostgreSQL master skip to both the full commit and binary digest.

For SimpleX master builds, read the final line from quiet Cabal list-bin
output and verify its canonical path belongs to the current build directory.
Use the pinned SQLCipher gitlink for the Relay, then rehearse migrations on
a verified offline copy before starting it on production state. Avoid
GHCRTS on Cabal commands that can launch dependency Setup executables.
Install `debian/simplex-relay-check.py` as `simplex-relay-check` alongside
the Debian updater. Use the `.py` suffix when running from the source tree and
locate it relative to the resolved updater path. The Python helper checks
both rehearsal databases in read-only mode against their cold copies.
