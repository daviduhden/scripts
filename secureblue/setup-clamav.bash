#!/bin/bash
set -euo pipefail

# Preserve the original path and arguments so require_root can re-exec the
# script through run0 without losing user-supplied options.
if [[ -n ${BASH_SOURCE[0]:-} ]]; then
	SCRIPT_PATH="${BASH_SOURCE[0]}"
else
	SCRIPT_PATH="$0"
fi
if command -v readlink >/dev/null 2>&1; then
	SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH")"
fi
SCRIPT_ARGS=("$@")

# SecureBlue ClamAV setup script. Requires root; re-executes through run0.
#
# Layers the ClamAV packages with rpm-ostree, then configures freshclam, the
# clamd scan instance, on-access scanning (clamonacc), log rotation, a daily
# periodic scan, SELinux file contexts, and ownership/permissions for ClamAV's
# state and log directories. It writes under /etc, /var/lib, /var/log,
# /var/spool/quarantine, /run, /usr/local/sbin, and /etc/systemd/system, and
# enables the corresponding services.
#
# rpm-ostree changes are staged into a new deployment: a newly layered package
# (and its service account) may not be usable until after a reboot. Re-running
# the script is intended to converge the configuration rather than duplicate
# it.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

###################
# Logging helpers #
###################

log() {
	printf '%s [INFO]  %s\n' \
		"$(date '+%F %T')" "$*"
}
warn() {
	printf '%s [WARN]  %s\n' \
		"$(date '+%F %T')" "$*"
}
error() {
	printf '%s [ERROR] %s\n' \
		"$(date '+%F %T')" "$*" >&2
	exit 1
}

require_root() {
	if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
		return 0
	fi
	if ! command -v run0 >/dev/null 2>&1; then
		error "Root privileges are required and run0 was not found."
	fi
	log "Re-executing this script via run0 to gain root privileges..."
	exec run0 -- "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
}
have_cmd() { command -v "$1" >/dev/null 2>&1; }
require_cmd() {
	command -v "$1" >/dev/null 2>&1 ||
		error "Required command '$1' not found"
}

# Fedora's ClamAV account naming has varied across releases/packages
# (clamav vs. clamscan). Resolve a usable service account dynamically for
# Atomic 44+ instead of hard-coding one name.
CLAMAV_USER=""
CLAMAV_GROUP=""

resolve_clamav_account() {
	for candidate in clamav clamscan; do
		if id -u "$candidate" >/dev/null 2>&1; then
			CLAMAV_USER="$candidate"
			break
		fi
	done

	[[ -n $CLAMAV_USER ]] || error \
		"No ClamAV service user found (tried: clamav, clamscan)." \
		"If ClamAV was just layered with rpm-ostree, reboot" \
		"first so the package creates its service user."

	CLAMAV_GROUP="$(id -gn "$CLAMAV_USER")"
	[[ -n $CLAMAV_GROUP ]] || error \
		"Could not resolve primary group for $CLAMAV_USER"

	log "Using ClamAV service account: ${CLAMAV_USER}:${CLAMAV_GROUP}"
}

########################
# PACKAGE INSTALLATION #
########################

# Lay missing packages one at a time so a single unavailable package does not
# abort the rest. A failed layering is only a warning here; the later service
# account and command checks surface an unusable environment.
install_packages() {
	log "Installing ClamAV packages"

	for pkg in clamd clamav clamav-freshclam \
		policycoreutils-python-utils; do
		if ! rpm -q "$pkg" >/dev/null 2>&1; then
			rpm-ostree install -y "$pkg" ||
				warn "Failed to layer $pkg" \
					"(may already be installed)"
		else
			log "$pkg is already installed, skipping"
		fi
	done
}

##########################
# FILESYSTEM PERMISSIONS #
##########################

