# Architecture

The repository is a collection of self-contained administration programs.
Each source script carries an extension (`.bash`, `.ksh`, `.sh`, `.pl`, or `.py`);
install targets remove it from the installed command name. Scripts do not
require a shared runtime library, but focused helpers such as
`release-verify.pl`, `bootargs.pl`, `xerj-config.pl`, and `rename-link.pl`
are installed beside their caller when non-shell logic is needed.

- `debian/`: Bash 4+, GNU utilities, APT, systemd;
- `openbsd/`: base `ksh`, `doas`, `rcctl`, native tools;
- `secureblue/`: Bash, `run0`, rpm-ostree, Homebrew, systemd user units;
- `perl/`: portable Perl 5.10.1+ programs using core modules;
- `windows/`: batch installers/launchers and PowerShell utilities;
- `scripts/manage-install.sh`: POSIX install/uninstall/help/format logic used by the Makefile;
- `tests-format/`: POSIX validators and formatters, bundled configuration
  for external projects, and regression tests for portable programs;
- `tests/`: isolated regression suites;
- `scripts/` also contains the standalone agent-knowledge validator and
  the shared Linux agent delivery and XERJ client-discovery helpers;
- `shell/`: sourced interactive Bash helpers.

## Entry points and data ownership

The Debian and SecureBlue `update-ai-clis` entry points delegate to the
shared Linux implementation. It selects the distribution method for each
agent and checks the executable that an interactive session resolves.
Windows implements the same selection interface in PowerShell.
`update-xerj` handles delivery of xerj and registration of its stdio MCP
server. The POSIX variants share the client discovery and configuration
helpers. See the [agent delivery matrix](update-ai-clis.md) and the
[MCP configuration matrix](update-xerj.md) for platform boundaries.

The POSIX Makefile passes manifests and destination paths to
`scripts/manage-install.sh`. Installation records describe files published
by each target. Windows maintains a separate inventory under its per-user
installation root and generates wrappers that resolve the installed script
and interpreter. The public Perl program manifest is shared by both installers.

## Trust boundaries

Downloads are untrusted until a documented checksum, signature, or exact
GitHub asset digest is verified. The remaining trust boundary is stated in the
platform README for each updater. Administrative scripts are reviewed before
execution; tests use temporary trees and mocks, never a live system.

## Transactions

Release updaters use the transaction offered by their delivery mechanism.
Direct binary downloads can stage a verified candidate beside the destination.
APT and Homebrew manage their own transactions. Website synchronization
supports an opt-in atomic symlink release and a compatible in-place mode.
Stale locks require inspection before removal.

The Debian, OpenBSD, SecureBlue, Shell, developer and Perl make targets preflight their
destinations and record the files they install. Uninstall preserves files whose
contents have changed. A reinstall replaces same-name scripts and launchers, including
untracked copies. When platforms share a command directory, the latest installer takes ownership of overlapping commands. SecureBlue
service units still require a matching install record or explicit adoption
of an identical legacy unit with `ADOPT_LEGACY=1`. Use trusted destination
directories that are writable only by the owning administrator or user.

Each managed entry is committed when its new record replaces the old
one. A trapped failure between the two renames restores the previous
file and owner. Earlier successful entries remain installed. After an
uncatchable interruption inspect `.scripts-stage.*` and `.scripts-install.lock`
before retrying. Compare the candidate and previous file with the family
record, and retain the evidence until the owning entry is consistent.

## Tests and CI

`make check` is the read-only validation gate. `make test` runs isolated
regressions after validation. Both GitHub Actions workflows use only
`workflow_dispatch`. Agent Knowledge Validation checks repository guidance.
Platform Validation runs Ubuntu, Debian 13 in a container, native
Windows, and an OpenBSD 8.0 VM. SecureBlue delivery logic is exercised with
Linux fixtures. SecureBlue image and policy behavior require a SecureBlue host.
