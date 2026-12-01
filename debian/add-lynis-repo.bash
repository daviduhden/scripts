#!/bin/bash

set -euo pipefail

# Debian add Lynis APT repository script
# Add the official Lynis (CISOfy) APT repository
# and install lynis using a deb822 source with the key in
# /etc/apt/keyrings. Supports Debian/Devuan (bookworm or newer),
# Ubuntu (jammy or newer) and other Debian/Ubuntu-based systems
# with apt.
#
# Requirements: root privileges, network access, and base distribution tools.
# APT supplies missing download and key verification tools before repository setup.
#
# Side effects:
#  - Writes /etc/apt/keyrings/cisofy-lynis-archive-keyring.gpg
#  - Writes /etc/apt/sources.list.d/cisofy-lynis.sources
#  - Removes the legacy /etc/apt/sources.list.d/cisofy-lynis.list
#  - Runs apt update and installs lynis
#
# An existing keyring or source file is overwritten without a backup.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# Basic PATH
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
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

log() { printf '%s [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
error() {
	printf '%s [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
	exit 1
}

# Download the CISOfy public key into $TMPKEY, preferring curl and
# falling back to wget. Returns non-zero if no download tool works;
# the caller owns the temporary file.
fetch_key() {
	if command -v curl >/dev/null 2>&1; then
		curl -fLsS --retry 5 \
			"https://packages.cisofy.com/keys/cisofy-software-public.key" \
			-o "$TMPKEY" && return 0
	fi
	if command -v wget >/dev/null 2>&1; then
		wget -nv -O "$TMPKEY" \
			"https://packages.cisofy.com/keys/cisofy-software-public.key" &&
			return 0
	fi
	return 1
}

require_cmd() {
	if ! command -v "$1" >/dev/null 2>&1; then
		error "required command '$1' is not" \
			"installed or not in PATH."
	fi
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

load_os_release() {
	if [[ -r /etc/os-release ]]; then
		# shellcheck source=/dev/null
		. /etc/os-release
	else
		error "/etc/os-release not found." \
			"Cannot detect distribution."
	fi
}

# Normalize derivatives that advertise Ubuntu in ID_LIKE to "ubuntu".
# Debian, Devuan, Raspbian, and Ubuntu IDs are kept as-is; anything
# that is not Debian/Ubuntu-like is rejected.
normalize_os_id() {
	OS_ID="${ID:-}"
	OS_LIKE="${ID_LIKE:-}"

	if [[ $OS_ID != "debian" &&
		$OS_ID != "devuan" &&
		$OS_ID != "raspbian" &&
		$OS_ID != "ubuntu" &&
		$OS_LIKE == *"ubuntu"* ]]; then
		OS_ID="ubuntu"
	fi

	if [[ $OS_ID != "debian" &&
		$OS_ID != "devuan" &&
		$OS_ID != "raspbian" &&
		$OS_ID != "ubuntu" &&
		$OS_LIKE != *"debian"* &&
		$OS_LIKE != *"ubuntu"* ]]; then
		error "This installer supports Debian/Devuan/Ubuntu" \
			"derivatives (bookworm or newer)."
	fi
}

# Prefer the Debian codename, then the Ubuntu codename, then the
# generic VERSION_CODENAME from /etc/os-release.
detect_release_codename() {
	if [[ -n ${DEBIAN_CODENAME:-} ]]; then
		RELEASE="$DEBIAN_CODENAME"
	elif [[ -n ${UBUNTU_CODENAME:-} ]]; then
		RELEASE="$UBUNTU_CODENAME"
	elif [[ -n ${VERSION_CODENAME:-} ]]; then
		RELEASE="$VERSION_CODENAME"
	else
		error "could not detect distribution codename" \
			"(DEBIAN_CODENAME/UBUNTU_CODENAME/VERSION_CODENAME)."
	fi
}

# Translate Devuan codenames to the Debian suite the CISOfy
# repository expects (daedalus -> bookworm, excalibur -> trixie).
map_devuan_release() {
	if [[ $OS_ID == "devuan" ]]; then
		case "$RELEASE" in
		daedalus) RELEASE="bookworm" ;;
		excalibur) RELEASE="trixie" ;;
		*) error "unsupported Devuan codename" \
			"'$RELEASE'. Supported: daedalus" \
			"(bookworm) or excalibur (trixie)." ;;
		esac
	fi
}

# Restrict installation to releases the upstream repository serves.
validate_release() {
	case "$OS_ID" in
	ubuntu)
		case "$RELEASE" in
		jammy | noble) ;;
		*) error "unsupported Ubuntu release" \
			"'$RELEASE'. Supported: jammy, noble." ;;
		esac
		;;
	*)
		case "$RELEASE" in
		bookworm | trixie | sid) ;;
		*) error "unsupported release" \
			"'$RELEASE'. Supported: bookworm," \
			"trixie, sid (or Devuan daedalus/excalibur)." ;;
		esac
		;;
	esac
}

