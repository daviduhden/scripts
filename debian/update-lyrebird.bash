#!/bin/bash

set -euo pipefail

# Build Lyrebird as an unprivileged user with an existing Go toolchain.
# Use the latest tag, or the default branch if no tag exists, then publish
# the executable under /usr/local/bin.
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

REPO="tpo/anti-censorship/pluggable-transports/lyrebird"
REPO_URL="https://gitlab.torproject.org/${REPO}.git"
BUILD_DIR=
BIN_NAME="lyrebird"

log() { printf '%s [INFO] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%F %T')" "$*"; }
error() {
	printf '%s [ERROR] %s\n' "$(date '+%F %T')" "$*" >&2
	exit 1
}

# Re-exec through sudo when the script was not started as root. SCRIPT_ARGS
# keeps the original command line across the privilege boundary.
require_root() {
	if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
		return 0
	fi
	if ! command -v sudo >/dev/null 2>&1; then
		error "Root privileges are required and sudo was not found."
	fi
	log "Re-executing this script via sudo to gain root privileges..."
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

ensure_go() {
	require_cmd go
	log "Go version: $(go version)"
}

clone_source() {
	git clone "$REPO_URL" "$HOME/$BIN_NAME"
	cd "$HOME/$BIN_NAME"
	local tagged_commit latest_tag
	tagged_commit=$(git rev-list --tags --max-count=1)
	if [[ -n $tagged_commit ]]; then
		latest_tag=$(git describe --tags "$tagged_commit")
		git checkout "tags/$latest_tag" -q
	fi
}

build_worker() {
	local REPO_URL=$1 BIN_NAME=$2
	clone_source
	log "Building lyrebird..."
	make build
	[[ -x ./lyrebird ]] || error "Build failed: lyrebird binary not found."
}

install_lyrebird() {
	local staged backup file=$BUILD_DIR/$BIN_NAME/lyrebird
	log "Installing lyrebird to /usr/local/bin..."
	regular_build_output "$file" || error 'Expected a regular build output.'
	# Stage beside the destination and rename atomically. A plain cp over a
	# running transport fails with ETXTBSY on Linux.
	staged=$(mktemp /usr/local/bin/.lyrebird.XXXXXX) || {
		error "Cannot create a staging file for lyrebird."
	}
	if ! cat -- "$file" >"$staged" || ! chmod 0755 "$staged"; then
		rm -f "$staged"
		error "Cannot stage lyrebird."
	fi
	if cmp -s -- "$staged" /usr/local/bin/lyrebird; then
		rm -f -- "$staged"
		log 'Lyrebird is already installed.'
		return
	fi
	if [ -e /usr/local/bin/lyrebird ]; then
		backup="/usr/local/bin/lyrebird.bak.$(date +%Y%m%d%H%M%S)"
		cp -p /usr/local/bin/lyrebird "$backup" ||
			warn "Could not back up the previous lyrebird binary."
	fi
	if ! mv -fT -- "$staged" /usr/local/bin/lyrebird; then
		rm -f "$staged"
		error "Cannot activate lyrebird."
	fi
	log "Lyrebird installed successfully."
}

check_prereqs() {
	require_cmd git
	require_cmd make
	ensure_go
}

run_update() {
	run_isolated_build "$(declare -f build_worker clone_source log error)" \
		'' "$REPO_URL" "$BIN_NAME" || error "The isolated Lyrebird build failed."
	install_lyrebird
}

main() {
	local helper=${runtime_script%/*}/isolated-build
	require_root
	if [[ $runtime_script == *.bash ]]; then helper+=.bash; fi
	# shellcheck source=debian/isolated-build.bash
	source "$helper"
	check_build_backend lyrebird || error "An isolated Lyrebird build account is required."
	check_prereqs
	run_update
}

main "$@"
