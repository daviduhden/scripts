#!/bin/bash

# Give each source build a dedicated identity and private output tree.
# The updater calls this helper as root, then publishes selected files only.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

check_build_backend() {
	case $1 in
	btop | lyrebird) ;;
	*) return 1 ;;
	esac
	BUILD_ACCOUNT=
	if [[ -d /run/systemd/system ]]; then
		command -v systemd-run >/dev/null || return 1
		return 0
	fi
	# Non-systemd hosts must have a separate, non-login build account for
	# each updater. Never create or reconfigure an existing account here.
	BUILD_ACCOUNT=$1-build
	command -v setpriv >/dev/null || return 1
	command -v unshare >/dev/null || return 1
	command -v flock >/dev/null || return 1
	check_build_account "$BUILD_ACCOUNT"
}

check_build_account() {
	local record name shell
	record=$(getent passwd "$1") || return 1
	IFS=: read -r name _ BUILD_UID BUILD_GID _ _ shell <<<"$record"
	[[ $name == "$1" && $BUILD_UID =~ ^[1-9][0-9]*$ &&
		$BUILD_GID =~ ^[1-9][0-9]*$ && $BUILD_UID != 65534 && $BUILD_GID != 65534 &&
		($shell == /usr/sbin/nologin || $shell == /bin/false) ]] || return 1
	[[ $(getent passwd "$BUILD_UID") == "$record" &&
		$(getent group "$BUILD_GID") == "$name:"* ]]
}

unused_build_identity() {
	local database
	# DynamicUser would reuse a static account or group of the same name.
	for database in passwd group; do
		if getent "$database" "$1" >/dev/null; then
			return 1
		elif [[ $? != 2 ]]; then
			return 1
		fi
	done
}

cleanup_isolated_build() {
	local task_pattern='^/(run|var/tmp)/sourcebuild_[[:alnum:]]{12}$'
	[[ $BUILD_TASK =~ $task_pattern ]] || return 1
	if [[ ${BUILD_DIR:-} == /var/cache/private/"${BUILD_TASK##*/}" ]]; then
		local link=/var/cache/${BUILD_DIR##*/}
		if [[ -L $link && $(readlink -e -- "$link") == "$BUILD_DIR" ]]; then
			rm -f -- "$link"
		fi
		rm -rf -- "$BUILD_DIR"
	fi
	rm -rf -- "$BUILD_TASK"
}

run_account_build() {
	local helper=$1 lock
	shift
	# Serialize the dedicated account. A fresh PID namespace ends any
	# remaining descendants before the privileged publisher reads output.
	exec {lock}>"/run/$BUILD_ACCOUNT.lock" || return 1
	flock -n "$lock" || return 1
	BUILD_DIR=$BUILD_TASK/work
	install -d -m 0700 -o "$BUILD_UID" -g "$BUILD_GID" "$BUILD_DIR" || return 1
	if [[ -n $helper ]]; then
		install -m 0644 "$helper" "$BUILD_TASK/release-verify" || return 1
	fi
	chmod 0644 "$BUILD_TASK/worker" || return 1
	chmod 0711 "$BUILD_TASK" || return 1
	unshare --pid --fork --kill-child -- \
		setpriv --reuid="$BUILD_UID" --regid="$BUILD_GID" \
		--clear-groups --no-new-privs -- \
		/usr/bin/env -i HOME="$BUILD_DIR" PATH="$PATH" \
		/bin/bash -euo pipefail "$BUILD_TASK/worker" "$@" \
		{lock}>&- </dev/null || return 1
	chmod 0700 "$BUILD_TASK"
}

run_transient_build() {
	local unit=$1 helper=$2
	local -a credentials=()
	shift 2
	if [[ -n $helper ]]; then
		# systemd rejects the parent component in the source-tree path.
		helper=$(readlink -e -- "$helper") || return 1
		credentials+=(-p "LoadCredential=release-verify:$helper")
	fi
	systemd-run --quiet --wait --collect --pipe \
		--unit="$unit" -p DynamicUser=yes -p KillMode=control-group \
		-p "CacheDirectory=$unit" -p CacheDirectoryMode=0700 \
		-p ProtectSystem=strict -p ProtectHome=yes -p NoNewPrivileges=yes \
		-p PrivateTmp=yes -p PrivateDevices=yes -p UMask=0077 \
		-p "LoadCredential=worker:$BUILD_TASK/worker" "${credentials[@]}" \
		/bin/bash -eu -s -- "$PATH" "$@" <<'LAUNCH'
path=$1
shift
exec /usr/bin/env -i HOME="$CACHE_DIRECTORY" PATH="$path" \
	/bin/bash -euo pipefail "$CREDENTIALS_DIRECTORY/worker" "$@"
LAUNCH
}

# Arguments are trusted function declarations, an optional file to pass
# read-only to the worker, and positional data for build_worker. Never put
# release names or paths in the shell program.
run_isolated_build() {
	local functions=$1 helper=$2 unit path base=/run
	shift 2
	if [[ -n $BUILD_ACCOUNT ]]; then base=/var/tmp; fi
	BUILD_TASK=$(mktemp -d "$base/sourcebuild_XXXXXXXXXXXX") || return 1
	BUILD_DIR=
	trap cleanup_isolated_build EXIT
	printf '%s\n' "$functions" >"$BUILD_TASK/worker" || return 1
	cat >>"$BUILD_TASK/worker" <<'WORKER' || return 1
((EUID != 0 && EUID != 65534))
umask 077
cd -- "$HOME"
build_worker "$@"
WORKER
	if [[ -n $BUILD_ACCOUNT ]]; then
		run_account_build "$helper" "$@"
		return
	fi
	unit=${BUILD_TASK##*/}
	unused_build_identity "$unit" || return 1
	if [[ -e /var/cache/private || -L /var/cache/private ]]; then
		[[ -d /var/cache/private && ! -L /var/cache/private &&
			$(stat -c '%u:%a' -- /var/cache/private) == 0:700 ]] || return 1
	fi
	for path in "/var/cache/$unit" "/var/cache/private/$unit"; do
		[[ ! -e $path && ! -L $path ]] || return 1
	done
	BUILD_DIR=/var/cache/private/$unit
	run_transient_build "$unit" "$helper" "$@" || return 1
	# systemd keeps dynamic users' caches behind a root-only directory.
	# This also prevents access by a later unit that reuses the same UID.
	[[ $(stat -c '%u:%a' -- /var/cache/private) == 0:700 &&
		-d $BUILD_DIR && ! -L $BUILD_DIR &&
		$(readlink -e -- "/var/cache/$unit") == "$BUILD_DIR" ]]
}

# Called only after the build and its descendants have stopped.
# Check the entire path before reading any unprivileged output as root.
regular_build_output() {
	local file=$1
	[[ $file == "$BUILD_DIR/"* && $(readlink -e -- "$file") == "$file" &&
		-f $file && -s $file && ! -L $file && $(stat -c %h -- "$file") == 1 ]]
}
