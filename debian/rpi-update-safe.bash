#!/bin/bash

set -euo pipefail

# Safely update Raspberry Pi 5 firmware and repair the selected boot files.
#
# Usage: rpi-update-safe [--repair-only] [rpi-update arguments...]
#
# Requires root, the official rpi-update utility, device-tree-compiler,
# dracut, and the standard Debian boot/module tools. The updater is invoked
# with rebooting disabled. The script backs up files it replaces but does
# not create a complete rollback of changes made by rpi-update.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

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
export LC_ALL=C
PERL_CMD="${PERL_CMD:-perl}"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
BOOTARGS_HELPER="${BOOTARGS_HELPER:-}"
if [ -z "$BOOTARGS_HELPER" ]; then
	BOOTARGS_HELPER="${SCRIPT_DIR}/bootargs.pl"
	[ -f "$BOOTARGS_HELPER" ] || BOOTARGS_HELPER="${SCRIPT_DIR}/bootargs"
fi

readonly RPI_UPDATE=/usr/bin/rpi-update
readonly BOOT_DIR=/boot/firmware
readonly DTB=${BOOT_DIR}/bcm2712-rpi-5-b.dtb
readonly KERNEL_IMAGE=${BOOT_DIR}/kernel_2712.img
readonly LOCK_FILE=/run/rpi-update-safe.lock

WORK_DIRS=()
NEW_WORK_DIR=
LAST_BACKUP=