# The scan jobs run as root. On upgrades, take the old shared directory
# out of service ownership before preparing clamd's writable subdirectory.
prepare_log_directories() {
	local directory=$1
	[[ ! -L $directory ]] || error "Refusing a linked ClamAV log directory"
	install -d -m 0750 -o root -g "$CLAMAV_GROUP" "$directory"
	[[ $(stat -Lc '%U:%G:%a' -- "$directory") == "root:$CLAMAV_GROUP:750" ]] ||
		error "Could not secure the ClamAV scan log directory"
	[[ ! -L $directory/daemon ]] || error "Refusing a linked clamd log directory"
	install -d -m 0750 -o "$CLAMAV_USER" -g "$CLAMAV_GROUP" "$directory/daemon"
}

fix_permissions() {
	log "Fixing filesystem permissions"

	# Group-writable state and socket directories let the clamd service
	# account and helper processes share them. The quarantine is root-only so
	# detected files cannot be tampered with by the scanner account.
	install -d -m 0775 -o "$CLAMAV_USER" -g "$CLAMAV_GROUP" /var/lib/clamav
	prepare_log_directories /var/log/clamav
	install -d -m 0775 -o "$CLAMAV_USER" -g "$CLAMAV_GROUP" /run/clamd.scan
	install -d -m 0770 -o root -g root /var/spool/quarantine

	# freshclam may run as the service account or as root; group-writable
	# keeps logging possible in both cases.
	touch /var/log/freshclam.log
	chown "$CLAMAV_USER:$CLAMAV_GROUP" /var/log/freshclam.log
	chmod 0664 /var/log/freshclam.log
}

#########################
# SELINUX CONFIGURATION #
#########################

fix_selinux() {
	log "Configuring SELinux file contexts"

	# Try to add each mapping; if it already exists, fall back to modifying
	# the existing entry. restorecon then relabels the current files.
	semanage fcontext -a -t antivirus_db_t \
		"/var/lib/clamav(/.*)?" 2>/dev/null ||
		semanage fcontext -m -t antivirus_db_t \
			"/var/lib/clamav(/.*)?"

	semanage fcontext -a -t antivirus_log_t \
		"/var/log/clamav(/.*)?" 2>/dev/null ||
		semanage fcontext -m -t antivirus_log_t \
			"/var/log/clamav(/.*)?"

	semanage fcontext -a -t antivirus_log_t \
		"/var/log/freshclam.log" 2>/dev/null ||
		semanage fcontext -m -t antivirus_log_t \
			"/var/log/freshclam.log"

	semanage fcontext -a -t antivirus_var_run_t \
		"/run/clamd.scan(/.*)?" 2>/dev/null ||
		semanage fcontext -m -t antivirus_var_run_t \
			"/run/clamd.scan(/.*)?"

	restorecon -RF \
		/var/lib/clamav \
		/var/log/clamav \
		/var/log/freshclam.log \
		/run/clamd.scan
}

###########################
# FRESHCLAM CONFIGURATION #
###########################

# Disable the shipped "Example" marker and point freshclam at the managed
# database, log, and clamd notification socket. Only commented defaults are
# rewritten, so an already customized active directive is left alone.
configure_freshclam() {
	log "Configuring freshclam"

	sed -i \
		-e 's/^Example/#Example/' \
		-e 's|^#DatabaseDirectory.*|DatabaseDirectory /var/lib/clamav|' \
		-e 's|^#UpdateLogFile.*|UpdateLogFile /var/log/freshclam.log|' \
		-e 's|^#NotifyClamd.*|NotifyClamd /etc/clamd.d/scan.conf|' \
		/etc/freshclam.conf
}

run_freshclam() {
	log "Running freshclam database update"

	# freshclam uses a single lock for its log and database.
	# Stop an already running updater before doing the
	# foreground update, then restore it.
	local freshclam_service=""
	for candidate in clamav-freshclam.service freshclam.service; do
		if systemctl is-active --quiet "$candidate"; then
			freshclam_service="$candidate"
			systemctl stop "$candidate"
			break
		fi
	done

	if ! freshclam; then
		[[ -n $freshclam_service ]] && systemctl start "$freshclam_service"
		error "freshclam failed"
	fi

	[[ -n $freshclam_service ]] && systemctl start "$freshclam_service"
}

