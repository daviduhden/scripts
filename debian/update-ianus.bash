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
	local ref=refs/heads/main build_only=0 commit compiler command_name digest stamp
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
	for command_name in systemd-run tar gzip ghc cabal pkg-config git curl diff xz; do
		require_cmd "$command_name"
	done
	ensure_packages build-essential ca-certificates libffi-dev libgmp-dev \
		libncurses-dev libnuma-dev libssl-dev zlib1g-dev
	compiler=$(/usr/bin/ghc --numeric-version)
	[[ $compiler == 9.6.* ]] || error "Ianus requires GHC 9.6.x; Debian provides $compiler"
	printf 'Using Debian GHC %s and cabal-install %s\n' "$compiler" "$(/usr/bin/cabal --numeric-version)"

	# Keep the installer and deployment assets outside the build user's writable tree.
	WORK=$(mktemp -d /var/cache/ianus-source.XXXXXXXX)
	trap 'rm -rf -- "$WORK"' EXIT
	umask 022
	git init -q "$WORK/src"
	git -C "$WORK/src" fetch --no-tags --depth=1 "$REPO" "$ref"
	git -C "$WORK/src" checkout -q --detach FETCH_HEAD
	commit=$(git -C "$WORK/src" rev-parse HEAD)
	[[ $ref == refs/heads/main || $commit == "$ref" ]] || error 'Unexpected source revision'
	if ((build_only == 0)) && [[ -x $INSTALLED_BINARY && -f $INSTALLED_REVISION ]]; then
		digest=$(sha256sum <"$INSTALLED_BINARY")
		if [[ $(<"$INSTALLED_REVISION") == "$commit ${digest%% *}" ]]; then
			printf 'Ianus %s is already installed.\n' "$commit"
			return 0
		fi
	fi
	chmod 0711 "$WORK"
	printf 'Building Ianus %s\n' "$commit"
	# shellcheck disable=SC2016 # Expanded by the unprivileged build shell.
	systemd-run --unit=ianus-build --wait --collect --pipe --expand-environment=no \
		-p DynamicUser=yes -p StateDirectory=ianus-build -p StateDirectoryMode=0700 \
		-p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
		-p ExecPaths="$BUILD_STATE" -p CPUQuota=100% -p Nice=15 -p TasksMax=128 \
		/bin/bash -euo pipefail -c '
			export HOME="$STATE_DIRECTORY" CABAL_DIR="$STATE_DIRECTORY/cabal" LC_ALL=C
			unset GHCRTS
			build=$(mktemp -d "$STATE_DIRECTORY/build.XXXXXXXX")
			trap '\''rm -rf -- "$build"'\'' EXIT
			export TMPDIR="$build/tmp"
			mkdir "$TMPDIR"
			cp -R -- "$1" "$build/src"
			cd "$build/src"
			./scripts/prepare-sources.sh
			if [[ ! -f $CABAL_DIR/config ]]; then cabal user-config init; fi
			sed -i "s|http://hackage.haskell.org/|https://hackage.haskell.org/|" "$CABAL_DIR/config"
			cabal update
			# Use the same fresh project build directory for build, tests and lookup.
			project_options=(--builddir="$build/dist-newstyle" --with-compiler=/usr/bin/ghc --disable-optimization)
			GHCRTS="-A4m -c" cabal build "${project_options[@]}" -j1 exe:ianus
			cabal test "${project_options[@]}" -j1 ianus-unit --test-show-details=direct
			binary=$(cabal list-bin "${project_options[@]}" exe:ianus)
			"$binary" version
			install -m 0755 "$binary" "$build/ianus"
			mv -fT "$build/ianus" "$STATE_DIRECTORY/ianus"
		' build "$WORK/src"
	((build_only == 0)) || return 0
	[[ -f $BUILD_STATE/ianus && ! -L $BUILD_STATE/ianus ]] || error 'Missing build artifact'
	"$WORK/src/scripts/install.sh" "$BUILD_STATE/ianus"
	systemd-sysusers /usr/local/lib/sysusers.d/ianus.conf
	systemctl daemon-reload
	systemctl try-restart ianus.service
	digest=$(sha256sum <"$INSTALLED_BINARY")
	stamp=$(mktemp "$WORK/installed-revision.XXXXXXXX")
	printf '%s %s\n' "$commit" "${digest%% *}" >"$stamp"
	mv -fT -- "$stamp" "$INSTALLED_REVISION"
	printf 'Installed Ianus %s. Configure new installations before enabling ianus.service.\n' "$commit"
}

main "$@"