log() {
	printf '%s [INFO] rpi-update-safe: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

error() {
	printf '%s [ERROR] rpi-update-safe: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

die() {
	error "$*"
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

# Re-exec through sudo when the script was not started as root. SCRIPT_ARGS
# keeps the original command line across the privilege boundary.
ROOT_ENV_VARS=(PERL_CMD BOOTARGS_HELPER)

require_root() {
	if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
		return 0
	fi
	if ! command -v sudo >/dev/null 2>&1; then
		error "Root privileges are required and sudo was not found."
		exit 1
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
		exec sudo -n -- env "${env_args[@]}" "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
	fi
	exec sudo -n -- "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
}

cleanup() {
	local work
	for work in "${WORK_DIRS[@]}"; do
		# Remove only temporary directories created under the mounted boot tree.
		case "$work" in
		"${BOOT_DIR}"/.rpi-update-safe.*)
			if [[ -d $work && ! -L $work ]]; then
				rm -rf -- "$work"
			fi
			;;
		esac
	done
}

new_boot_work_dir() {
	NEW_WORK_DIR=$(mktemp -d -- "${BOOT_DIR}/.rpi-update-safe.XXXXXX") ||
		die "cannot create a work directory under ${BOOT_DIR}"
	WORK_DIRS+=("$NEW_WORK_DIR")
}

create_backup() {
	local source=$1
	local timestamp=$2
	local backup
	backup=$(mktemp -- "${source}.bak.${timestamp}.XXXXXX") ||
		die "cannot reserve a backup path for ${source}"
	# Keep a unique, metadata-preserving copy beside the file being replaced.
	if ! cp -a -- "$source" "$backup" || ! cmp -s -- "$source" "$backup"; then
		rm -f -- "$backup"
		die "backup verification failed for ${source}"
	fi
	LAST_BACKUP=$backup
	log "backup created: ${backup}"
}

normalize_bootargs() {
	# Compare argument tokens without treating whitespace formatting as a change.
	# An optional token is omitted so a repaired value can be checked against
	# the original after the requested removal.
	printf '%s\n' "$1" |
		"$PERL_CMD" "$BOOTARGS_HELPER" normalize "${2:-}"
}

contains_memory_cgroup_arg() {
	[[ $1 =~ (^|[[:space:]])cgroup_disable=memory([[:space:]]|$) ]]
}

check_platform() {
	local model
	# Refuse to update a stale /boot directory or a non-Pi-5 installation.
	[[ -d $BOOT_DIR && ! -L $BOOT_DIR ]] || die "invalid boot directory: ${BOOT_DIR}"
	[[ -r /proc/device-tree/model ]] || die 'cannot identify the Raspberry Pi model'
	IFS= read -r -d '' model </proc/device-tree/model || [[ -n $model ]] || die 'empty Raspberry Pi model'
	[[ $model == *'Raspberry Pi 5'* ]] || die "unsupported device model: ${model:-unknown}"
	require_cmd mountpoint
	mountpoint -q -- "$BOOT_DIR" || die "${BOOT_DIR} is not a mounted boot filesystem"
	[[ -f $DTB && ! -L $DTB && -s $DTB ]] || die "missing or invalid selected DTB: ${DTB}"
}

repair_dtb() {
	local work dts new before after before_rest after_rest timestamp
	new_boot_work_dir
	work=$NEW_WORK_DIR
	dts=${work}/original.dts
	new=${work}/new.dtb

	dtc -q -I dtb -O dts -o "$dts" "$DTB" || die "cannot decompile ${DTB}"
	before=$(sed -n 's/^[[:space:]]*bootargs[[:space:]]*=[[:space:]]*"\(.*\)";[[:space:]]*$/\1/p' "$dts")
	[[ -n $before ]] || die "no bootargs property found in ${DTB}"

	if ! contains_memory_cgroup_arg "$before"; then
		log "cgroup_disable=memory is already absent from ${DTB}"
		return 0
	fi

	# Remove only a complete boot argument token from bootargs properties.
	# Compare the ordered boot argument tokens after rebuilding. This check
	# covers the bootargs property alone.
	"$PERL_CMD" "$BOOTARGS_HELPER" remove-token "$dts" ||
		die 'cannot remove cgroup_disable=memory from the DTB source'
	dtc -q -I dts -O dtb -o "$new" "$dts" || die 'cannot compile the repaired DTB'
	after=$(dtc -q -I dtb -O dts "$new" | sed -n 's/^[[:space:]]*bootargs[[:space:]]*=[[:space:]]*"\(.*\)";[[:space:]]*$/\1/p')
	[[ -n $after ]] || die 'the repaired DTB has no bootargs property'
	if contains_memory_cgroup_arg "$after"; then
		die 'the repaired DTB still contains cgroup_disable=memory'
	fi
	# The expected result is the original bootargs without the removed token.
	before_rest=$(normalize_bootargs "$before" 'cgroup_disable=memory')
	after_rest=$(normalize_bootargs "$after")
	[[ $after_rest == "$before_rest" ]] ||
		die 'bootargs changed beyond removal of cgroup_disable=memory'

	chmod --reference="$DTB" "$new" || die 'cannot preserve DTB permissions'
	chown --reference="$DTB" "$new" || die 'cannot preserve DTB ownership'
	timestamp=$(date '+%Y%m%d-%H%M%S')
	create_backup "$DTB" "$timestamp"
	# The staged DTB is on the same filesystem, so rename replaces it atomically.
	mv -fT -- "$new" "$DTB" || die "cannot atomically replace ${DTB}"
	sync
	log "patched ${DTB}"
}

stage_initramfs() {
	local kernel_image=$1
	local destination=$2
	local generated=$3
	local kver magic
	local -a reader=(cat)
	[[ -f $kernel_image && ! -L $kernel_image && -s $kernel_image ]] ||
		die "missing or invalid installed kernel image: ${kernel_image}"
	magic=$(od -An -N2 -tx1 -- "$kernel_image") || die "cannot read kernel image: ${kernel_image}"
	if [[ ${magic//[[:space:]]/} == 1f8b ]]; then
		reader=(gzip -dc)
	fi
	kver=$("${reader[@]}" -- "$kernel_image" | strings -a | sed -n 's/^Linux version \([^ ]*\).*/\1/p' | sed -n '1p') ||
		die "cannot read kernel image: ${kernel_image}"
	[[ $kver =~ ^[0-9]+\.[0-9]+\.[0-9]+[-+._[:alnum:]]*$ ]] ||
		die "cannot identify KVER from ${kernel_image}"
	[[ -d /lib/modules/$kver && ! -L /lib/modules/$kver ]] || die "missing modules directory for ${kver}"

	# Refresh module dependency metadata before building the matching initramfs.
	depmod -a "$kver" || die "depmod failed for ${kver}"
	[[ -f /lib/modules/$kver/modules.dep && -s /lib/modules/$kver/modules.dep ]] ||
		die "depmod did not create modules.dep for ${kver}"

	dracut --force --kver "$kver" "$generated" || die "dracut failed for ${kver}"
	[[ -f $generated && -s $generated ]] || die 'dracut produced an empty or invalid initramfs'
	# Inspect the archived module paths, not just the recorded dracut arguments.
	if ! lsinitrd "$generated" | awk -v expected="$kver" '
		$1 ~ /^[-dl]/ {
			path = $0
			sub(/ -> .*/, "", path)
			sub(/^.*[[:space:]](\.\/)?/, "", path)
			if (path !~ /^(usr\/)?lib\/modules\/[^/]+/) next
			sub(/^(usr\/)?lib\/modules\//, "", path)
			split(path, parts, "/")
			if (parts[1] != expected) mismatch = 1
			if ($1 ~ /^-/ && path ~ /\.ko(\.[[:alnum:]]+)?$/) found = 1
		}
		END { exit (mismatch || !found) }
	'; then
		die "generated initramfs does not contain matching modules for ${kver}"
	fi

	[[ ! -L $destination ]] || die "${destination} must not be a symlink"
	if [[ -e $destination ]]; then
		[[ -f $destination ]] || die "existing initramfs is not a regular file: ${destination}"
		chmod --reference="$destination" "$generated" ||
			die 'cannot preserve initramfs permissions'
		chown --reference="$destination" "$generated" ||
			die 'cannot preserve initramfs ownership'
	else
		chmod 0644 "$generated" || die 'cannot set initramfs permissions'
	fi
	log "validated ${destination##*/} for ${kver}"
}

regenerate_initramfs() {
	local work timestamp target previous
	local -A backups=()
	local -a installed=()
	local -a targets=(initramfs_2712)
	new_boot_work_dir
	work=$NEW_WORK_DIR
	stage_initramfs "$KERNEL_IMAGE" "${BOOT_DIR}/initramfs_2712" "${work}/initramfs_2712"
	if [[ -e ${BOOT_DIR}/kernel8.img || -L ${BOOT_DIR}/kernel8.img ]]; then
		stage_initramfs "${BOOT_DIR}/kernel8.img" "${BOOT_DIR}/initramfs8" "${work}/initramfs8"
		targets+=(initramfs8)
	fi

	# Validate every image and back up all destinations before replacing any of them.
	timestamp=$(date '+%Y%m%d-%H%M%S')
	for target in "${targets[@]}"; do
		if [[ -e ${BOOT_DIR}/$target ]]; then
			create_backup "${BOOT_DIR}/$target" "$timestamp"
			backups[$target]=$LAST_BACKUP
		fi
	done
	for target in "${targets[@]}"; do
		if ! mv -fT -- "${work}/$target" "${BOOT_DIR}/$target"; then
			for previous in "${installed[@]}"; do
				if [[ -n ${backups[$previous]:-} ]]; then
					if ! cp -a -- "${backups[$previous]}" "${work}/$previous" ||
						! mv -fT -- "${work}/$previous" "${BOOT_DIR}/$previous"; then
						die "rollback failed for ${previous}; restore ${backups[$previous]}"
					fi
				else
					rm -- "${BOOT_DIR}/$previous" || die "rollback failed for ${previous}"
				fi
			done
			die "cannot atomically install ${target}"
		fi
		installed+=("$target")
		log "installed ${BOOT_DIR}/${target}"
	done
	sync
}

usage() {
	cat <<'EOF'
Usage: rpi-update-safe [--repair-only] [rpi-update arguments...]

Run the official Raspberry Pi updater with rebooting disabled, then remove
the cgroup_disable=memory boot argument from the Raspberry Pi 5 DTB and
regenerate the initramfs for each installed Pi boot image. The script requires
a Pi 5 with /boot/firmware mounted. Firmware updates skip upstream warning
prompts. Use root’s crontab for unattended runs. Non-root runs require sudo
authorization without a password prompt.

Options:
  --repair-only  Skip rpi-update and repair the current DTB only.
  -h, --help     Show this help and exit.
EOF
}

main() {
	local repair_only=0 command_name
	if [[ ${1:-} == -h || ${1:-} == --help ]]; then
		usage
		return 0
	fi
	if [[ ${1:-} == --repair-only ]]; then
		[[ $# -eq 1 ]] || die '--repair-only does not accept additional arguments'
		repair_only=1
	fi

	require_root
	check_platform
	for command_name in date mountpoint tr dtc perl sed cp cmp mktemp rm mv sync \
		flock; do
		require_cmd "$command_name"
	done
	if ((repair_only == 0)); then
		for command_name in awk cat od gzip strings dracut lsinitrd depmod; do
			require_cmd "$command_name"
		done
		require_cmd "$RPI_UPDATE"
	fi
	[[ -f $BOOTARGS_HELPER ]] ||
		die "missing bootargs helper: ${BOOTARGS_HELPER}"
	[[ ! -L $LOCK_FILE ]] || die "lock path must not be a symlink: ${LOCK_FILE}"

	# Serialize updates so concurrent runs cannot replace the same boot files.
	exec 9>"$LOCK_FILE"
	flock -n 9 || die 'another rpi-update-safe process is already running'

	if [[ $repair_only -eq 0 ]]; then
		SKIP_WARNING=1 RPI_REBOOT=0 "$RPI_UPDATE" "$@" </dev/null
		check_platform
	fi

	repair_dtb
	if [[ $repair_only -eq 0 ]]; then
		regenerate_initramfs
	fi
}

trap cleanup EXIT
main "$@"
