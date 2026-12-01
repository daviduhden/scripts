#!/bin/bash

set -euo pipefail

# XD Go build/install script
# Builds and installs the latest XD from source on Debian-based systems.
# - Requires Go to be installed
# - Clones or updates the XD GitHub repository
# - Builds the project using make
# - Installs the resulting binary into /usr/bin
# - Ensures "xd" system user/group and working directory exist
# - Installs/upgrades official xd.service systemd unit
#
# Requirements: root privileges, network access, git, curl, install,
# getent, make, and Go. useradd, groupadd, and systemctl are required
# unless --skip-service-and-user-setup is used. Go is not installed by
# this script.
#
# Side effects:
#  - Clones or updates the source under $HOME/.local/src/XD and checks
#    out the latest tag
#  - Builds as the invoking non-root user, or an isolated unprivileged
#    account for direct root runs. Installs the result into /usr/bin.
#  - Creates the xd system user/group and /var/lib/XD
#  - Prepares XD before stopping a running service and attempts to restore
#    a previously active service on exit
#  - Replaces /etc/systemd/system/xd.service, reloads systemd, enables
#    xd, and restarts it when it was active before
#
# The unit file comes from the same Git checkout as the build.
# With --skip-service-and-user-setup the build and
# install still run, but user, unit, and systemd steps are omitted.
# When the checkout is already at the latest tag, the build is skipped
# and service setup still runs.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# Basic PATH
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
PATH="${PATH}:/usr/local/go/bin"
export PATH

# Preserve the original path and arguments so require_root can re-exec the
# script through sudo without losing user-supplied options.
if [[ -n ${BASH_SOURCE[0]:-} ]]; then
	SCRIPT_PATH="${BASH_SOURCE[0]}"
else
	SCRIPT_PATH="$0"
fi
if command -v readlink >/dev/null 2>&1; then
	SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH")"
fi
SCRIPT_ARGS=("$@")

REPO="majestrate/XD"
REPO_URL="https://github.com/${REPO}.git"
BUILD_DIR=
BUILD_HOME=
BUILD_USER=
BUILD_TMP=
BIN_NAME="XD"
SYSTEMD_UNIT_FILE="/etc/systemd/system/xd.service"
XD_USER="xd"
XD_GROUP="xd"
XD_HOME_DIR="/var/lib/XD"

# Control: set when the local copy is already on the latest tag
SKIP_BUILD=0
WAS_ACTIVE=0
SKIP_SERVICE_AND_USER_SETUP=0

usage() {
	cat <<'EOF'
Usage: update-xd-torrent.bash [--skip-service-and-user-setup]

Options:
  --skip-service-and-user-setup  Skip xd user/group
                                creation and systemd
                                install/enable steps.
  -h, --help                     Show this help message and exit.
EOF
}

parse_args() {
	local flag_used=0
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--skip-service-and-user-setup)
			flag_used=1
			SKIP_SERVICE_AND_USER_SETUP=1
			;;
		-h | --help)
			flag_used=1
			warn "CLI flag detected;" \
				"using non-default options" \
				"instead of standard behavior."
			usage
			exit 0
			;;
		*)
			error "Unknown option: $1"
			;;
		esac
		shift
	done
	if [ "$flag_used" -eq 1 ]; then
		warn "CLI flag detected;" \
			"using non-default options" \
			"instead of standard behavior."
	fi
}

log() { printf '%s [INFO] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%F %T')" "$*"; }
error() {
	printf '%s [ERROR] %s\n' "$(date '+%F %T')" "$*" >&2
	exit 1
}

# Re-exec through sudo when the script was not started as root. SCRIPT_ARGS
# keeps the original command line across the privilege boundary.
ROOT_ENV_VARS=()

