#!/bin/bash
set -euo pipefail

# Build Ianus with a pinned GHCup toolchain and install it after the unit tests pass.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
readonly REPO=https://github.com/daviduhden/ianus.git
readonly BUILD_STATE=/var/lib/ianus-build
readonly INSTALLED_BINARY=/usr/local/bin/ianus
readonly INSTALLED_REVISION=/var/lib/ianus-installed-revision
readonly BUILD_POLICY=ghcup-v1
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

# Accept the shipped single-line storage layout. Never source the TOML or
# print its contents. Leave full configuration validation to Ianus.
check_storage() {
	local config=$1 state=$2 backend=$3 entry
	[[ ! -L $config ]] || error 'Refusing a symbolic link for the Ianus configuration'
	if [[ -e $config ]]; then
		[[ -f $config ]] || error 'Expected a regular Ianus configuration'
		state=$(awk -v expected="$backend" '
			BEGIN { backend = "sqlite"; links = "false" }
			{
				sub(/[[:space:]]*#.*/, "")
				gsub(/^[[:space:]]+|[[:space:]]+$/, "")
			}
			/^\[/ {
				storage = ($0 ~ /^\[[[:space:]]*storage[[:space:]]*\]$/)
				if (storage) sections++
				next
			}
			!storage || !length { next }
			{
				key = $0
				sub(/[[:space:]]*=.*/, "", key)
				sub(/^[a-z_]+[[:space:]]*=[[:space:]]*/, "")
				if (++seen[key] > 1) exit 1
				if (key == "directory" || key == "backend") {
					if ($0 !~ /^"[^"\\]+"$/ && $0 !~ /^\047[^\047]+\047$/) exit 1
					value = substr($0, 2, length - 2)
					if (key == "directory") dir = value
					else backend = value
				} else if (key == "require_existing_identity") {
					if ($0 !~ /^(true|false)$/) exit 1
				} else if (key == "encrypted") encrypted = $0
				else if (key == "encrypt_links") links = $0
				else if (key !~ /^(retention_seconds|link_registry_max_bytes)$/) exit 1
			}
			END {
				if (sections != 1 || dir !~ /^\// || backend != expected) exit 1
				if (backend == "postgresql" && (encrypted != "false" || links != "false")) exit 1
				print dir
			}
		' "$config") || error 'Ianus storage mismatch or unsupported TOML layout. Check the backend, directory and encryption settings.'
	fi
	if [[ $backend == postgresql ]]; then
		for entry in "$state"/links.sqlite3* "$state"/ianus_{chat,agent}.db*; do
			[[ ! -e $entry && ! -L $entry ]] || error 'SQLite state detected. Preserve the archive and migrate offline.'
		done
	elif [[ -e $state/ianus.postgres || -L $state/ianus.postgres ]]; then
		error 'PostgreSQL binding detected. Use --postgresql.'
	fi
}

prepare_postgres_assets() {
	local template=$1/config/ianus.toml unit=$1/contrib/systemd/ianus.service
	# Only the root-owned checkout is edited. install.sh preserves site TOML.
	sed -i '/^\[storage\]$/,/^\[/s/^encrypted = true$/backend = "postgresql"\nencrypted = false/' "$template"
	sed -i 's|^LoadCredential=db-key:/etc/ianus/db-key$|LoadCredential=postgres-dsn:/etc/ianus/postgres-dsn|' "$unit"
	if ! grep -Fxq 'backend = "postgresql"' "$template" ||
		! grep -Fxq 'encrypted = false' "$template" ||
		! grep -Fxq 'encrypt_links = false' "$template" ||
		! grep -Fxq 'LoadCredential=postgres-dsn:/etc/ianus/postgres-dsn' "$unit"; then
		error 'Unsupported Ianus PostgreSQL deployment assets'
	fi
}

# Run inside the transient build user only. Use the same targets and Cabal
# options for the preliminary plan and the build that produces the candidate.
build_targets() {
	local cabal=$1 backend=$2 plan=$3
	shift 3
	local -a targets=(ianus:exe:ianus ianus:test:ianus-unit ianus:test:ianus-integration)
	if [[ -f src/Ianus/LinkRegistry/Postgres.hs || $backend == postgresql ]]; then
		local -a verify=(python3 -B scripts/build-record.py check-backend "$backend" --plan "$plan")
		"$cabal" build "$@" -j1 --dry-run "${targets[@]}"
		"${verify[@]}"
		"$cabal" build "$@" -j1 "${targets[@]}"
		"${verify[@]}"
		return
	fi
	# Older SQLite checkouts predate the three-store plan validator.
	"$cabal" build "$@" -j1 "${targets[@]}"
	if [[ -f cabal.project.postgres ]]; then
		jq -e '
			."install-plan" as $plan |
			[$plan[] | select(."pkg-name" == "ianus" or ."pkg-name" == "simplex-chat" or ."pkg-name" == "simplexmq")] |
			(map(."pkg-name") | unique | length == 3) and
			all(.[]; .flags.client_postgres == false and (."pkg-name" == "ianus" or .flags.client_library == true)) and
			([$plan[] | select(."pkg-name" == "ianus" and ."component-name" == "lib") | .depends[]] as $deps |
				[$plan[] | select(.id as $id | $deps | index($id)) | ."pkg-name"] |
				index("postgresql-simple") == null and index("sqlcipher-simple") != null)
		' "$plan" >/dev/null || {
			echo "Ianus store plan mismatch" >&2
			exit 1
		}
	fi
}

# A successful start job can be followed by a crash during initialization.
verify_ianus_activation() {
	local attempt
	for ((attempt = 0; attempt < 5; attempt++)); do
		sleep 1 && systemctl is-active --quiet ianus.service &&
			[[ $(systemctl show ianus.service -p NRestarts --value) == 0 ]] || return 1
	done
}

main() {
	local ref=refs/heads/main build_only=0 commit compiler cabal_version command_name digest stamp
	local previous=none header snapshot backend=sqlite
	while (($#)); do
		case $1 in
		--commit)
			[[ ${2:-} =~ ^[0-9a-f]{40}$ ]] || error 'Expected a full Git commit ID'
			ref=$2
			shift 2
			;;
		--postgresql)
			backend=postgresql
			shift
			;;
		--build-only)
			build_only=1
			shift
			;;
		-h | --help)
			printf 'Usage: update-ianus [--commit FULL_SHA] [--build-only] [--postgresql]\n  --postgresql  Use PostgreSQL for Ianus links, SimpleX Chat and MQ. No data conversion.\n'
			return
			;;
		*) error "Unknown argument: $1" ;;
		esac
	done
	if ((EUID != 0)); then
		local -a args=()
		if [[ $ref != refs/heads/main ]]; then args+=(--commit "$ref"); fi
		if [[ $backend == postgresql ]]; then args+=(--postgresql); fi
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
	require_cmd python3
	if ((! build_only)); then check_storage /etc/ianus/ianus.toml /var/lib/ianus "$backend"; fi
	if [[ $backend == postgresql ]]; then ensure_packages libpq-dev; fi
	ensure_packages build-essential xz-utils ca-certificates libffi-dev libgmp-dev \
		libncurses-dev libnuma-dev libssl-dev zlib1g-dev

	# Keep the installer and deployment assets outside the build user's writable tree.
	WORK=$(mktemp -d /var/cache/ianus-source.XXXXXXXX)
	trap 'rm -rf -- "$WORK"' EXIT
	umask 022
	git init -q "$WORK/src"
	git -C "$WORK/src" fetch --no-tags --depth=1 "$REPO" "$ref"
	git -C "$WORK/src" checkout -q --detach FETCH_HEAD
	commit=$(git -C "$WORK/src" rev-parse HEAD)
	[[ $ref == refs/heads/main || $commit == "$ref" ]] || error 'Unexpected source revision'
	compiler=9.14.2
	cabal_version=3.16.1.0
	if grep -Eq 'base[[:space:]]+.*<[[:space:]]*4[.]19([,[:space:]]|$)' "$WORK/src/ianus.cabal"; then
		error "This Ianus revision requires base below 4.19 and cannot build with GHC $compiler"
	fi
	if [[ $backend == postgresql ]]; then
		[[ -f $WORK/src/cabal.project.postgres && -f $WORK/src/src/Ianus/LinkRegistry/Postgres.hs ]] ||
			error 'This Ianus revision lacks the three PostgreSQL stores'
	fi
	if [[ -f $WORK/src/cabal.project.postgres && ! -f $WORK/src/src/Ianus/LinkRegistry/Postgres.hs ]]; then
		require_cmd jq
	fi
	# Ianus can stay at the same commit while either SimpleX master advances.
	# Only reuse a matching binary after comparing the freshly prepared lock.
	if ((build_only == 0)) && [[ -f $INSTALLED_BINARY && -x $INSTALLED_BINARY && ! -L $INSTALLED_BINARY &&
		-f $INSTALLED_REVISION && ! -L $INSTALLED_REVISION ]]; then
		digest=$(sha256sum <"$INSTALLED_BINARY")
		if IFS= read -r header <"$INSTALLED_REVISION" &&
			[[ $header == "$commit ${digest%% *} $compiler $cabal_version $backend $BUILD_POLICY" ]]; then
			previous=$(tail -n +2 "$INSTALLED_REVISION" | sha256sum)
			previous=${previous%% *}
		fi
	fi
	chmod 0711 "$WORK"
	printf 'Preparing Ianus %s\n' "$commit"
	# Reserve stdout for the source record. Keep all build output on stderr.
	snapshot=$WORK/sources.lock
	local toolchain=${runtime_script%/*}/ghcup-build
	if [[ $runtime_script == *.bash ]]; then toolchain+=.bash; fi
	# shellcheck disable=SC2016 # Expanded by the unprivileged build shell.
	systemd-run --quiet --unit=ianus-build --wait --collect --pipe --expand-environment=no \
		-p "LoadCredential=ghcup-build:$toolchain" \
		-p DynamicUser=yes -p StateDirectory=ianus-build -p StateDirectoryMode=0700 \
		-p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
		-p ExecPaths="$BUILD_STATE" -p CPUQuota=100% -p Nice=15 -p TasksMax=128 \
		/bin/bash -euo pipefail -c "$(declare -f build_targets)"'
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
			backend=$3
			project=cabal.project
			if [[ $backend == postgresql ]]; then project=cabal.project.postgres; fi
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
				source "$CREDENTIALS_DIRECTORY/ghcup-build"
				prepare_haskell_toolchain "$4" "$5"
				if [[ ! -f $CABAL_DIR/config ]]; then "$cabal" user-config init; fi
				sed -i "s|http://hackage.haskell.org/|https://hackage.haskell.org/|" "$CABAL_DIR/config"
				"$cabal" update --project-file="$project"
				# Keep Ianus strict without promoting warnings in the vendored packages.
				printf "\npackage ianus\n    ghc-options: -Werror\n" >>"$project.local"
				# Use the same fresh project build directory for build, tests and lookup.
				project_options=(--project-file="$project" --builddir="$build/dist-newstyle" --with-compiler="$ghc" --disable-optimization)
				build_targets "$cabal" "$backend" "$build/dist-newstyle/cache/plan.json" "${project_options[@]}"
				"$cabal" test "${project_options[@]}" -j1 ianus-unit --test-show-details=direct
				binary=$("$cabal" list-bin -v0 "${project_options[@]}" ianus:exe:ianus | tail -n 1)
				[[ -n $binary && $(realpath -e -- "$binary") == "$(realpath -e -- "$build/dist-newstyle")/"* && -x $binary ]]
				banner=$("$binary" version)
				printf "%s\n" "$banner"
				if [[ $backend == postgresql || -f cabal.project.postgres ]]; then
					[[ $banner == *"($backend)" ]] || { echo "Ianus backend mismatch" >&2; exit 1; }
				fi
				[[ $(sha256sum <"$lock") == "$hash" ]]
				record_haskell_build ianus "$6" "$backend" "$project" "$build/dist-newstyle/cache/plan.json" "$binary" \
					"optimization=disabled" "ghc_options=-Werror" "sources_sha256=${hash%% *}" "$(<"$lock")"
				install -m 0600 "$lock" "$build/sources.lock"
				install -m 0600 "$build/dist-newstyle/cache/plan.json" "$build/plan.json"
				install -m 0755 "$binary" "$build/ianus"
				mv -fT "$build/sources.lock" "$STATE_DIRECTORY/sources.lock"
				mv -fT "$build/plan.json" "$STATE_DIRECTORY/plan.json"
				mv -fT "$build/ianus" "$STATE_DIRECTORY/ianus"
			} 3>&-
			printf "built %s\n" "${hash%% *}" >&3
			cat "$lock" >&3
		' build "$WORK/src" "$previous" "$backend" "$compiler" "$cabal_version" "$commit" >"$snapshot"
	IFS= read -r header <"$snapshot" || error 'Missing Ianus build source record'
	if [[ $previous != none && $header == "unchanged $previous" ]]; then
		printf 'Ianus %s and its prepared dependencies are already installed.\n' "$commit"
		return 0
	fi
	digest=$(tail -n +2 "$snapshot" | sha256sum)
	[[ $header == "built ${digest%% *}" ]] || error 'Invalid Ianus build source record'
	((build_only == 0)) || return 0
	[[ -f $BUILD_STATE/ianus && ! -L $BUILD_STATE/ianus ]] || error 'Missing build artifact'
	check_storage /etc/ianus/ianus.toml /var/lib/ianus "$backend"
	if [[ $backend == postgresql ]]; then
		prepare_postgres_assets "$WORK/src"
		if systemctl is-active --quiet ianus.service && [[ ! -s /etc/ianus/postgres-dsn ]]; then
			error 'Active Ianus service requires /etc/ianus/postgres-dsn'
		fi
	fi
	local was_active=0
	if systemctl is-active --quiet ianus.service; then was_active=1; fi
	# Deployment scripts come from the selected root-owned checkout.
	[[ -f $WORK/src/scripts/install.sh && ! -L $WORK/src/scripts/install.sh ]] ||
		error 'Expected a regular Ianus deployment script'
	git -C "$WORK/src" diff --quiet HEAD -- scripts/install.sh ||
		error 'Ianus installation script changed after checkout'
	DESTDIR='' "$WORK/src/scripts/install.sh" "$BUILD_STATE/ianus"
	systemd-sysusers /usr/local/lib/sysusers.d/ianus.conf
	systemctl daemon-reload
	if ((was_active)); then
		if ! systemctl try-restart ianus.service || ! verify_ianus_activation; then
			systemctl stop ianus.service || printf '%s\n' 'Failed to stop Ianus' >&2
			error "Ianus $commit failed activation. Revision not recorded. Inspect journalctl -u ianus.service and storage compatibility before restoring"
		fi
	fi
	digest=$(sha256sum <"$INSTALLED_BINARY")
	stamp=$(mktemp "$WORK/installed-revision.XXXXXXXX")
	printf '%s %s %s %s %s %s\n' "$commit" "${digest%% *}" "$compiler" "$cabal_version" "$backend" "$BUILD_POLICY" >"$stamp"
	tail -n +2 "$snapshot" >>"$stamp"
	mv -fT -- "$stamp" "$INSTALLED_REVISION"
	if [[ $backend == postgresql ]]; then
		printf '%s\n' 'Use /etc/ianus/postgres-dsn (root, 0600). Back up all three schemas and local state together.'
	fi
	printf 'Installed Ianus %s. Configure new installations before enabling ianus.service.\n' "$commit"
}

main "$@"
