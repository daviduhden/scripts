#!/bin/bash
set -euo pipefail

# Build Ianus with Debian's toolchain and install it after the unit tests pass.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
readonly REPO=https://github.com/daviduhden/ianus.git
readonly BUILD_STATE=/var/lib/ianus-build
readonly INSTALLED_BINARY=/usr/local/bin/ianus
readonly INSTALLED_REVISION=/var/lib/ianus-installed-revision
WORK=''

error() {
	printf '[ERROR] %s\n' "$*" >&2
	exit 1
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

ensure_packages() {
	local dir=${runtime_script%/*} helper
	helper=$dir/ensure-apt-packages
	if [[ ! -f $helper ]]; then helper=$dir/../scripts/ensure-apt-packages.bash; fi
	/bin/bash "$helper" "$@"
}

main() {
	local ref=refs/heads/main build_only=0 commit compiler cabal_version command_name digest stamp
	local previous=none header snapshot
	while (($#)); do
		case $1 in
		--commit)
			[[ ${2:-} =~ ^[0-9a-f]{40}$ ]] || error 'Expected a full Git commit ID'
			ref=$2
			shift 2
			;;
		--build-only)
			build_only=1
			shift
			;;
		-h | --help)
			printf 'Usage: update-ianus [--commit FULL_SHA] [--build-only]\n'
			return
			;;
		*) error "Unknown argument: $1" ;;
		esac
	done
	if ((EUID != 0)); then
		local -a args=()
		if [[ $ref != refs/heads/main ]]; then args+=(--commit "$ref"); fi
		if ((build_only)); then args+=(--build-only); fi
		exec sudo -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "${args[@]}"
	fi
	[[ -r /etc/debian_version && -d /run/systemd/system ]] || error 'Requires Debian with systemd'
	case $(dpkg --print-architecture) in
	amd64 | arm64) ;;
	*) error 'Requires amd64 or arm64' ;;
	esac
	require_cmd flock
	exec 9>/run/update-ianus.lock
	flock -n 9 || error 'Another Ianus update is running'
	for command_name in systemd-run tar gzip pkg-config git curl diff xz sed grep sha256sum; do
		require_cmd "$command_name"
	done
	ensure_packages ghc cabal-install build-essential ca-certificates libffi-dev libgmp-dev \
		libncurses-dev libnuma-dev libssl-dev zlib1g-dev
	require_cmd /usr/bin/ghc
	require_cmd /usr/bin/cabal
	compiler=$(/usr/bin/ghc --numeric-version)
	cabal_version=$(/usr/bin/cabal --numeric-version)
	[[ $compiler == 9.6.* ]] || error "Ianus requires GHC 9.6.x; Debian provides $compiler"
	printf 'Using Debian GHC %s and cabal-install %s\n' "$compiler" "$cabal_version"

	# Keep the installer and deployment assets outside the build user's writable tree.
	WORK=$(mktemp -d /var/cache/ianus-source.XXXXXXXX)
	trap 'rm -rf -- "$WORK"' EXIT
	umask 022
	git init -q "$WORK/src"
	git -C "$WORK/src" fetch --no-tags --depth=1 "$REPO" "$ref"
	git -C "$WORK/src" checkout -q --detach FETCH_HEAD
	commit=$(git -C "$WORK/src" rev-parse HEAD)
	[[ $ref == refs/heads/main || $commit == "$ref" ]] || error 'Unexpected source revision'
	# Ianus can stay at the same commit while either SimpleX master advances.
	# Only reuse a matching binary after comparing the freshly prepared lock.
	if ((build_only == 0)) && [[ -f $INSTALLED_BINARY && -x $INSTALLED_BINARY && ! -L $INSTALLED_BINARY &&
		-f $INSTALLED_REVISION && ! -L $INSTALLED_REVISION ]]; then
		digest=$(sha256sum <"$INSTALLED_BINARY")
		if IFS= read -r header <"$INSTALLED_REVISION" &&
			[[ $header == "$commit ${digest%% *} $compiler $cabal_version" ]]; then
			previous=$(tail -n +2 "$INSTALLED_REVISION" | sha256sum)
			previous=${previous%% *}
		fi
	fi
	chmod 0711 "$WORK"
	printf 'Preparing Ianus %s\n' "$commit"
	# Reserve stdout for the source record. Keep all build output on stderr.
	snapshot=$WORK/sources.lock
	# shellcheck disable=SC2016 # Expanded by the unprivileged build shell.
	systemd-run --quiet --unit=ianus-build --wait --collect --pipe --expand-environment=no \
		-p DynamicUser=yes -p StateDirectory=ianus-build -p StateDirectoryMode=0700 \
		-p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
		-p ExecPaths="$BUILD_STATE" -p CPUQuota=100% -p Nice=15 -p TasksMax=128 \
		/bin/bash -euo pipefail -c '
			exec 3>&1 1>&2
			export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8
			export HOME="$STATE_DIRECTORY" CABAL_DIR="$STATE_DIRECTORY/cabal"
			unset GHCRTS
			build=$(mktemp -d "$STATE_DIRECTORY/build.XXXXXXXX")
			trap '\''rm -rf -- "$build"'\'' EXIT
			export TMPDIR="$build/tmp"
			mkdir "$TMPDIR"
			cp -R -- "$1" "$build/src"
			cd "$build/src"
			./scripts/prepare-sources.sh 3>&-
			lock=vendor/current/sources.lock
			if [[ -f $lock && ! -L $lock ]]; then
				for package in simplex-chat simplexmq; do
					[[ $(grep -Ec "^[0-9a-f]{40} $package$" "$lock") == 1 ]]
				done
				hash=$(sha256sum <"$lock")
				[[ $(readlink vendor/current) == "snapshot-${hash%% *}" ]]
			elif grep -Eq "^packages: .*vendor/simplex-chat vendor/simplexmq([[:space:]]|$)" cabal.project &&
				[[ ! -e vendor/current && ! -L vendor/current ]]; then
				# Older Ianus commits pinned both archives in the preparation script.
				lock=$build/legacy.lock
				sha256sum scripts/prepare-sources.sh >"$lock"
				hash=$(sha256sum <"$lock")
			else
				echo "Missing Ianus source lock." >&2
				exit 1
			fi
			if [[ ${hash%% *} == "$2" ]]; then
				printf "unchanged %s\n" "$2" >&3
				exit 0
			fi
			{
				if [[ ! -f $CABAL_DIR/config ]]; then /usr/bin/cabal user-config init; fi
				sed -i "s|http://hackage.haskell.org/|https://hackage.haskell.org/|" "$CABAL_DIR/config"
				/usr/bin/cabal update
				# Use the same fresh project build directory for build, tests and lookup.
				project_options=(--builddir="$build/dist-newstyle" --with-compiler=/usr/bin/ghc --disable-optimization)
				/usr/bin/cabal build "${project_options[@]}" -j1 ianus:exe:ianus ianus:test:ianus-unit ianus:test:ianus-integration
				/usr/bin/cabal test "${project_options[@]}" -j1 ianus-unit --test-show-details=direct
				binary=$(/usr/bin/cabal list-bin -v0 "${project_options[@]}" ianus:exe:ianus | tail -n 1)
				[[ -n $binary && $(realpath -e -- "$binary") == "$(realpath -e -- "$build/dist-newstyle")/"* && -x $binary ]]
				"$binary" version
				[[ $(sha256sum <"$lock") == "$hash" ]]
				install -m 0600 "$lock" "$build/sources.lock"
				install -m 0600 "$build/dist-newstyle/cache/plan.json" "$build/plan.json"
				install -m 0755 "$binary" "$build/ianus"
				mv -fT "$build/sources.lock" "$STATE_DIRECTORY/sources.lock"
				mv -fT "$build/plan.json" "$STATE_DIRECTORY/plan.json"
				mv -fT "$build/ianus" "$STATE_DIRECTORY/ianus"
			} 3>&-
			printf "built %s\n" "${hash%% *}" >&3
			cat "$lock" >&3
		' build "$WORK/src" "$previous" >"$snapshot"
	IFS= read -r header <"$snapshot" || error 'Missing Ianus build source record'
	if [[ $previous != none && $header == "unchanged $previous" ]]; then
		printf 'Ianus %s and its prepared dependencies are already installed.\n' "$commit"
		return 0
	fi
	digest=$(tail -n +2 "$snapshot" | sha256sum)
	[[ $header == "built ${digest%% *}" ]] || error 'Invalid Ianus build source record'
	((build_only == 0)) || return 0
	[[ -f $BUILD_STATE/ianus && ! -L $BUILD_STATE/ianus ]] || error 'Missing build artifact'
	DESTDIR='' "$WORK/src/scripts/install.sh" "$BUILD_STATE/ianus"
	systemd-sysusers /usr/local/lib/sysusers.d/ianus.conf
	systemctl daemon-reload
	systemctl try-restart ianus.service
	digest=$(sha256sum <"$INSTALLED_BINARY")
	stamp=$(mktemp "$WORK/installed-revision.XXXXXXXX")
	printf '%s %s %s %s\n' "$commit" "${digest%% *}" "$compiler" "$cabal_version" >"$stamp"
	tail -n +2 "$snapshot" >>"$stamp"
	mv -fT -- "$stamp" "$INSTALLED_REVISION"
	printf 'Installed Ianus %s. Configure new installations before enabling ianus.service.\n' "$commit"
}

main "$@"