require_root() {
	if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
		return 0
	fi
	if ! command -v sudo >/dev/null 2>&1; then
		error "Root privileges are required and sudo was not found."
	fi
	local -a env_args=()
	local name
	for name in "${ROOT_ENV_VARS[@]}"; do
		if [[ -v $name ]]; then
			env_args+=("$name=${!name}")
		fi
	done
	log "Re-executing this script via sudo to gain root privileges..."
	if ((${#env_args[@]} > 0)); then
		exec sudo -- env "${env_args[@]}" "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
	fi
	exec sudo -- "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
}

runtime_script=$(readlink -f -- "${BASH_SOURCE[0]:-$0}")
require_cmd() {
	command -v "$1" >/dev/null 2>&1 && return 0
	local helper="${runtime_script%/*}/ensure-runtime-command" dir
	if [[ ! -f $helper ]]; then helper="${runtime_script%/*}/../scripts/ensure-runtime-command.bash"; fi
	dir=$(/bin/bash "$helper" debian "$1") || return 1
	if ! command -v "$1" >/dev/null 2>&1; then export PATH="$dir:$PATH"; fi
	command -v "$1" >/dev/null
}

prepare_build_user() {
	local account uid
	BUILD_USER=${SUDO_USER:-nobody}
	[[ $BUILD_USER != root ]] || BUILD_USER=nobody
	account=$(getent passwd "$BUILD_USER") || error "Cannot resolve build account."
	IFS=: read -r _ _ uid _ _ BUILD_HOME _ <<<"$account"
	[[ $uid =~ ^[0-9]+$ && $uid -ne 0 ]] ||
		error "XD requires an unprivileged build account."
	if [[ $BUILD_USER == nobody ]]; then
		BUILD_TMP=$(mktemp -d /tmp/xd-build.XXXXXX)
		chown "$BUILD_USER" "$BUILD_TMP"
		BUILD_HOME=$BUILD_TMP
	fi
	BUILD_DIR="$BUILD_HOME/.local/src"
}

run_build() {
	runuser -u "$BUILD_USER" -- env -u LD_PRELOAD HOME="$BUILD_HOME" PATH="$PATH" "$@"
}

ensure_go() {
	require_cmd go
	log "Go version: $(go version)"
}

# Clone on first use, fetch tags, and compare HEAD with the newest tag.
# The newest tag is the one attached to the most recent tagged commit.
# Sets SKIP_BUILD when HEAD is exactly that tag.
clone_or_update_repo() {
	run_build mkdir -p "$BUILD_DIR"
	cd "$BUILD_DIR"
	if [ ! -d "$BIN_NAME" ]; then
		log "Cloning $BIN_NAME repository..."
		run_build git clone "$REPO_URL" "$BIN_NAME"
	fi

	cd "$BUILD_DIR/$BIN_NAME"

	# Fetch tags and remote refs
	run_build git fetch --tags --prune origin || run_build git fetch --tags --prune

	# Determine latest tag (by tag creation date)
	latest_tag=$(run_build git describe --tags \
		"$(run_build git rev-list --tags --max-count=1)" \
		2>/dev/null || true)

	if [ -n "$latest_tag" ]; then
		local_tag=$(run_build git describe --tags \
			--exact-match HEAD 2>/dev/null || true)
		if [ "$local_tag" = "$latest_tag" ] && [ -x /usr/bin/XD ]; then
			log "Local repository is already at" \
				"latest tag '$latest_tag'." \
				"Skipping build."
			SKIP_BUILD=1
			return
		fi
		log "Checking out latest tag $latest_tag..."
		run_build git checkout "tags/$latest_tag" -q
	else
		log "No tags found; updating to latest commit on default branch..."
		run_build git pull --ff-only
	fi
}

# Build with LD_PRELOAD unset, then install under /usr. PREFIX=/usr is
# deliberate: the upstream unit expects /usr/bin/XD.
build_XD() {
	log "Building XD..."
	run_build make
	if [ ! -f XD ] || [ ! -x XD ]; then
		error "XD build did not produce an executable."
	fi
}

install_XD() {
	local staged
	log "Installing XD..."
	staged=$(mktemp /usr/bin/.XD.XXXXXX) || error "Cannot stage XD."
	if ! run_build cat -- XD >"$staged" ||
		! chmod 0755 "$staged" || ! mv -fT -- "$staged" /usr/bin/XD; then
		rm -f -- "$staged"
		error "Cannot publish XD."
	fi
	ln -sfn XD /usr/bin/XD-CLI
	log "XD installed successfully."
}

# Create the group and user only when missing, using system accounts.
# The user has no login shell. The home directory is created if needed
# and its ownership is normalized on every run.
ensure_xd_user_group_and_home() {
	log "Ensuring xd system group/user and working directory exist..."

	if ! getent group "$XD_GROUP" >/dev/null 2>&1; then
		log "Creating system group '$XD_GROUP'..."
		groupadd --system "$XD_GROUP"
	fi

	if ! id -u "$XD_USER" >/dev/null 2>&1; then
		log "Creating system user '$XD_USER'..."
		useradd --system \
			--gid "$XD_GROUP" \
			--home-dir "$XD_HOME_DIR" \
			--shell /usr/sbin/nologin "$XD_USER"
	fi

	mkdir -p "$XD_HOME_DIR"
	chown -R "$XD_USER:$XD_GROUP" "$XD_HOME_DIR"
}

stop_xd_if_running() {
	log "Stopping xd service if it is running..."
	if systemctl is-active --quiet xd; then
		WAS_ACTIVE=1
		systemctl stop xd
	fi
}

# If this run stopped a running xd and a later step failed
# before the restart, bring the service back up instead of
# leaving it down.
restore_xd_if_needed() {
	if [[ -n $BUILD_TMP ]]; then
		rm -rf -- "$BUILD_TMP"
	fi
	if [ "$WAS_ACTIVE" -eq 1 ] &&
		! systemctl is-active --quiet xd; then
		systemctl start xd >/dev/null 2>&1 || true
	fi
}
trap restore_xd_if_needed EXIT

# The system service runs as the dedicated XD account. Keep the unit
# independent of the unprivileged source checkout.
install_systemd_service() {
	log "Updating systemd unit: $SYSTEMD_UNIT_FILE..."
	install -d /etc/systemd/system

	local unit_tmp
	unit_tmp=$(mktemp /etc/systemd/system/.xd.service.XXXXXX)
	cat >"$unit_tmp" <<'UNIT' || {
[Unit]
Description=Standalone I2P BitTorrent Client

[Service]
User=xd
Group=xd
WorkingDirectory=/var/lib/XD
ExecStart=/usr/bin/XD /var/lib/XD/xd.ini
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
CapabilityBoundingSet=
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
UNIT
		rm -f -- "$unit_tmp"
		error 'Cannot stage xd.service'
	}
	if ! chmod 0644 "$unit_tmp" || ! mv -fT -- "$unit_tmp" "$SYSTEMD_UNIT_FILE"; then
		rm -f -- "$unit_tmp"
		error 'Cannot publish xd.service'
	fi

	log "Reloading systemd daemon..."
	systemctl daemon-reload

	log "Enabling xd service at boot..."
	systemctl enable xd >/dev/null

	if [ "$WAS_ACTIVE" -eq 1 ]; then
		log "Restarting xd..."
		systemctl restart xd
	else
		log "xd was not running before."
		log "You can start it now with: systemctl start xd"
	fi
}

check_prereqs() {
	require_root
	require_cmd git
	require_cmd install
	require_cmd getent
	require_cmd make
	require_cmd runuser
	if [ "$SKIP_SERVICE_AND_USER_SETUP" -eq 0 ]; then
		require_cmd systemctl
		require_cmd useradd
		require_cmd groupadd
	fi
}

prepare_service_state() {
	if [ "$SKIP_SERVICE_AND_USER_SETUP" -eq 0 ]; then
		ensure_xd_user_group_and_home
		stop_xd_if_running
	else
		log "Skipping xd user/group creation and systemd setup as requested."
	fi
}

finalize_service_setup() {
	if [ "$SKIP_SERVICE_AND_USER_SETUP" -eq 0 ]; then
		install_systemd_service
	fi
}

run_update() {
	ensure_go
	prepare_build_user
	clone_or_update_repo
	if [ "$SKIP_BUILD" -eq 0 ]; then
		build_XD
		install_XD
	fi
	prepare_service_state
	finalize_service_setup
}

main() {
	parse_args "$@"
	check_prereqs
	run_update
}

main "$@"
