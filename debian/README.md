# Debian scripts

Bash administration helpers for Debian-based systems. Support varies by script;
repository setup scripts validate the distribution, release, and architecture.
System installation and maintenance steps require root access. Scripts whose
entire operation needs root re-exec themselves through `sudo`; scripts that
elevate only individual steps use `sudo` for those commands. Downloads and
package installation require network access.

From the repository root, install with `make install-debian`. Installed commands
omit the `.bash` extension and default to `/usr/local/bin`. The `update-haskell`
command uses `SBINDIR` (default `/usr/local/sbin`). To run a source file,
use `bash debian/<script>.bash` as your normal user; global-root scripts request
elevation automatically.
The release updaters use the auxiliary `release-verify.pl` helper, and
`rpi-update-safe` uses `bootargs.pl`; both are installed beside the commands
without their source extension and are not intended to be called directly by
users.

| Script | Purpose |
| --- | --- |
| [add-gh-cli-repo.bash](add-gh-cli-repo.bash) | Adds the official GitHub CLI APT repository with a deb822 source and a fingerprint-checked keyring, then installs `gh`. |
| [add-gnupg-repo.bash](add-gnupg-repo.bash) | Configures the official stable GnuPG repository on Debian bookworm and trixie (amd64, arm64, i386) and refreshes APT. Use `--devel` to select the development repository. Inspect package candidates with `apt-cache policy gnupg2`. |
| [add-i2pd-repo.bash](add-i2pd-repo.bash) | Adds the Purple I2P APT repository with a fingerprint-checked keyring, installs `i2pd`, and starts its service on supported init systems. |
| [add-lynis-repo.bash](add-lynis-repo.bash) | Adds the CISOfy APT repository with a fingerprint-checked keyring and installs Lynis. |
| [add-tor-repo.bash](add-tor-repo.bash) | Adds the Tor Project APT repository with a fingerprint-checked keyring, installs Tor, and configures its service. |
| [ai-purge-history.bash](ai-purge-history.bash) | Deletes Codex, Copilot, Claude Code, OpenCode, and project-local Swival history/state while retaining configuration and credentials. Crush data is preserved unless `--include-crush-data` is given. Supports `--dry-run`/`-n` or `DRY_RUN=1`. |
| [clean-logs.bash](clean-logs.bash) | Deletes compressed logs under `/var/log` and `.old` files older than 7 days in `/var/log`, `/var/tmp`, `/tmp` and `/etc`. Real deletion requires `--force`; `--older-than DAYS` changes the age. |
| [enable-tor-transport.bash](enable-tor-transport.bash) | Installs Tor transport support and rewrites APT sources to use it, keeping timestamped source backups. |
| [install-hardened-malloc.bash](install-hardened-malloc.bash) | Builds GrapheneOS hardened_malloc on Debian 13 and configures global preloading; supports amd64 and arm64. |
| [isolated-build.bash](isolated-build.bash) | Shared build helper for btop and Lyrebird. The updaters load it from their own directory. |
| [sync-website.bash](sync-website.bash) | Synchronizes a deployed website from GitHub, using `gh`, Git, or a ZIP fallback; applies permissions and restarts the configured service. |
| [sysupgrade.bash](sysupgrade.bash) | Updates APT packages, runs full-upgrade and cleanup, handles service maintenance, and collects system information. |
| [update-ai-clis.bash](update-ai-clis.bash) | Installs or updates selected coding agents. See the [distribution and PATH details](../docs/update-ai-clis.md). |
| [update-argon-one-v3.bash](update-argon-one-v3.bash) | Updates Argon One V3 EEPROM and fan/power-button scripts; supports reboot options. |
| [update-btop.bash](update-btop.bash) | Builds and stages btop++ in an [isolated source build](#isolated-source-builds). Publishes selected outputs under `/usr/local`. |
| [update-fastfetch.bash](update-fastfetch.bash) | Verifies the latest Fastfetch package against the GitHub release digest and checks Debian package metadata before installing through APT. |
| [update-golang.bash](update-golang.bash) | Installs the latest stable Go from official tarballs into `/usr/local/go` and updates the system PATH. |
| [update-haskell.bash](update-haskell.bash) | Maintains an existing root-managed GHCup toolchain and checks HLS compatibility with the active GHC. |
| [update-ianus.bash](update-ianus.bash) | Builds Ianus from source with a pinned GHCup toolchain and runs its unit tests before installation. |
| [update-lyrebird.bash](update-lyrebird.bash) | Builds the Lyrebird Tor transport with Go and Make in an [isolated source build](#isolated-source-builds). Publishes the binary in `/usr/local/bin`. |
| [update-monero.bash](update-monero.bash) | Updates Monero CLI binaries, configures `monerod`, and optionally builds and configures monero-lws. Verifies the signed hash list against the pinned binaryFate fingerprint and the upstream systemd unit against a pinned SHA-256. The LWS account is auto-detected (`monero-lws` if present, else the monerod user). Override with `LWS_USER`/`LWS_GROUP`. The [LWS listeners](#monero-lws-listeners) default to loopback. |
| [update-msedit.bash](update-msedit.bash) | Installs or updates Microsoft Edit from precompiled GitHub release binaries. |
| [update-openrsync.bash](update-openrsync.bash) | Builds and installs openrsync, installing build dependencies through APT. |
| [update-signify.bash](update-signify.bash) | Builds and installs the portable OpenBSD signify utility. |
| [simplex-recovery.bash](simplex-recovery.bash) | Private snapshot, migration and activation helpers installed beside the updater. |
| [update-simplex-servers.bash](update-simplex-servers.bash) | Installs or updates SimpleX SMP, XFTP, chat relays and Coturn for WebRTC on Debian 13+ amd64 and arm64. |
| [update-xd-torrent.bash](update-xd-torrent.bash) | Builds XD as an unprivileged account and installs the system unit defined by this repository. The service runs as `xd`. `--skip-service-and-user-setup` skips service setup. |
| [update-xerj.bash](update-xerj.bash) | Installs verified upstream xerj assets through APT on Debian 13 or later. |
| [rpi-update-safe.bash](rpi-update-safe.bash) | Runs `rpi-update` without rebooting on Raspberry Pi 5, repairs the DTB, and rebuilds and validates the initramfs for each installed boot image, including the `kernel8.img` fallback. Requires root. Backups cover the boot files replaced by the wrapper. |

For unattended Pi 5 updates, run the installed command from root's crontab.
For example, `0 4 * * 0 /usr/local/bin/rpi-update-safe` runs on Sundays at
04:00 with the default install prefix. The wrapper sets `SKIP_WARNING=1` for
the official updater and disables automatic reboot. An unexpected prompt,
such as a legacy NOOBS fstab repair, receives end-of-file and fails.
[Official rpi-update source](https://github.com/raspberrypi/rpi-update/blob/master/rpi-update)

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

Examples from the repository root:

```bash
bash debian/clean-logs.bash --dry-run
bash debian/clean-logs.bash --force --older-than 7
bash debian/ai-purge-history.bash --dry-run
bash debian/update-monero.bash --help
bash debian/update-argon-one-v3.bash --help
```

For website deployment, inspect the repository, destination, and service settings
before running the synchronization script: it replaces deployment contents.
The script filters known repository-only documentation, Git metadata, agent
instructions, development settings, tests, caches, and editor backups from both
the staged source and the public destination. It removes these known paths from
older deployments while preserving the active `.sync.lock` and public site
assets. Validate filter changes only against temporary trees; do not run the
deployment script against a production document root as a test.
Run history cleanup as the user whose data should be removed; set
`SWIVAL_PROJECT_HOME` to select a different project.

`enable-tor-transport` installs the transport using the existing APT
configuration before rewriting sources. That initial update can contact
mirrors directly. In deb822 `.sources` files the conversion applies to
each HTTP and HTTPS mirror in `URIs`, including indented continuation
lines. Existing Tor and local sources are preserved. Review the effective
sources and Tor service before refreshing package indexes.

## Global Haskell tools

On a host with an existing root-owned GHCup installation under `/opt/.ghcup`,
use `sudo /usr/local/sbin/update-haskell --check` to check the stable latest
versions. Run the same command without `--check` to update them. The updater
uses `/var/lib/update-haskell` for its lock and temporary state,
`/var/log/update-haskell.log` for its private log, and the `haskell-build`
account for HLS source builds and executable probes.

To update the updater itself, clone the scripts repository and run
`sudo make install-debian` from its root. The default installation replaces
`/usr/local/sbin/update-haskell` in place, so the existing VPS3 cron job
uses the new version on its next run. Cron, logrotate, and the build account
are configured by the host administrator. If uninstalling the command,
disable its cron entry first.

## System maintenance

When a required command is absent, the Linux runtime helper installs its
mapped Debian package with APT and checks that the executable is available.
For example, the ZIP fallback in website synchronization needs `unzip`,
and xerj release attestation needs `gh`. These dependencies are requested
only when the corresponding operation runs.

`sysupgrade` keeps locally modified APT configuration files and reports
failures in mandatory phases after all phases have run. It stores audit
and system reports in the private root-owned directory
`/var/log/scripts-sysupgrade` and prunes reports older than seven days.
Use `--skip-audit` to omit the Lynis and systemcheck phase while keeping
the system information report. Process summaries use executable names.

### Isolated source builds

Keep [isolated-build.bash](isolated-build.bash) beside the btop and
Lyrebird updaters. The Debian installer ships all three. On systemd hosts
the helper runs each build in a transient service with its own dynamic
identity, read-only credentials and private cache. This requires
`systemd-run` and a manager supporting `LoadCredential`. Check the same
requirements when probing an installed btop version.

On other init systems, reserve the non-login account `btop-build` or
`lyrebird-build` and a primary group with the same name for that updater
alone. Each account needs its own UID and GID and a login shell of
`/usr/sbin/nologin` or `/bin/false`. The helper leaves account management
to the administrator. It requires `flock`, `setpriv` and permission to
create a PID namespace with `unshare`. It serializes each account's
builds, drops supplementary groups and waits for the worker and its
children to exit before inspecting output.

Both backends use a disposable workspace. The publisher checks regular
files and their parent paths, then stages selected outputs as root beside
the destination. A failed build leaves installed binaries in place.
Review the upstream sources separately before trusting the software.

### Monero LWS listeners

With `--install-lws`, service setup binds HTTP to `127.0.0.1` on port 8443
for wallets and 8444 for administration. Keep that layout for the local
Tor and I2P forwards or a trusted TLS proxy running on the same host.
Review the proxy's certificate, client access policy and local forwarding
before enabling remote clients.

For native HTTPS, configure `rest-ssl-key` and `rest-ssl-certificate` in
`/etc/monero-lws/monero-lws.conf` first. Use absolute paths to existing
PEM files readable by the service with `ProtectHome=true`. Keep the key
private. Set `LWS_REST_ADDR` to an HTTPS IP listener and port on each run.
`LWS_ADMIN_REST_ADDR` controls administration separately. Both variables
also support a second address with the `_V6` suffix. Preserve a matching
local backend for any configured forwards. The installer checks file
presence. Verify the certificate chain and server identity from each
client before sending wallet information.

Service setup replaces all previous REST listeners. Review old external
bindings and firewall rules before updating. `FIREWALL_TCP_PORTS`
defaults to `18080`, and the installer leaves existing rules in place.
Add only the required ports for direct HTTPS access. A binary-only
update with `--skip-service-and-user-setup` leaves the old configuration
and active listeners unchanged.

### Ianus

Run `sudo update-ianus` to install or update from the official Ianus main branch.
The updater requires systemd. It installs build prerequisites with APT and
provisions GHC 9.14.2 and Cabal 3.16.1.0 with GHCup in its private build state.
Ianus uses the same pinned versions as SimpleXMQ master. Select an Ianus
revision compatible with GHC 9.14.2 and the prepared dependencies.
`--commit FULL_SHA` selects only the Ianus revision. Current Ianus fetches
SimpleX Chat and SimpleXMQ from their respective master branches on every
run. Older revisions retain their pinned archives.

The updater applies `-Werror` to the Ianus package for both backends. On current revisions,
it runs Ianus's `scripts/build-record.py check-backend` with Debian Python 3
on the dry-run plan and again after compilation. Both checks must confirm the
selected driver for Ianus, SimpleX Chat and SimpleXMQ before unit tests run.
Older SQLite revisions with two project files use their legacy jq check.

The updater skips a rebuild only when the Ianus commit, installed binary
checksum, backend, tool versions, build policy and freshly prepared sources match
`/var/lib/ianus-installed-revision`. Older stamps trigger one rebuild.
`--build-only` always builds, runs unit tests and checks the binary version.
It leaves the candidate, `sources.lock` and Cabal's `plan.json` in
`/var/lib/ianus-build/` without deploying or updating the installed record.
The integration suite is compiled and requires a private lab to run.

Before upgrading, back up the stopped service's full state, including both
identity databases, link registry and markers, plus configuration and keys.
Installation preserves existing configuration and restarts only an active
service. Before recording an active installation the updater checks
for five seconds of uninterrupted activity with zero automatic restarts.
If activation fails, check `journalctl -u ianus.service` and storage compatibility
before restoring. The deployment script is executed as root from the selected
Ianus checkout. Review that revision and use `--commit` to select it.
Remote administration defaults to disabled. A restart clears all
operator grants.

On first install, set the SMP and XFTP URIs in `/etc/ianus/ianus.toml`,
provision `db-key` and validate the configuration before enabling the unit.
For a new encrypted registry, set `storage.encrypt_links = true` before
initialization and provision `links-key` through a systemd `LoadCredential`
drop-in as described in Ianus INSTALL.md. This option does not convert an
existing registry.

#### Ianus with PostgreSQL

Use the same option on every install and update. The default remains SQLite
with optional SQLCipher. The selected upstream Ianus commit must support
the PostgreSQL link registry as well as both SimpleX client stores.

```sh
sudo update-ianus --postgresql --build-only
sudo update-ianus --postgresql
```

The updater uses its GHCup toolchain, Python 3 and libpq-dev. It selects
`cabal.project.postgres` throughout the build and verifies the Cabal plan
and binary. A fresh template sets `backend = "postgresql"`, `encrypted = false`
and `encrypt_links = false` in `[storage]`. Existing TOML is preserved.
Keep storage keys on individual lines as in the shipped template, with a
quoted absolute directory. Unsupported layouts and backend mismatches stop
deployment. A build-only run can target either backend.

Provision a dedicated UTF-8 database and login with permission to create
schemas. Configure the relays and place a single libpq connection string
in `/etc/ianus/postgres-dsn` (root-owned, mode 0600). The installed service
loads it as `postgres-dsn`. Review existing drop-ins for stale key mappings.
Follow the [Ianus PostgreSQL guide](https://github.com/daviduhden/ianus/blob/main/docs/postgresql.md)
for offline validation and first initialization before enabling the unit.
Back up all three schemas at the same stop as the complete local state
and binding. Keep a deployment with a local `links.sqlite3` on its original
build until a separate offline migration has been verified.

### SimpleX SMP and XFTP

`update-simplex-servers smp`, `update-simplex-servers xftp` and
`update-simplex-servers all` install or update the selected servers.
The default selects the highest numeric tag from all GitHub release pages,
including numeric tags marked prerelease. It excludes drafts and development
versions such as beta, alpha, RC, nightly, and experimental releases.
Use `--version vX.Y.Z` to select a specific eligible release. The updater checks
the SHA-256 digest from GitHub release metadata and probes the selected
Ubuntu 24.04 build on Debian as an unprivileged account before publishing it.
Installation checks package status and installs missing prerequisites for the selected mode.
The read-only `--check` mode requires curl, Perl, sha256sum and trusted CA certificates
to be available beforehand. Coturn remains an explicit APT update target.

First-time installations create a systemd unit and service account. Choose
one network mode to initialize the configuration and start and enable the
selected units:

```sh
update-simplex-servers all --setup-clearnet simplex.example.com
update-simplex-servers all --setup-tor
update-simplex-servers all --setup-dual simplex.example.com
```

- **Clearnet** publishes the supplied DNS name and checks the local TCP
  listener. Point the DNS records to the server and allow incoming traffic
  on the selected ports at the firewall.
- **Tor only** adds an onion service per server to `/etc/tor/torrc`. Its
  systemd drop-in restricts incoming and outgoing IP traffic to loopback
  using cgroup eBPF filtering. Keep the server ports closed to external
  traffic at the host firewall.
- **Both networks** sets `host = public.example.com,<address>.onion` in the
  same INI for a single server identity. The systemd drop-in adds a Tor
  dependency and allows normal direct traffic. Configure DNS and the firewall
  in the same way as for clearnet.

SMP uses TCP 5223 and XFTP uses TCP 443 in all three modes. With `all`,
both services use the supplied public name on their respective ports. Run
the commands for `smp` and `xftp` individually to use different names.
Both Tor modes check onion TCP reachability through SOCKS on
`127.0.0.1:9050`. Check public reachability from a client on another network.

Setup installs missing prerequisites from Debian APT and initializes in a
private staging tree. The updater publishes the complete INI and certificate
directory after writing the systemd policy, so you can retry an interrupted
setup with the same mode and hostname. Setup options are for new deployments
and retries. Change the network mode of an existing server manually to
preserve its identity and data.
XFTP stores uploads in `/srv/xftp` with an initial 20 GB quota.
The updater prints the hostnames and ports. Creation passwords are in the
`[AUTH]` section of the INI files under `/etc/opt/simplex/` and
`/etc/opt/simplex-xftp/`.

Without a setup option, use the official guides to initialize a new service.
For an existing SMP/XFTP installation such as VPS3, run
`sudo update-simplex-servers all` without a setup option. This preserves existing
units, drop-ins, configuration ownership, identities and payloads, and skips
binaries that match the release digest. Review the selected release's storage
changes before updating. SMP journal installations need a separate migration
before SimpleXMQ 7.1 or later. Use the matching backend for every update.
If setup would change an existing binary, update without setup first and
then repeat setup at the same release. The cold snapshot contains
`binary`, `config/` and `state/`. Older snapshots used a single basename.
Inspect them manually before attempting recovery.

On VPS3, run `update-simplex-servers all --check` as the administrative user
to compare the installed binaries with the selected release digests. Check mode
uses the same selector as updates and downloads only release metadata. Use the
`chat-relay` target with `--check` for the installed relay CLI. Coturn updates
are handled separately by Debian APT.

Run `sudo update-simplex-servers all --refresh-apache` to publish the
generated SMP and XFTP information pages through the installed
`simplex-site-refresh.service`. The option requires existing active services
and can also republish their pages when the binaries are already current.
Apache serves the refreshed files for both HTTPS and onion visitors without
a reload. Review any commit-pinned `source_code` URLs in the INI files when
changing releases.

#### PostgreSQL for SMP and XFTP

`--postgresql` selects the official `-postgres-ubuntu-24_04-` assets with
the same release digest checks. Use `smp`, `xftp` or `all`. The first
command below installs the binaries, disabled units and service accounts
on a fresh host. Prepare PostgreSQL before running a setup command.

```sh
sudo update-simplex-servers all --postgresql
# After provisioning both databases, initialize a new deployment once.
sudo update-simplex-servers all --postgresql --setup-clearnet simplex.example.com
```

Setup also supports `--setup-tor` and `--setup-dual FQDN`. Use a local
PostgreSQL server with peer authentication on the default Unix socket.
Provision the following dedicated logins, databases and empty schemas.
Each login must own its schema. The updater does not create database
roles, databases or schemas. It checks access as the service user.

| Target | Login | Database | Schema | PostgreSQL data |
| --- | --- | --- | --- | --- |
| SMP | `smp` | `smp_server_store` | `smp_server` | Queues and messages |
| XFTP | `xftp` | `xftp_server_store` | `xftp_server` | File metadata |

New INIs select `database` for both `store_queues` and `store_messages`
or for `store_files`. New units authorize upward schema migrations on
startup. XFTP payloads remain in `/srv/xftp`. Keep configuration, keys
and local state together with consistent PostgreSQL backups. The updater's
local snapshots exclude database contents.

For updates, omit setup options. Existing INIs and units are preserved.
A different storage mode requires an offline migration first. Keep
the previous binary and database backup together until verification.

```sh
update-simplex-servers all --postgresql --check
sudo update-simplex-servers all --postgresql
sudo update-simplex-servers all --postgresql --build-master --build-only
sudo update-simplex-servers all --postgresql --build-master
```

In PostgreSQL mode, release-mode `all` covers SimpleXMQ. With
`--build-master`, `all` also builds and updates PostgreSQL Chat Relay. Coturn
rejects this option. Master builds for SimpleXMQ enable both
`server_postgres` and `client_postgres`. Activation requires installed
units. Add `--refresh-apache` explicitly for the VPS3 publisher.

#### Build the latest master commit on VPS3

Run `sudo update-simplex-servers all --build-master` to build and activate the
current upstream `master` commit. Add `--build-only` to stop after artifact
verification. SimpleXMQ and Chat Relay master use GHC 9.14.2 and Cabal
3.16.1.0 from GHCup. With `all`, Chat Relay builds separately. Both units
keep independent GHCup and Cabal state. The Relay rebuilds when the saved
toolchain versions differ from the current pins or are absent. Debian
supplies the native build prerequisites. A transient systemd service runs the build with an unprivileged
identity, one Cabal job, a 2200 MiB memory ceiling and a low-priority quota of one vCPU. The build
uses GHC without optimization and caps the compiler heap at 1400 MiB for VPS3.
It requires 10 GiB of free space and keeps the Cabal cache under
`/var/lib/simplexmq-build`. Updates retain recovery snapshots under
`/root/simplex-*`. Review their size periodically.

To repeat a candidate build, pass `--mq-commit FULL_SHA` or
`--relay-commit FULL_SHA` with `--build-master --build-only` for the
corresponding targets. Each unpinned project follows its own master.
Explicit revisions cannot be activated with these options.

Ianus, MQ and Relay leave a separate `*.build.*` directory in their private
build state for each built candidate. The manifest records the revision,
architecture, tool versions, backend, binary hash, elapsed seconds, and
Hackage index timestamp or checksum when available. On hosts exposing
the build service's cgroup v2 memory peak the manifest includes that
measurement as well. Retain the accompanying
Cabal plan and project files with it. These records help compare builds.
Dependency availability, index changes and native libraries can still affect
reproduction. Review disk usage and archive old records manually.

For unattended updates, install the script in a root-owned location and run it
from the root crontab. This example sends output and errors to the journal.

```cron
35 3 * * * /usr/bin/systemd-cat -t simplexmq-update /usr/local/bin/update-simplex-servers all --build-master
```

This tracks development code. Inspect failures with
`journalctl -t simplexmq-update` and `journalctl -u simplexmq-build.service`.
The updater checks the binaries before stopping the services. It updates
existing upstream commit links and publishes the generated pages through
`simplex-site-refresh.service`. Review storage compatibility before restoring
a snapshot after a failed activation.

For an existing unit, the updater stops an active service before replacing the
binary and retains the previous binary, configuration and cold metadata under
a private `/root/simplex-*` directory. XFTP payload files stay in place. If the
candidate cannot start, inspect the backup and reconcile any candidate writes
before restoring. An inactive unit stays inactive.
For manual initialization with the companion AppArmor profiles, initialize the
live directories before loading the profiles. The shipped profiles grant
initialization writes inside the updater's staging tree. Follow the SMP guide
for offline CA key storage and certificate rotation. For XFTP, set
`create_password` under `[AUTH]` to restrict uploads and keep the store log
enabled so uploaded files survive a restart.
[SMP guide](https://simplex.chat/docs/server.html) ·
[XFTP guide](https://simplex.chat/docs/xftp-server.html)

### SimpleX Chat relay

`update-simplex-servers chat-relay` installs the stable SimpleX Chat CLI as
`/usr/local/bin/simplex-chat-relay` using the same release digest verification.
It creates `simplex-relay.service`, the `relay` service account and its data
directory at `/var/opt/simplex-relay`. Use a systemd drop-in to set the
display name before first start, add an avatar from the data directory, or set
`--relay-address-server` to an SMP server of your choice. Keep the arguments
`--relay --headless` and the database prefix `-d /var/opt/simplex-relay/relay`
when overriding `ExecStart`. The chosen display name must match the existing
profile after first start.

```sh
sudo systemctl enable --now simplex-relay.service
sudo journalctl -u simplex-relay.service
```

Both release and master upgrades of initialized SQLite Relays rehearse
the migration on a cold copy and compare the ordered migration names
and integrity of both stores. Keep `simplex-recovery` and
`simplex-relay-check` beside the installed updater. Candidate activation
failures leave the service stopped for compatibility review.

The journal shows the relay address. Back up the relay databases while the
service is stopped before upgrading across database migrations.
For optional channel previews, follow the Caddy setup in the official guide,
using `/var/www/relay-web-channels` for JSON and generated CORS rules.
[Chat relay guide](https://simplex.chat/docs/chat-relay.html)

#### Chat Relay with PostgreSQL

Use `sudo update-simplex-servers chat-relay --postgresql` to build and install
or update a PostgreSQL Relay from SimpleX Chat master. Add `--build-only`
to build and verify without an existing installation or database. PostgreSQL
Relay uses source builds and has no release digest check or `--version` mode.

For installation, provision a dedicated UTF-8 database named `simplex_relay`,
owned by the PostgreSQL role `relay`. The service connects as the Linux account
`relay` through the local PostgreSQL socket with peer authentication. Create
the Linux service account as a `relay` user with a matching group if preparing
it in advance. The generated disabled unit creates `relay_chat_schema` and
`relay_agent_schema` on first start and permits upward migrations. Keep its
database and schema arguments when customizing the service.

Updates require a running Relay and the local PostgreSQL server tools matching
the database major version. The updater stops the Relay, saves its local
state and both database schemas, then restores the dump and rehearses the
migration in a separate socket-only cluster. The local `postgres` account
administers the cluster and an ordinary `relay` login owns the test
database. Both schemas must contain tables and belong to that login
before and after migration. The rehearsal excludes external ACLs and
objects outside these schemas. A failure during rehearsal
restarts the previous Relay. A failed activation leaves the service stopped
for recovery review. An existing SQLite deployment requires a separate data
migration before switching backends.

### WebRTC ICE with Coturn

`update-simplex-servers webrtc` installs or updates Coturn from Debian APT.
The first installation leaves `coturn.service` disabled while you configure
`/etc/turnserver.conf`. Debian's unit already runs as `turnserver` under
systemd. Configure `fingerprint`, `lt-cred-mech`, `realm`, `server-name`
and a dedicated `user=LOGIN:PASSWORD`. Use `syslog` for logging. For TLS,
place the full certificate chain and key at `/var/lib/turn/cert.pem` and
`/var/lib/turn/key.pem`, with the key readable by the service account and
protected from other users. Point `cert` and `pkey` at those paths.

Open the configured listener ports and relay range in your firewall. The
defaults are TCP/UDP 3478, TLS/DTLS 5349 and relay ports 49152–65535. If you
choose the optional TLS port 443, give the service `CAP_NET_BIND_SERVICE`
through systemd and use a listener address where that port is free. SMP, XFTP
and Caddy can also use TCP 443.

Once configured, run `sudo systemctl enable --now coturn.service`.
In SimpleX Chat, open **Settings / Network & Servers / WebRTC ICE servers**
and enter the ICE URLs for the listeners you configured, one per line.
For example, use `stun:turn.example.com:3478` and
`turn:LOGIN:PASSWORD@turn.example.com:3478` for the plain listeners, or
`turns:LOGIN:PASSWORD@turn.example.com:5349` for TURN over TLS.
[WebRTC guide](https://simplex.chat/docs/webrtc.html)

## AI CLI updates

Run `update-ai-clis codex swival` as any administrator account. The wrapper
re-executes the updater through `sudo` and installs globally. It tracks the Debian candidates for its selected
download, metadata and verification tools. APT resolves the declared
dependencies of Crush and Claude Code.
Version discovery uses existing tools when available. An installation or
update refreshes Debian package metadata before installing its prerequisites.

OpenCode, Codex, Copilot and Swival use `/usr/local/bin` launchers for
releases under the root-owned `/usr/local/lib/scripts-ai-clis`; no user
profile is modified. Bun and OpenCode installations require matching
executables from signed npm archives and the corresponding GitHub release.
The updater queries Anthropic's signed
stable APT index in a temporary directory. Crush and Claude Code install under
`/usr/bin`. For a version managed by a different package channel, the
updater reports the existing path. See the [agent matrix and PATH
behavior](../docs/update-ai-clis.md).

Swival uses uv and an isolated Python 3.14 tool environment. The updater
checks the official Astral uv release and uses the Swival wheel from PyPI.
Python packages are installed outside Debian's managed Python environment.

## xerj

```bash
update-xerj
update-xerj codex claude
update-xerj swival
update-xerj --binary-only
update-xerj --help
```

The Debian updater supports amd64 and arm64. It verifies the published
SHA-256 checksum and inspects the Debian package metadata. If the package
requires a newer system C library, it uses the upstream verified static
musl binary in a locally built Debian package. This fallback uses Perl and
the bundled `release-verify` helper. APT manages installation
and dependencies. Both packages install `/usr/bin/xerj`. The
repository's `uninstall-debian` target removes the updater. Use APT to remove
the installed xerj package.

Run as your normal user. Installation requests elevation for system work
and client registration runs with your account. With no selectors, the
updater registers xerj with compatible installed clients. See the
[xerj configuration guide](../docs/update-xerj.md).

The upstream latest release can be a release candidate. Use `--version TAG`
to pin a release. `--verify-attestation` additionally requires an authenticated
GitHub CLI that supports `gh release verify-asset`. Under sudo it uses the
invoking user's GitHub CLI configuration. See the [xerj Debian packaging
documentation](https://github.com/xerj-org/xerj/blob/main/docs/PACKAGING_DEBIAN.md).

## Website publication modes

Run the publisher explicitly as root. The preferred `gh` path and its Git
LFS fetch use the credentials of `GH_USER` (default `admin`). The direct
HTTPS Git and ZIP fallbacks and publication use the invoking account.
`GH_HOST` and `REPO_SLUG` select the source.
Publication uses a separately captured, validated snapshot. The document
tree must be root-owned, contain only regular files and directories, and
deny write access to the web-service account. Keep application data that
requires web-service write access outside the static document tree.

`sync-website.bash` retains in-place copying by default. The deployment mutex
is now a sibling `.<docroot>.sync.lock`, outside the document root. It never
steals locks based solely on PID; after SIGKILL, verify that no deployment is
running before removing a stale lock. INT and TERM exit with 130 and 143 and
release only the owning run's lock.

For Apache and nginx, publication restarts the server once. A Certbot
deploy hook marks successful renewals for one additional restart even
when another renewal fails. Renewal errors produce a warning. A restart
failure aborts publication. Review existing Certbot hooks for overlap.

`--check-atomic` checks whether the configured document root is an existing
symlink to a directory. Administrators can configure that symlink and verify
web-server symlink permissions before choosing `--atomic`. That mode stages
and filters a sibling release, prepares ownership and permissions, and
atomically replaces the public symlink using GNU `mv -T`. A subsequent failure
restores the previous link and attempts to restart the restored service.
Previous releases are retained for operator-managed recovery and pruning.
Keep the sibling parent directory administrator-controlled and on the same
filesystem. The check is structural; it does not validate the server's
virtual-host or symlink policy.

A legacy `.sync.lock` inside the document root also blocks synchronization.
Before upgrading the locking scheme, verify that no old deployment is active
and remove its stale lock explicitly; the new script never removes it.

## Release trust and recovery

`update-golang.bash` validates the exact release filename and SHA-256 against
`go.dev` JSON metadata. It prepares and checks a fresh tree before activation,
serializes updates with a sibling lock, and restores the previous tree if
activation fails or is interrupted. Old trees remain under
`/usr/local/.go-backup.*` for operator recovery/pruning. The lock fails closed;
inspect stale locks before removing them after forced termination.

`update-msedit.bash` requires the SHA-256 digest published in the exact GitHub
release asset metadata. It reads only one regular root `edit` entry and refuses
ambiguous/missing digest metadata. `update-btop.bash` extracts its GitHub
source-tarball fallback into a unique directory, rejecting links, special files,
duplicates, traversal and oversized archives. Go, msedit and btop use core Perl
modules and native tools rather than Python. btop source authenticity
still trusts Git/HTTPS; no independent tag signature is verified.

Argon prepares and validates both installers before executing either. Script
execution now requires both `--eeprom-sha256 HASH` and
`--control-sha256 HASH`, or an explicit `--trust-upstream` decision. Environment
alternatives are `ARGON_EEPROM_SHA256` and `ARGON_CONTROL_SHA256`. Set
`ARGON_EEPROM_SCRIPT` and `ARGON_CONTROL_SCRIPT` to reviewed local regular files
to avoid downloads; the same digest requirements apply. Obtain reviewed hashes
through a trusted channel: calculating a hash from an unreviewed download does
not establish its authenticity. Monero pins the binaryFate fingerprint and the
upstream `monerod.service` SHA-256; `BINARYFATE_FPR` and
`MONEROD_UNIT_SHA256` allow an explicitly reviewed rotation. `--trust-upstream` preserves the upstream
bootstrap option but executes its unpinned contents as root. Reboot options are
unchanged. Never execute these utilities as a validation step.