detect_apt_cmd() {
	if command -v apt-get >/dev/null 2>&1; then
		APT_CMD="apt-get"
	elif command -v apt >/dev/null 2>&1; then
		APT_CMD="apt"
	else
		error "neither 'apt-get' nor 'apt' is available."
	fi
}

# Read the native dpkg architecture for the source's Architectures
# field. Unlike the other repository scripts, no whitelist is applied.
detect_arch() {
	ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
	if [[ -z $ARCH ]]; then
		error "could not determine dpkg architecture."
	fi
}

# Refresh the base index first so apt-transport-https can be resolved
# from the distribution's own repositories if it is not installed.
ensure_base_dependencies() {
	log "Updating APT index for base repositories..."
	"$APT_CMD" update

	if ! command -v gpg >/dev/null 2>&1; then
		"$APT_CMD" install -y gnupg
	fi

	if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
		"$APT_CMD" install -y curl
	fi

	if ! dpkg -s apt-transport-https >/dev/null 2>&1; then
		log "Installing apt-transport-https..."
		"$APT_CMD" install -y apt-transport-https
	fi
}

# Fetch the key, dearmor it into a second temporary file, and install
# the binary keyring. Both temporary files are removed on success and
# on the handled download and dearmor failure paths.
install_keyring() {
	local fpr
	mkdir -p /etc/apt/keyrings &&
		chmod 0755 /etc/apt/keyrings
	KEYRING="/etc/apt/keyrings/cisofy-lynis-archive-keyring.gpg"
	TMPKEY="$(mktemp)"
	TMPDEARMOR="$(mktemp)"

	log "Fetching Lynis archive key..."
	if ! fetch_key; then
		rm -f "$TMPKEY" "$TMPDEARMOR"
		error "failed to download Lynis archive key" \
			"(curl/wget)."
	fi
	fpr=$(gpg --show-keys --with-colons "$TMPKEY" 2>/dev/null |
		awk -F: '
			$1 == "pub" { primary++; pending = 1 }
			$1 == "sub" { pending = 0 }
			$1 == "fpr" && pending { fingerprint = $10; pending = 0 }
			END { if (primary == 1) print fingerprint }')
	if [ "$fpr" != "84FAA9983B24AEF24D6C87F1FEBB7D1812576482" ]; then
		rm -f "$TMPKEY" "$TMPDEARMOR"
		error "Lynis signing key fingerprint mismatch: ${fpr:-missing}."
	fi

	log "Installing key to ${KEYRING} via gpg --dearmor..."
	if ! gpg --dearmor "$TMPKEY" >"$TMPDEARMOR"; then
		rm -f "$TMPKEY" "$TMPDEARMOR"
		error "gpg --dearmor failed for" \
			"downloaded key."
	fi
	install -m 0644 "$TMPDEARMOR" "${KEYRING}.new" ||
		error "Cannot stage $KEYRING."
	mv -f "${KEYRING}.new" "$KEYRING" ||
		error "Cannot publish $KEYRING."
	rm -f "$TMPKEY" "$TMPDEARMOR"
	chmod go+r "$KEYRING"
}

# Write a deb822 source scoped to the native architecture and remove
# the legacy one-line .list file so APT does not read both formats.
# The suite is the fixed name "stable", not the host codename.
write_repo_source() {
	log "Writing APT deb822 source for Lynis..."
	rm -f /etc/apt/sources.list.d/cisofy-lynis.list
	cat >/etc/apt/sources.list.d/cisofy-lynis.sources <<EOF
Types: deb
URIs: https://packages.cisofy.com/community/lynis/deb/
Suites: stable
Components: main
Architectures: ${ARCH}
Signed-By: ${KEYRING} 84FAA9983B24AEF24D6C87F1FEBB7D1812576482
EOF
}

install_lynis() {
	log "Updating APT index (including Lynis repo)..."
	"$APT_CMD" update

	log "Installing lynis..."
	"$APT_CMD" install -y lynis
	log "Done. Lynis repository configured and lynis installed."
}

check_prereqs() {
	require_root
	require_cmd dpkg
}

prepare_platform() {
	load_os_release
	normalize_os_id
	detect_release_codename
	map_devuan_release
	validate_release
	detect_apt_cmd
	detect_arch
}

run_setup() {
	ensure_base_dependencies
	install_keyring
	write_repo_source
	install_lynis
}

main() {
	local OS_ID OS_LIKE RELEASE APT_CMD ARCH KEYRING TMPKEY TMPDEARMOR
	check_prereqs
	prepare_platform
	run_setup
}

main "$@"
