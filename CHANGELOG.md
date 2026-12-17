# Changelog

## Unreleased

- Track OpenCode 2.x releases in the Windows AI CLI updater and install or
  update Crush from verified GitHub Windows release archives.
- Re-exec whole-script root helpers through `sudo` on Debian and `run0` on
  SecureBlue, preserving arguments and documented environment settings.
- Harden temporary logs and validator state files with `mktemp` and `umask`.
- Verify Windows Codex release assets against GitHub SHA-256 digests and read
  only expected ZIP entries.
- Make PowerShell profile wrappers opt-in and write the profile atomically.
- Pin APT and Monero signing-key fingerprints; verify the Monero systemd unit.
- Add a smoke test and rollback for `install-hardened-malloc`.
- Make website synchronization reject source symlinks and fail on permission
  errors; validate ZIP fallback entries.
- Require `--force` for `clean-logs` and make Crush data removal opt-in on
  every platform, including Windows `-IncludeCrushData`.
- Move systemd user units out of `BINDIR`, add `DESTDIR`, and stop overwriting
  an existing real `sudo` binary.
- Remove embedded Python from shell scripts in favour of native tools and
  standalone Perl helpers.
- Migrate the agent-knowledge validator, Arti helper, and all Python test
  suites to Perl. Retain Ruff in CI for the standalone Relay SQLite checker.
- Separate SimpleX recovery trees and rehearse upgrades of existing Relays.
  Verify Ianus restarts before recording the installation.
- Track shell and developer installations, honor staged shell destinations
  and preserve modified files during removal.
- Make the permission gate ignore Git-ignored artifacts and fix tracked modes.
- Give every source script a filename extension and strip it only on install;
  move inline interpreter logic into focused helper programs.
- Move Makefile install, uninstall, help, and format loops into
  `scripts/manage-install.sh`, keeping recipes declarative and BSD make
  compatible.
- Replace the embedded Perl mock in `tests/test_tooling.pl` with standalone
  fixtures under `tests/fixtures/`.
- Fix Platform Validation failures: strict shellcheck findings, the OpenBSD
  restricted-PATH `printf` dependency, and the Windows installer validator's
  `findstr` pattern.
- Make the canonical validator tidy across perltidy versions, preserve
  symlink targets on OpenBSD, and skip POSIX-only normalize-files cases on
  Windows while keeping stable snapshot comparisons.
- Fix the remaining platform failures: correctness-probe false positives,
  OpenBSD unveil path resolution for `/tmp`-style paths, and Windows
  normalize-files collision/directory cases.
- Harden Windows `normalize-files` reads by skipping snapshot comparisons on
  handles with unstable metadata, and unveil both original/resolved OpenBSD
  paths with `rwcx` and their parent directories. Run OpenBSD regressions
  with `TMPDIR` under the workspace and `NORMALIZE_FILES_NO_SANDBOX=1` because
  the VM veil rejects temporary trees.
- Run the Debian website-sync filter test only on Linux, leaving the OpenBSD VM
  to exercise the ksh implementation.

## 1.0.0

- Initial public version metadata.