#######################
# CLAMD CONFIGURATION #
#######################

# Set a single-valued directive, replacing any previous (commented
# or active) occurrences. This keeps repeated runs idempotent and
# collapses the duplicates that earlier versions left behind when
# the shipped configuration contained several commented copies of
# the same option.
set_config_directive() {
	local file="$1" directive="$2" value="$3"

	sed -i -e "/^#\\?${directive}[[:space:]]/d" "$file"
	printf '%s %s\n' "$directive" "$value" >>"$file"
}

# Remove a directive and any commented copies. Used for options that newer
# ClamAV releases no longer accept, so reruns clean up older configurations.
remove_config_directive() {
	local file="$1" directive="$2"

	sed -i -e "/^#\\?${directive}[[:space:]]/d" "$file"
}

# Configure the scan instance to use a UNIX socket, on-access monitoring of
# /var/home, and bounded log growth, then enable it at boot.
configure_clamd() {
	log "Configuring clamd (scan instance)"

	sed -i -e 's/^Example/#Example/' /etc/clamd.d/scan.conf

	set_config_directive /etc/clamd.d/scan.conf \
		LocalSocket /run/clamd.scan/clamd.sock
	set_config_directive /etc/clamd.d/scan.conf \
		LocalSocketMode 0660
	set_config_directive /etc/clamd.d/scan.conf \
		User "$CLAMAV_USER"
	set_config_directive /etc/clamd.d/scan.conf \
		LogFile /var/log/clamav/daemon/clamd.log
	# ScanOnAccess only exists in ClamAV <= 0.101. On-access scanning is
	# now enabled by OnAccessIncludePath and performed by clamonacc, so
	# drop the obsolete directive that older runs may have written.
	remove_config_directive /etc/clamd.d/scan.conf ScanOnAccess
	set_config_directive /etc/clamd.d/scan.conf \
		OnAccessIncludePath /var/home
	set_config_directive /etc/clamd.d/scan.conf \
		OnAccessExcludeRootUID yes
	# clamd otherwise rotates only when explicitly configured.
	set_config_directive /etc/clamd.d/scan.conf \
		LogFileMaxSize 50M
	set_config_directive /etc/clamd.d/scan.conf \
		LogRotate yes

	systemctl enable clamd@scan.service
	systemctl restart clamd@scan.service
}

####################
# LOG ROTATION     #
####################

# Rotate clamd files under the account that controls their directory.
# The scan jobs, earlier clamd logs and freshclam use root-managed parents.
render_log_rotation() {
	local scope
	for scope in daemon system; do
		if [[ $scope == daemon ]]; then
			printf '%s\n' '/var/log/clamav/daemon/clamd*.log {'
			printf '    su %s %s\n' "$CLAMAV_USER" "$CLAMAV_GROUP"
		else
			printf '%s\n' '/var/log/clamav/clamd*.log /var/log/clamav/clamonacc.log /var/log/clamav/periodic.log /var/log/freshclam.log {'
		fi
		# copytruncate keeps the existing file and open descriptors.
		printf '%s\n' '    daily' '    maxsize 50M' '    rotate 7' \
			'    missingok' '    notifempty' '    compress' \
			'    delaycompress' '    copytruncate' '}'
	done
}

configure_log_rotation() {
	log "Configuring ClamAV log rotation"
	render_log_rotation >/etc/logrotate.d/clamav
}

######################
# ON-ACCESS SCANNING #
######################

