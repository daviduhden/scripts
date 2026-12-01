#!/bin/bash
set -euo pipefail

# SecureBlue XD install/update helper.
#
# Builds the Go-based XD project from GitHub and installs it under
# /usr/local/bin, then installs and enables the bundled xd.service as a
# systemd *user* unit for the account running the script. Run as the normal
# desktop user: Go is installed through Homebrew when missing, the build runs
# in ~/.local/src, and run0 is used only for `make install`.
#
# The persistent checkout is fetched and checked out at the newest tag
# (by tagged commit date), or fast-forwarded on the default branch when no
# tags exist. The build is skipped only when that checkout is current and
# /usr/local/bin/XD exists. Source trust is Git-over-HTTPS only; no checksum or
# signature is verified.
#
# Service setup creates the XDG data directory, copies systemd/xd.service,
# substitutes the resolved data path, and enables the unit at login. After the
# binary is installed, an already running service is stopped and restarted so
# the new executable is used; an EXIT trap restarts it if a later step fails.
# The script does not create xd.ini and warns when it is missing. Use
# --skip-service-and-user-setup to install the binary without touching the
# user service.
#
# Build commands use the standard allocator to avoid hardened_malloc issues.

REPO_URL="https://github.com/majestrate/XD.git"
BUILD_DIR="${HOME}/.local/src"
BIN_NAME="XD"
# ROOT_CMD is empty when already root. SKIP_BUILD is set when the checkout is
# already at the newest tag, and WAS_ACTIVE records whether xd.service was
# running before service setup.
ROOT_CMD=""
SKIP_BUILD=0
WAS_ACTIVE=0
SKIP_SERVICE_AND_USER_SETUP=0
# The unit template is installed next to the scripts as systemd/xd.service.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_SRC="${SCRIPT_DIR}/systemd/xd.service"
if [ ! -f "$SERVICE_SRC" ]; then
	SERVICE_SRC="${SCRIPT_DIR}/../lib/systemd/user/xd.service"
fi

usage() {
	cat <<'EOF'
Usage: update-xd-torrent.bash [--skip-service-and-user-setup]

Options:
  --skip-service-and-user-setup
                         Skip installing and enabling
                         xd.service.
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
			warn "CLI flag detected; using non-default" \
				"options instead of standard behavior."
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
		warn "CLI flag detected; using non-default" \
			"options instead of standard behavior."
	fi
}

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

# Use the standard allocator for the build command and its children.
# LD_PRELOAD alone cannot override /etc/ld.so.preload.
run_build() {
	if command -v with-standard-malloc >/dev/null 2>&1; then
		with-standard-malloc "$@"
	else
		env -u LD_PRELOAD "$@"
	fi
}

runtime_script=$(readlink -f -- "${BASH_SOURCE[0]:-$0}")
require_cmd() {
	command -v "$1" >/dev/null 2>&1 && return 0
	local helper="${runtime_script%/*}/ensure-runtime-command" dir
	if [[ ! -f $helper ]]; then helper="${runtime_script%/*}/../scripts/ensure-runtime-command.bash"; fi
	dir=$(/bin/bash "$helper" secureblue "$1") || return 1
	if ! command -v "$1" >/dev/null 2>&1; then export PATH="$dir:$PATH"; fi
	command -v "$1" >/dev/null
}

# If this run stopped a running xd.service and a later step
# failed before the restart, bring it back up instead of
# leaving it down.
restore_xd_if_needed() {
	if [ "$WAS_ACTIVE" -eq 1 ] &&
		! systemctl --user is-active --quiet xd.service; then
		systemctl --user start xd.service \
			>/dev/null 2>&1 || true
	fi
}
trap restore_xd_if_needed EXIT

detect_root_cmd() {
	if [ "${EUID:-$(id -u)}" -eq 0 ]; then
		ROOT_CMD=""
		log "Running as root; no run0 needed."
	elif command -v run0 >/dev/null 2>&1; then
		ROOT_CMD="run0"
		log "Using run0 for privileged operations."
	else
		error "run0 not found. Run this script as root or install run0."
	fi
}

run_root() {
	if [ -n "$ROOT_CMD" ]; then
		"$ROOT_CMD" "$@"
	else
		"$@"
	fi
}

ensure_git() {
	require_cmd git
}

ensure_brew_access() {
	if command -v go >/dev/null 2>&1; then
		return 0
	fi

	local brew_prefix=""
	for prefix in \
		/var/home/linuxbrew/.linuxbrew \
		/home/linuxbrew/.linuxbrew \
		"$HOME/.linuxbrew"; do
		if [ -x "$prefix/bin/brew" ]; then
			export PATH="$prefix/bin:$prefix/sbin:$PATH"
			brew_prefix="$prefix"
			break
		fi
	done

	if [[ -n $brew_prefix && -d $brew_prefix/Cellar ]]; then
		local restricted
		restricted="$(find "$brew_prefix/Cellar" \
			-maxdepth 3 -type d ! -perm -o+rx \
			2>/dev/null | sed -n '1p' || true)"
		if [[ -n $restricted ]]; then
			warn "Some Homebrew cellar" \
				"directories have restricted" \
				"permissions."
			warn "Run this to fix: run0 find" \
				"$brew_prefix/Cellar -maxdepth 4" \
				"-type d ! -perm -o+rx" \
				'-exec chmod o+rx {} \;'
		fi
	fi
}

