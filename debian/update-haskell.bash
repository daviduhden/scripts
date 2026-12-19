#!/bin/bash -p
# Update the shared GHCup toolchain and build compatible HLS as an unprivileged user.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

set -Eeuo pipefail

export PATH=/usr/local/sbin:/opt/.ghcup/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C HOME=/root GHCUP_INSTALL_BASE_PREFIX=/opt
umask 077

readonly bin=/opt/.ghcup/bin state=/var/lib/update-haskell
readonly log_file=/var/log/update-haskell.log
readonly version_pattern='^[0-9]+(\.[0-9]+)+(-r[0-9]+)?$'
declare -A selected=() latest=()
mode=update
cleanup=0
force=0
verbose=0
work=
build_unit=
result=0
SECONDS=0

usage() {
	cat <<'HELP'
Usage: update-haskell [--check | --dry-run] [--verbose] [--force]
                      [--ghcup] [--ghc] [--cabal] [--hls] [--stack]
       update-haskell --cleanup

Without a component selector, update all tools to the stable GHCup latest tags.
--check      Report current versions and availability without changing selections.
--dry-run    Show the actions that would be taken without installing anything.
--verbose    Include additional GHCup output.
--force      Revalidate and reselect installed tools, and retry failed operations.
--cleanup    Clear disposable global GHCup cache and temporary files only.
Exit codes: 0 success, 1 update error, 2 HLS compatibility pending,
            64 invalid usage, 75 another maintenance operation holds the lock,
            77 root is required.
HELP
}