configure_clamonacc() {
	log "Configuring clamonacc (on-access scanning)"

	# Prefer Fedora's packaged unit when available.
	# Creating a second unit named clamonacc.service can
	# otherwise run two on-access scanners.
	if systemctl cat clamav-clamonacc.service >/dev/null 2>&1; then
		# Remove the custom unit from older versions of this
		# script so it cannot remain enabled alongside
		# Fedora's packaged unit.
		systemctl disable --now clamonacc.service >/dev/null 2>&1 || true
		rm -f /etc/systemd/system/clamonacc.service
		install -d -m 0755 \
			/etc/systemd/system/clamav-clamonacc.service.d
		cat \
			>/etc/systemd/system/clamav-clamonacc.service.d/10-secureblue.conf \
			<<'EOF'
[Unit]
After=clamd@scan.service
Requires=clamd@scan.service
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Restart=on-failure
RestartSec=5
EOF
		CLAMONACC_SERVICE=clamav-clamonacc.service
	else
		cat >/etc/systemd/system/clamonacc.service <<'EOF'
[Unit]
Description=ClamAV On-Access Scanner
After=clamd@scan.service
Requires=clamd@scan.service
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
ExecStart=/usr/sbin/clamonacc \
  --fdpass \
  --config-file=/etc/clamd.d/scan.conf \
  --log=/var/log/clamav/clamonacc.log \
  --exclude-dir=/proc \
  --exclude-dir=/sys \
  --exclude-dir=/run \
  --exclude-dir=/tmp \
  --exclude-dir=/var/lib/containers
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=read-only
PrivateTmp=true
RestrictAddressFamilies=AF_UNIX
LockPersonality=true
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
EOF
		CLAMONACC_SERVICE=clamonacc.service
	fi

	systemctl daemon-reload
	systemctl enable "$CLAMONACC_SERVICE"
	systemctl restart "$CLAMONACC_SERVICE"
}

#####################
# PERIODIC SCANNING #
#####################

# Install a small wrapper plus oneshot service/timer. The wrapper runs as root
# and streams file contents to clamd, which avoids SELinux descriptor-passing
# failures while still reading files the clamd account cannot access directly.
configure_periodic_scan() {
	log "Configuring periodic ClamAV scan"

	cat >/usr/local/sbin/clamav-target-scan.bash <<'EOF'
#!/bin/bash
set -euo pipefail

# clamdscan does not support --exclude-dir, and --fdpass fails under
# SELinux ("no reply from clamd"). Streaming the file contents lets the
# root-run scan read files the clamd service account cannot, without
# passing file descriptors.
exec /usr/bin/clamdscan \
  --multiscan \
  --stream \
  --infected \
  --log=/var/log/clamav/periodic.log \
  --move=/var/spool/quarantine \
  /var/home
EOF

	chmod 0755 /usr/local/sbin/clamav-target-scan.bash

	# clamdscan exits 1 when it finds infected files. Exit 2 is an error
	# (connection/scan failure), not a detection, so it must fail the unit.
	cat >/etc/systemd/system/clamav-target-scan.service <<'EOF'
[Unit]
Description=ClamAV periodic scan

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/clamav-target-scan.bash
SuccessExitStatus=0 1
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=read-only
PrivateTmp=true
RestrictAddressFamilies=AF_UNIX
LockPersonality=true
RestrictSUIDSGID=true
EOF

	# Persistent=true runs a missed scan after the machine was off at the
	# scheduled time.
	cat >/etc/systemd/system/clamav-target-scan.timer <<'EOF'
[Unit]
Description=Daily ClamAV scan

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF

	systemctl daemon-reload
	systemctl enable --now clamav-target-scan.timer
}

check_prereqs() {
	require_cmd install
	require_cmd stat
	require_cmd sed
	require_cmd systemctl
	require_cmd rpm-ostree
	require_cmd rpm
	require_cmd restorecon
}

# Order matters: package layering creates the service account, and account
# resolution must precede any chown/chmod and clamd configuration.
run_setup() {
	install_packages
	resolve_clamav_account
	# policycoreutils-python-utils (install_packages) provides semanage.
	require_cmd semanage
	fix_permissions
	fix_selinux
	configure_freshclam
	run_freshclam
	configure_clamd
	configure_log_rotation
	configure_clamonacc
	configure_periodic_scan
	log "ClamAV installation and configuration completed successfully"
}

########
# MAIN #
########

main() {
	require_root
	check_prereqs
	run_setup
}

main "$@"
