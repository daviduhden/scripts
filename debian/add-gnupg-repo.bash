#!/bin/bash

set -euo pipefail

# Configure the official stable or development GnuPG APT source on Debian.
# Pin its signing key and refresh the package index for the selected channel.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
SCRIPT_PATH=$(readlink -f "${BASH_SOURCE[0]}")
SCRIPT_ARGS=("$@")
fingerprint=32097B719B3745D6E61DDA1B85C45AE3E1A2B355
keyring=/etc/apt/keyrings/gnupg-keyring.gpg
source_file=/etc/apt/sources.list.d/gnupg.sources

log() { printf '%s [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
error() {
	printf '%s [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
	exit 1
}

require_cmd() { command -v "$1" >/dev/null || error "Missing command: $1"; }

require_root() {
	if ((EUID != 0)); then
		require_cmd sudo
		exec sudo -- "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
	fi
}

main() {
	local suffix='' arch uri actual
	case "$#:${1:-}" in
	0:) ;;
	1:--devel) suffix=-devel ;;
	*) error "Usage: ${0##*/} [--devel]" ;;
	esac

	# shellcheck source=/dev/null
	source /etc/os-release
	case "${ID:-}/${VERSION_CODENAME:-}" in
	debian/bookworm | debian/trixie) ;;
	*) error "Supported releases: Debian bookworm and trixie." ;;
	esac
	require_cmd dpkg
	arch=$(dpkg --print-architecture)
	case "$arch" in
	amd64 | arm64 | i386) ;;
	*) error "Unsupported architecture: $arch" ;;
	esac
	require_root
	require_cmd apt-get
	# Bootstrap HTTPS and key inspection before publishing the new source.
	if ! command -v curl >/dev/null || ! command -v gpg >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
		apt-get --error-on=any update
		apt-get install -y --no-install-recommends ca-certificates curl gpg
	fi

	# The development channel changes the URI. Suites uses the Debian codename.
	uri="https://repos.gnupg.org/deb/gnupg/${VERSION_CODENAME}${suffix}/"
	work=$(mktemp -d)
	key_stage=
	source_stage=
	trap 'rm -rf -- "$work"; rm -f -- "${key_stage:-}" "${source_stage:-}"' EXIT
	curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
		-o "$work/key" "${uri}gnupg-signing-key.gpg"
	# Require exactly one primary key and compare its full pinned fingerprint.
	actual=$(gpg --homedir "$work" --batch --with-colons --show-keys "$work/key" |
		awk -F: '$1 == "pub" { count++; primary = 1 }
			$1 == "sub" { primary = 0 }
			$1 == "fpr" && primary { fingerprint = $10; primary = 0 }
			END { if (count == 1) print fingerprint }')
	[[ $actual == "$fingerprint" ]] || error "Unexpected GnuPG package signing key."
	gpg --homedir "$work" --batch --dearmor --output "$work/key.gpg" "$work/key"

	# Stage each file beside its destination and publish the keyring first.
	install -d -m 0755 /etc/apt/keyrings /etc/apt/sources.list.d
	key_stage=$(mktemp "${keyring}.XXXXXX")
	source_stage=$(mktemp "${source_file}.XXXXXX")
	install -m 0644 "$work/key.gpg" "$key_stage"
	cat >"$source_stage" <<EOF
Types: deb
URIs: $uri
Suites: $VERSION_CODENAME
Components: main
Architectures: $arch
Signed-By: $keyring $fingerprint
EOF
	chmod 0644 "$source_stage"
	mv -fT -- "$key_stage" "$keyring"
	mv -fT -- "$source_stage" "$source_file"
	apt-get --error-on=any update
	log "GnuPG repository configured. Check available versions with apt-cache policy gnupg2."
}

main "$@"