for arg in "$@"; do
	case "$arg" in
	--help)
		usage; exit 0
		;;
	--check | --dry-run)
		if [[ $mode != update ]]; then
			usage >&2; exit 64
		fi
		mode=${arg#--}
		;;
	--verbose) verbose=1 ;;
	--force) force=1 ;;
	--cleanup) cleanup=1 ;;
	--ghcup | --ghc | --cabal | --hls | --stack) selected[${arg#--}]=1 ;;
	*)
		usage >&2; exit 64
		;;
	esac
done
if ((cleanup)) && { ((${#selected[@]} || force)) || [[ $mode != update ]]; }; then
	usage >&2
	exit 64
fi
if ((EUID != 0)); then
	printf 'update-haskell must run as root.\n' >&2; exit 77
fi

log() {
	local line
	line="$(date '+%Y-%m-%dT%H:%M:%S%z') $*"
	printf '%s\n' "$line" >&2
	printf '%s\n' "$line" >>"$log_file"
}

finish() {
	local status=$1
	trap - EXIT
	if [[ -n $build_unit ]]; then systemctl stop "$build_unit" >/dev/null 2>&1 || :; fi
	if [[ -n $work ]]; then rm -rf -- "$work"; fi
	log "Finished in ${SECONDS}s (exit $status)."
	exit "$status"
}

if [[ ! -f $log_file || -L $log_file ]]; then
	printf 'Missing or unsafe log file: %s\n' "$log_file" >&2
	exit 1
fi
exec 8>"$state/lock"
if ! flock -n 8; then
	log 'An update-haskell process is already running.'; exit 75
fi
trap 'finish "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'log "Unexpected error at line $LINENO."' ERR
log "Starting mode=$mode force=$force cleanup=$cleanup."
if [[ $mode == update && -d /run/uhden-vps-maintenance ]]; then
	exec 9>>/run/uhden-vps-maintenance/lock
	if ! flock -w 3300 9; then
		log 'Timed out waiting for server maintenance.'; exit 75
	fi
fi
work=$(mktemp -d "$state/work.XXXXXXXX")
chmod 0711 "$work"
tool_env=(/usr/bin/env -i HOME=/root LC_ALL=C PATH="$PATH"
	GHCUP_INSTALL_BASE_PREFIX=/opt GHCUP_SKIP_UPDATE_CHECK=1)
hls_probe=(/usr/sbin/runuser -u haskell-build -- /usr/bin/env -i HOME=/nonexistent
	LC_ALL=C PATH="$PATH" GHCUP_INSTALL_BASE_PREFIX=/opt)
ghcup_options=(--verify --url-source default --no-stack-setup --no-paginate --keep never)
if ((verbose)); then ghcup_options+=(--verbose); fi

low_priority() {
	if [[ -x /usr/bin/ionice ]]; then
		/usr/bin/ionice -c2 -n7 /usr/bin/nice -n 15 "$@"
	else
		/usr/bin/nice -n 15 "$@"
	fi
}

ghcup_call() {
	local limit=$1
	shift
	low_priority timeout --kill-after=20s "$limit" "${tool_env[@]}" "$bin/ghcup" "${ghcup_options[@]}" "$@"
}

retry() {
	local attempt
	for attempt in 1 2 3; do
		if "$@"; then return 0; fi
		if ((attempt < 3)); then
			log "Attempt $attempt failed. Retrying in $((attempt * 15))s."
			sleep "$((attempt * 15))"
		fi
	done
	return 1
}

has_space() {
	local required=$1 location free inodes
	shift
	for location in "$@"; do
		free=$(df -Pk -- "$location" | awk 'END {print $4}') || return 1
		inodes=$(df -Pi -- "$location" | awk 'END {print $4}') || return 1
		if [[ ! $free =~ ^[0-9]+$ || ! $inodes =~ ^[0-9]+$ ]] ||
			((free < required * 1024 * 1024 || inodes < 100000)); then
			log "Insufficient space or inodes on $location (need ${required} GiB and 100000 inodes)."
			return 1
		fi
	done
}

capture_ghcup() {
	local limit=$1
	shift
	ghcup_call "$limit" "$@" >>"$log_file" 2>&1
}

if ((cleanup)); then
	capture_ghcup 120 --offline gc --cache --tmpdirs
	log 'Cleaned disposable GHCup caches and temporary directories.'
	exit 0
fi

if ! retry ghcup_call 120 --metadata-caching 0 --metadata-fetching-mode Strict list -r >"$work/metadata" 2>>"$log_file"; then
	log 'Could not refresh official GHCup metadata.'; exit 1
fi
for tool in ghcup ghc cabal hls stack; do
	candidate=$(awk -v tool="$tool" '$1 == tool && $3 ~ /(^|,)latest(,|$)/ {print $2}' "$work/metadata")
	if [[ ! $candidate =~ $version_pattern ]]; then
		log "No unique stable latest tag for $tool."
		exit 1
	fi
	latest[$tool]=$candidate
done

# Cabal and Stack report their available package version without a GHCup revision suffix.
binary_version() {
	local tool=$1 executable=$2 output
	case "$tool" in
	ghcup | ghc | cabal | stack)
		timeout 30 "${tool_env[@]}" "$executable" --numeric-version
		;;
	hls)
		output=$(timeout 30 "${hls_probe[@]}" "$executable" --version) || return
		sed -nE 's/.*haskell-language-server(-wrapper)? version: ([0-9.]+).*/\2/p' <<<"$output"
		;;
	esac
}

active_release() {
	local tool=$1 path
	case "$tool" in
	ghcup)
		binary_version ghcup "$bin/ghcup"; return
		;;
	hls)
		path=$(readlink -f "$bin/haskell-language-server-wrapper") || return
		case "$path" in
		*/local-hls/*) path=${path#*/local-hls/} ;;
		*/hls/*) path=${path#*/hls/} ;;
		esac
		printf '%s\n' "${path%%/*}"; return
		;;
	ghc)
		path=$(readlink -f "$bin/ghc") || return
		path=${path#*/ghc/}
		printf '%s\n' "${path%%/*}"; return
		;;
	esac
	path=$(readlink -f "$bin/$tool") || return
	path=${path#*/"$tool"/}
	printf '%s\n' "${path%%/*}"
}

wants() {
	((${#selected[@]} == 0)) || [[ ${selected[$1]+set} ]]
}

check_binary() {
	local tool=$1 executable=$2 release=$3 actual
	actual=$(binary_version "$tool" "$executable") || return 1
	[[ $actual == "${release%-r*}" ]]
}

upgrade_ghcup() {
	local target=$1 candidate=$work/ghcup
	has_space 10 /opt "$work" || return 1
	# Stage and test the new manager before replacing the active executable.
	retry capture_ghcup 300 upgrade --target "$candidate" --force || return 1
	check_binary ghcup "$candidate" "$target" || return 1
	install -m 0755 "$candidate" "$bin/.ghcup.next" || return 1
	mv -Tf "$bin/.ghcup.next" "$bin/ghcup"
}

restore_selection() {
	local tool=$1 previous=$2
	if [[ $previous =~ $version_pattern ]]; then
		capture_ghcup 120 --offline set "$tool" "$previous" ||
			log "Could not restore the previous $tool selection ($previous)."
	else
		capture_ghcup 120 --offline unset "$tool" ||
			log "Could not clear the failed $tool selection."
	fi
}

publish_ghc_commands() {
	local release=$1 tool name source link
	for tool in ghc ghc-pkg; do
		name="$tool-$release"
		source="$bin/$name"
		link="/usr/local/bin/$name"
		[[ -x $source ]] || return 1
		if [[ -L $link && $(readlink "$link") == "$source" ]]; then continue; fi
		if [[ -e $link || -L $link ]]; then
			log "Preserving the existing launcher at $link."
			return 1
		fi
		ln -s -- "$source" "$link" || return 1
	done
}

install_tool() {
	local tool=$1 target=$2 previous=$3 candidate
	case "$tool" in
	ghc) candidate="$bin/ghc-$target" ;;
	*) candidate="$bin/$tool-$target" ;;
	esac
	if ! check_binary "$tool" "$candidate" "$target"; then
		has_space 10 /opt || return 1
		retry capture_ghcup 1800 install "$tool" "$target" --no-set || return 1
		check_binary "$tool" "$candidate" "$target" || return 1
	fi
	if [[ $tool == ghc ]]; then publish_ghc_commands "$target" || return 1; fi
	if ! capture_ghcup 120 --offline set "$tool" "$target" ||
		! check_binary "$tool" "$bin/$tool" "$target"; then
		restore_selection "$tool" "$previous"
		return 1
	fi
}

hls_server_ok() {
	local path=$1 release=$2 ghc=$3 output
	[[ -x $path ]] || return 1
	output=$(timeout 30 "${hls_probe[@]}" "$path" --version 2>>"$log_file") || return 1
	[[ $output == *"version: ${release%-r*} "* && $output == *"(GHC: $ghc)"* ]]
}

hls_source_support() {
	local release=$1 ghc=$2
	local upstream=https://raw.githubusercontent.com/haskell/haskell-language-server
	# tested-with is the upstream release's explicit compiler compatibility statement.
	retry low_priority curl -q --proto '=https' --max-time 25 -fsS "$upstream/${release%-r*}/haskell-language-server.cabal" -o "$work/hls.cabal" >>"$log_file" 2>&1 || return 1
	awk -v ghc="$ghc" '
        tolower($0) ~ /^tested-with:/ { seen = in_field = 1 }
        in_field && /^[^[:blank:]]/ && tolower($0) !~ /^tested-with:/ { exit }
        in_field {
            count = split($0, parts, /[^0-9.]+/)
            for (i = 1; i <= count; i++)
                if (parts[i] == ghc) found = 1
        }
        END { exit (found ? 0 : (seen ? 2 : 1)) }
    ' "$work/hls.cabal"
}

build_hls() {
	local target=$1 ghc=$2 area="$work/build" child status=0 destination
	local -a candidates
	has_space 25 /opt "$work" || return 1
	install -d -o haskell-build -g haskell-build -m 0700 "$area" || return 1
	build_unit="update-haskell-hls-${work##*.}.service"
	log "Building HLS $target for GHC $ghc with one build job."
	systemd-run --quiet --wait --pipe --collect --unit="$build_unit" -p User=haskell-build -p Group=haskell-build -p "WorkingDirectory=$area" -p "ReadWritePaths=$area" -p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p NoNewPrivileges=yes -p UMask=0077 -p Nice=15 -p IOSchedulingPriority=7 -p CPUQuota=125% -p MemoryHigh=3500M -p MemoryMax=4G -p TasksMax=128 -p RuntimeMaxSec=3h /usr/bin/env -i "HOME=$area" "PATH=$bin:/usr/bin:/bin" LC_ALL=C "GHCUP_INSTALL_BASE_PREFIX=$area" GHCUP_SKIP_UPDATE_CHECK=1 "$bin/ghcup" --verify --url-source default --keep never compile hls --source-dist "$target" --ghc "$ghc" -j 1 --cabal-update --no-set --isolate "$area/out" >>"$log_file" 2>&1 &
	child=$!
	while kill -0 "$child" 2>/dev/null; do
		if ! has_space 12 "$area"; then
			systemctl stop "$build_unit" || :
			status=1
			break
		fi
		sleep 10
	done
	wait "$child" || status=1
	build_unit=
	((status == 0)) || return 1

	mapfile -d '' -t candidates < <(find "$area/out" -type f -name "haskell-language-server-$ghc" -print0)
	((${#candidates[@]} == 1)) || return 1
	# Copy only the expected binaries after the unprivileged service has exited.
	destination="/opt/.ghcup/local-hls/$target/$ghc"
	install -d -m 0755 "$destination" || return 1
	install -m 0755 "${candidates[0]}" "$destination/server.next" || return 1
	mapfile -d '' -t candidates < <(find "$area/out" -type f -name haskell-language-server-wrapper -print0)
	if ((${#candidates[@]} != 1)) ||
		! install -m 0755 "${candidates[0]}" "$destination/wrapper.next" ||
		! hls_server_ok "$destination/server.next" "$target" "$ghc" ||
		! check_binary hls "$destination/wrapper.next" "$target"; then
		rm -f -- "$destination/server.next" "$destination/wrapper.next"
		return 1
	fi
	mv -Tf "$destination/wrapper.next" "$destination/wrapper" &&
		mv -Tf "$destination/server.next" "$destination/server"
}

link_hls() {
	local target=$1 name=$2
	if [[ -e $bin/$name && ! -L $bin/$name ]]; then return 1; fi
	ln -sfn -- "$target" "$bin/.$name.next" &&
		mv -Tf "$bin/.$name.next" "$bin/$name"
}

restore_hls_links() {
	local entry
	for entry in "$bin"/haskell-language-server-*; do
		if [[ -L $entry ]]; then rm -f -- "$entry"; fi
	done
	for entry in "$work"/hls-links/*; do
		if [[ -L $entry ]]; then link_hls "$(readlink "$entry")" "${entry##*/}" || return 1; fi
	done
}

save_hls_links() {
	local entry
	mkdir "$work/hls-links" || return 1
	for entry in "$bin"/haskell-language-server-*; do
		if [[ -L $entry ]]; then cp -P -- "$entry" "$work/hls-links/" || return 1; fi
	done
}

select_hls() {
	local target=$1 ghc=$2 candidate=$3 local_dir=$4
	if [[ $candidate == "$local_dir/server" ]]; then
		link_hls "$candidate" "haskell-language-server-$ghc" &&
			link_hls "$local_dir/wrapper" haskell-language-server-wrapper || return 1
	else
		capture_ghcup 120 --offline set hls "$target" || return 1
	fi
	check_binary hls "$bin/haskell-language-server-wrapper" "$target" &&
		hls_server_ok "$bin/haskell-language-server-$ghc" "$target" "$ghc"
}

update_hls() {
	local target=$1 previous=$2 ghc candidate local_dir release_dir support=0
	ghc=$(binary_version ghc "$bin/ghc") || return 1
	[[ $ghc =~ $version_pattern ]] || return 1
	release_dir="/opt/.ghcup/hls/$target"
	if [[ ! -d $release_dir ]]; then
		has_space 10 /opt || return 1
		if ! retry capture_ghcup 1800 install hls "$target" --no-set; then
			log "Official HLS $target distribution could not be installed. Checking source support."
		fi
	fi
	candidate="$release_dir/bin/haskell-language-server-$ghc"
	local_dir="/opt/.ghcup/local-hls/$target/$ghc"
	if ! hls_server_ok "$candidate" "$target" "$ghc"; then
		if ! hls_server_ok "$local_dir/server" "$target" "$ghc" ||
			! check_binary hls "$local_dir/wrapper" "$target"; then
			hls_source_support "$target" "$ghc" || support=$?
			if ((support == 2)); then
				log "HLS $target has no working official binary or declared source support for GHC $ghc. Keeping the current HLS selection."
				return 2
			fi
			((support == 0)) || return 1
			build_hls "$target" "$ghc" || return 1
		fi
		candidate="$local_dir/server"
	fi
	if ((force)) || [[ $previous != "$target" ]] ||
		! check_binary hls "$bin/haskell-language-server-wrapper" "$target" ||
		! hls_server_ok "$bin/haskell-language-server-$ghc" "$target" "$ghc"; then
		save_hls_links || return 1
		if ! select_hls "$target" "$ghc" "$candidate" "$local_dir"; then
			restore_hls_links || log 'Could not restore the previous HLS launchers.'
			return 1
		fi
	fi
	log "HLS $target can run with GHC $ghc."
}

for tool in ghcup ghc cabal hls stack; do
	wants "$tool" || continue
	target=${latest[$tool]}
	previous=$(active_release "$tool") || previous=unavailable
	log "$tool before: ${previous:-unavailable}; stable latest: $target."
	if [[ $mode != update ]]; then
		if [[ $mode == dry-run ]]; then
			if [[ $previous != "$target" ]]; then
				log "Would install, verify, and select $tool $target."
			elif [[ $tool == hls ]]; then
				log 'Would check the exact GHC/HLS pairing and use source only if supported.'
			else
				log "Would keep $tool $target selected."
			fi
		fi
		if [[ $tool == hls ]]; then
			current_ghc=$(binary_version ghc "$bin/ghc") || current_ghc=unavailable
			if ! hls_server_ok "$bin/haskell-language-server-$current_ghc" "$target" "$current_ghc"; then
				log "No verified HLS $target executable for the currently active GHC $current_ghc."
			fi
		fi
		continue
	fi
	started=$SECONDS
	outcome=0
	case "$tool" in
	ghcup)
		if [[ $previous != "$target" ]] || ((force)); then
			upgrade_ghcup "$target" || outcome=1
		fi
		;;
	hls) update_hls "$target" "$previous" || outcome=$? ;;
	*)
		if [[ $previous != "$target" ]] || ((force)) ||
			! check_binary "$tool" "$bin/$tool" "$target"; then
			install_tool "$tool" "$target" "$previous" || outcome=1
		fi
		;;
	esac
	if [[ $tool == ghc ]] && ((outcome == 0)); then
		publish_ghc_commands "$target" || outcome=1
	fi
	case "$outcome" in
	0) ;;
	2) if ((result == 0)); then result=2; fi ;;
	*)
		result=1
		log "Failed to verify or update $tool. Continuing with other components."
		;;
	esac
	log "$tool after: $(active_release "$tool" || printf unavailable) ($((SECONDS - started))s)."
done
finish "$result"