ensure_go() {
	if command -v go >/dev/null 2>&1; then
		log "Go already installed: $(go version)"
		return
	fi

	if command -v brew >/dev/null 2>&1; then
		log "Homebrew detected, installing Go..."
		if brew list go >/dev/null 2>&1; then
			log "Go already installed via Homebrew, attempting upgrade..."
			brew upgrade go || log "brew upgrade go not needed or failed."
		else
			brew install go
		fi
	else
		error "Go is not installed and Homebrew" \
			"is not available. Please install Go" \
			"manually."
	fi

	command -v go >/dev/null 2>&1 || error "Go installation failed."
	log "Using Go at: $(command -v go)"
}

clone_or_update_repo() {
	mkdir -p "$BUILD_DIR"
	cd "$BUILD_DIR"
	if [ ! -d "$BIN_NAME" ]; then
		log "Cloning $BIN_NAME repository..."
		git clone "$REPO_URL" "$BIN_NAME"
	fi

	cd "$BUILD_DIR/$BIN_NAME"

	# Fetch tags and remote refs
	git fetch --tags --prune origin || git fetch --tags --prune

	# Determine the latest tag by the date of its tagged commit. This is not
	# semantic-version ordering, but it matches the upstream release flow.
	latest_tag=$(git describe --tags \
		"$(git rev-list --tags --max-count=1)" \
		2>/dev/null || true)

	if [ -n "$latest_tag" ]; then
		local_tag=$(git describe --tags --exact-match \
			HEAD 2>/dev/null || true)
		if [ "$local_tag" = "$latest_tag" ]; then
			log "Local repository is already at" \
				"latest tag '$latest_tag'." \
				"Skipping build."
			SKIP_BUILD=1
			return
		fi
		log "Checking out latest tag $latest_tag..."
		git checkout "tags/$latest_tag" -q
	else
		log "No tags found; updating to latest commit on default branch..."
		git pull --ff-only
	fi
}

build_and_install_XD() {
	log "Building XD..."
	run_build make
	log "Installing XD into /usr/local/bin..."
	if [ ! -f XD ] || [ ! -x XD ]; then
		error "XD build did not produce an executable."
	fi
	run_root install -d /usr/local/bin
	run_root install -m 0755 XD /usr/local/bin/XD
	run_root ln -sfn XD /usr/local/bin/XD-CLI
	log "XD installed successfully."
}

install_user_service() {
	local systemd_user_dir data_dir config_file unit_dst
	systemd_user_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
	data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/XD"
	config_file="${data_dir}/xd.ini"
	unit_dst="${systemd_user_dir}/xd.service"

	log "Creating XD data directory: $data_dir"
	install -d -m 0750 "$data_dir"

	log "Creating systemd user directory: $systemd_user_dir"
	install -d -m 0750 "$systemd_user_dir"

	log "Installing xd.service to user unit directory..."
	install -m 0640 "$SERVICE_SRC" "$unit_dst"
	# Match the data directory resolved above (honors XDG_DATA_HOME).
	sed -i \
		-e "s#%h/.local/share/XD#${data_dir}#g" \
		"$unit_dst"

	# Record whether the unit was running so the EXIT trap and the restart
	# below only act when the user had it running before this run.
	log "Stopping xd.service if it is running..."
	if systemctl --user is-active --quiet xd.service; then
		WAS_ACTIVE=1
		systemctl --user stop xd.service
	fi

	log "Reloading systemd --user units..."
	if ! systemctl --user daemon-reload; then
		error "systemctl --user daemon-reload failed" \
			"(ensure a user systemd session is running)"
	fi

	log "Enabling xd.service at login..."
	if ! systemctl --user enable xd.service >/dev/null 2>&1; then
		error "failed to enable xd.service" \
			"(ensure user systemd is active)"
	fi

	if [ "$WAS_ACTIVE" -eq 1 ]; then
		log "Restarting xd.service..."
		if ! systemctl --user restart xd.service; then
			error "failed to restart xd.service"
		fi
	else
		log "xd.service was not running before."
		log "You can start it now with: systemctl --user start xd.service"
	fi

	if [ ! -f "$config_file" ]; then
		warn "XD config not found at $config_file" \
			"(create it before starting" \
			"xd.service)."
	fi
}

check_prereqs() {
	detect_root_cmd
	ensure_brew_access
	ensure_git
	ensure_go
	require_cmd install

	# systemctl and the unit template are needed only when service setup is
	# enabled.
	if [ "$SKIP_SERVICE_AND_USER_SETUP" -eq 0 ]; then
		require_cmd systemctl
		if [ ! -f "$SERVICE_SRC" ]; then
			error "service file not found at $SERVICE_SRC"
		fi
	fi
}

build_if_needed() {
	if [ "$SKIP_BUILD" -eq 1 ] && [ -x /usr/local/bin/XD ]; then
		log "No build required. Continuing with user service setup."
	else
		build_and_install_XD
	fi
}

maybe_setup_service() {
	if [ "$SKIP_SERVICE_AND_USER_SETUP" -eq 0 ]; then
		install_user_service
	else
		log "Skipping xd.service install/enable as requested."
	fi
}

stop_xd_before_build() {
	# A running executable cannot be replaced reliably; stop it before the
	# build/install step and let install_user_service restart it afterwards.
	if [ "$SKIP_SERVICE_AND_USER_SETUP" -eq 0 ] &&
		systemctl --user is-active --quiet xd.service; then
		WAS_ACTIVE=1
		systemctl --user stop xd.service ||
			error "failed to stop xd.service"
	fi
}

run_update() {
	clone_or_update_repo
	stop_xd_before_build
	build_if_needed
	maybe_setup_service
	log "Done. Make sure /usr/local/bin is in your PATH."
}

main() {
	parse_args "$@"
	check_prereqs
	run_update
}

main "$@"
