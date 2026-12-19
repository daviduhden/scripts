#!/bin/sh
#
# Install, uninstall, format, and help operations for the repository Makefile.
# The Makefile passes its declarative lists and paths through the environment;
# this helper owns the loops and error handling.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

set -eu

INFO=${INFO:-==>}
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$ROOT"

log() {
	printf '%s %s\n' "$INFO" "$*"
}

die() {
	printf '%s ERROR: %s\n' "$INFO" "$*" >&2
	exit 1
}

strip_extension() {
	name=${1##*/}
	name=${name%.bash}
	name=${name%.ksh}
	name=${name%.sh}
	name=${name%.pl}
	name=${name%.py}
	printf '%s\n' "$name"
}

managed_signature() {
	if [ -L "$1" ]; then
		target=$(readlink "$1") || return 1
		printf 'link %s\n' "$target"
	elif [ -f "$1" ]; then
		cksum <"$1"
	else
		return 1
	fi
}

check_command_destination() {
	if [ -d "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ] && [ ! -L "$1" ]; }; then
		die "unexpected destination type: $1"
	fi
}

# A rename can finish before the shell handles a signal. Inspect the
# staged names to distinguish an unpublished program from a committed pair.
finish_entry() {
	status=$?
	trap - 0
	trap '' HUP INT TERM
	if [ "$publishing" = yes ] && [ -f "$stage/record" ]; then
		if [ ! -e "$stage/program" ] && [ ! -L "$stage/program" ]; then
			if [ -f "$stage/previous" ] || [ -L "$stage/previous" ]; then
				mv -f "$stage/previous" "$file" || die "cannot restore $file; inspect $stage"
			else
				rm -f "$file" || die "cannot remove $file; inspect $stage"
			fi
		fi
		if [ -f "$stage/owner" ]; then
			mv -f "$stage/owner" "$previous_record" || die "cannot restore $previous_record; inspect $stage"
		fi
		printf '%s Rolled back %s. Earlier publications remain installed.\n' "$INFO" "$file" >&2
	fi
	rm -f "$stage/program" "$stage/record" "$stage/previous" "$stage/owner"
	rmdir "$stage"
	exit "$status"
}

# The record path identifies the installation family. Its contents capture
# the link target or a portable checksum and byte count for drift detection.
managed_entry() (
	phase=$1
	mode=$2
	source=$3
	destination=$4
	name=$5
	file="$destination/$name"
	if [ "$mode" != link ] && [ ! -f "$source" ]; then
		die "missing installation source: $source"
	fi
	records="$destination/.scripts-install"
	record="$records/$install_family/$name"

	if [ -L "$records" ] || [ -L "$records/$install_family" ]; then
		die "invalid install records directory: $records"
	fi
	check_command_destination "$file"
	if [ "$mode" = 0644 ] && [ "$install_family" = secureblue ] && { [ -e "$file" ] || [ -L "$file" ]; }; then
		actual=$(managed_signature "$file") || die "invalid service unit: $file"
		if [ -L "$file" ] || [ -L "$record" ] || [ ! -f "$record" ] || [ "$(cat "$record")" != "$actual" ]; then
			if [ "${ADOPT_LEGACY:-0}" != 1 ] || [ -L "$file" ] || [ -e "$record" ] || ! cmp -s "$source" "$file"; then
				die "destination is unmanaged or modified: $file"
			fi
		fi
	fi
	if [ -L "$record" ] || { [ -e "$record" ] && [ ! -f "$record" ]; }; then
		die "invalid install record: $record"
	fi
	previous_record=
	for other_record in "$records"/*/"$name"; do
		[ "$other_record" != "$record" ] || continue
		if [ -e "$other_record" ] || [ -L "$other_record" ]; then
			if [ -L "${other_record%/*}" ] || [ -L "$other_record" ] ||
				[ ! -f "$other_record" ] || [ -n "$previous_record" ]; then
				die "invalid previous install record: $other_record"
			fi
			previous_record=$other_record
		fi
	done
	[ "$phase" = publish ] || return 0

	mkdir -p "$records/$install_family" || die "cannot create records for $file"
	stage=$(mktemp -d "$destination/.scripts-stage.XXXXXXXX")
	publishing=no
	trap finish_entry 0
	trap 'exit 1' HUP INT TERM
	log "Installing $source -> $file"
	if [ "$mode" = link ]; then
		ln -s "$source" "$stage/program" || die "cannot prepare link $file"
	else
		install -m "$mode" "$source" "$stage/program" || die "cannot prepare $source"
	fi
	managed_signature "$stage/program" >"$stage/record"
	if [ -L "$file" ]; then
		cp -P "$file" "$stage/previous" || die "cannot prepare rollback for $file"
	elif [ -f "$file" ]; then
		ln "$file" "$stage/previous" || die "cannot prepare rollback for $file"
	fi
	publishing=yes
	if [ -n "$previous_record" ]; then
		mv "$previous_record" "$stage/owner" || die "cannot transfer $previous_record"
	fi
	mv -f "$stage/program" "$file" || die "cannot publish $file"
	mv -f "$stage/record" "$record" || die "cannot record $file"
)

install_list() {
	# The list is a whitespace-separated Make variable.
	# shellcheck disable=SC2086
	for source in $2; do
		command_dir=$3
		if [ "$install_family:$source" = debian:debian/update-haskell.bash ]; then
			command_dir=$platform_extra
		fi
		managed_entry "$1" 0755 "$source" "$command_dir" "$(strip_extension "$source")"
	done
}

remove_managed_entries() (
	destination=$1
	records="$destination/.scripts-install"
	family_dir="$records/$install_family"
	if [ -L "$records" ] || [ -L "$family_dir" ]; then
		die "invalid install records directory: $records"
	fi
	[ -d "$family_dir" ] || return 0
	status=0
	for record in "$family_dir"/*; do
		[ -e "$record" ] || [ -L "$record" ] || continue
		file="$destination/${record##*/}"
		actual=
		if [ -e "$file" ] || [ -L "$file" ]; then
			actual=$(managed_signature "$file") || actual=invalid
		fi
		if [ -L "$record" ] || [ ! -f "$record" ] ||
			{ [ -n "$actual" ] && [ "$actual" != "$(cat "$record")" ]; }; then
			printf '%s Preserving modified or unrecognized entry: %s\n' "$INFO" "$file" >&2
			status=1
			continue
		fi
		rm -f -- "$file" "$record" || status=1
	done
	rmdir "$family_dir" "$records" 2>/dev/null || true
	exit "$status"
)

install_wrapper_links() {
	for link in sudo visudo sudoedit; do
		managed_entry "$1" link sudo-wrapper "$DESTBIN" "$link"
	done
}

with_install_lock() (
	destination=$1
	operation=$2
	shift 2
	if [ ! -d "$destination" ]; then
		if [ "$operation" = remove ]; then
			"$@"
			return
		fi
		mkdir -p "$destination" || die "cannot create $destination"
	fi
	for pending in "$destination"/.scripts-stage.*; do
		[ ! -e "$pending" ] && [ ! -L "$pending" ] ||
			die "unfinished installation; inspect $pending before retrying"
	done
	lock_directory="$destination/.scripts-install.lock"
	mkdir "$lock_directory" ||
		die "cannot acquire install lock: $lock_directory"
	trap 'rmdir "$lock_directory"' 0
	trap 'exit 1' HUP INT TERM
	"$@"
)

with_platform_install_locks() {
	operation=$1
	family=$2
	shift 2
	# Keep the bin lock first when a platform also installs into a second directory.
	if [ -n "${platform_extra:-}" ] && [ "$DESTBIN" != "$platform_extra" ]; then
		with_install_lock "$DESTBIN" "$operation" \
			with_install_lock "$platform_extra" "$operation" "$@" "$family"
	else
		with_install_lock "$DESTBIN" "$operation" "$@" "$family"
	fi
}

install_platform() {
	install_family=$1
	# Preflight every entry under the same locks before publishing any of
	# them. Publication can still fail after earlier entries have landed.
	for phase in check publish; do
		install_list "$phase" "$platform_list" "$DESTBIN"
		if [ "$install_family" = secureblue ]; then
			for unit in secureblue/systemd/*.service; do
				[ -f "$unit" ] || continue
				managed_entry "$phase" 0644 "$unit" \
					"$DEST_SYSTEMD_USER" "${unit##*/}"
			done
		fi
		if [ "$install_family" != debian ]; then
			case " $platform_list " in
			*"/sudo-wrapper."*) install_wrapper_links "$phase" ;;
			esac
		fi
	done
	log "$install_family helpers installed"
}

shell_entries() {
	install_family=shell
	if [ "$1" = remove ]; then
		remove_managed_entries "$BASH_CONF_DST_DIR"
		return
	fi
	for phase in check publish; do
		# shellcheck disable=SC2086
		for source in ${BASH_CONF_FILES:?}; do
			managed_entry "$phase" 0644 "$source" "$BASH_CONF_DST_DIR" "${source##*/}"
		done
	done
}

restore_shell_dir() {
	status=$?
	trap - 0
	chattr +i "$BASH_CONF_DST_DIR" || status=1
	exit "$status"
}

manage_shell() (
	: "${BASH_CONF_DST_DIR:?}"
	if [ -n "${DESTDIR:-}" ]; then
		case "/$BASH_CONF_DST_DIR/" in
		*/../*) die 'invalid staging path' ;;
		esac
		BASH_CONF_DST_DIR="$DESTDIR/${BASH_CONF_DST_DIR#/}"
		parent=$BASH_CONF_DST_DIR
		while [ "$parent" != "$DESTDIR" ] && [ -n "$parent" ]; do
			[ ! -L "$parent" ] || die "symlink in staging path: $parent"
			parent=${parent%/*}
		done
		[ "$1" != unlock ] || return 0
	else
		command -v chattr >/dev/null 2>&1 || die 'chattr not found'
		if [ "$1" = remove ] && [ ! -d "$BASH_CONF_DST_DIR" ]; then return 0; fi
		mkdir -p "$BASH_CONF_DST_DIR"
		if [ "$1" != unlock ]; then
			trap restore_shell_dir 0
			trap 'exit 1' HUP INT TERM
		fi
		chattr -i "$BASH_CONF_DST_DIR"
		[ "$1" != unlock ] || return 0
	fi
	with_install_lock "$BASH_CONF_DST_DIR" "$1" shell_entries "$1"
)

install_perl() {
	install_family=perl
	programs=$(grep -Ev '^[[:space:]]*(#|$)' "$PERL_PROGRAMS_MANIFEST") ||
		die "cannot read $PERL_PROGRAMS_MANIFEST"
	for phase in check publish; do
		# shellcheck disable=SC2086
		for program in $programs; do
			output=${program%.pl}
			managed_entry "$phase" 0755 "perl/$program" "$DESTBIN" "$output"
			managed_entry "$phase" 0644 VERSION "$DESTBIN" "$output.version"
		done
	done
	log 'Perl helpers installed'
}

is_managed_tests_format_profile() {
	[ -f "$1" ] && [ ! -L "$1" ] &&
		[ "$(sed -n '1p' "$1")" = '# Managed by make install-tests-format.' ]
}

install_tests_format_profile() (
	[ -n "$TESTS_FORMAT_PROFILE_DIR" ] || exit 0
	profile_dir=$DESTDIR/${TESTS_FORMAT_PROFILE_DIR#/}
	profile=$profile_dir/scripts-tests-format.sh
	mkdir -p "$profile_dir" || die "cannot create $profile_dir"
	if [ -e "$profile" ] || [ -L "$profile" ]; then
		is_managed_tests_format_profile "$profile" ||
			die "refusing to replace an unmanaged profile: $profile"
	fi
	umask 077
	tmp_profile=$(mktemp "$profile_dir/.scripts-tests-format.XXXXXX") ||
		die "cannot create a temporary profile in $profile_dir"
	trap 'rm -f -- "$tmp_profile"' 0
	trap 'exit 1' HUP INT TERM
	quoted_dir=$(printf '%s\n' "$TESTS_FORMAT_DIR" | sed "s/'/'\\\\''/g")
	cat >"$tmp_profile" <<EOF
# Managed by make install-tests-format.
case ":\${PATH-}:" in
	*:'$quoted_dir':*) ;;
	*) export PATH="\${PATH:+\$PATH:}"'$quoted_dir' ;;
esac
EOF
	install_family=tests-format-profile
	managed_entry publish 0644 "$tmp_profile" "$profile_dir" scripts-tests-format.sh
	log "Installed PATH configuration in $profile"
)

install_tests_format() {
	if [ "${TESTS_FORMAT_LINKS:-0}" = "1" ]; then
		case "$TESTS_FORMAT_DIR" in
		/*) ;;
		*) die 'TESTS_FORMAT_DIR must be absolute for compatibility links' ;;
		esac
	fi
	if [ -n "$TESTS_FORMAT_PROFILE_DIR" ]; then
		case "$TESTS_FORMAT_DIR" in
		*:*) die 'TESTS_FORMAT_DIR cannot contain a colon when added to PATH' ;;
		/*) ;;
		*) die 'TESTS_FORMAT_DIR must be absolute when added to PATH' ;;
		esac
	fi
	install_family=tests-format
	for phase in check publish; do
		for name in clang-format-all clang-tidy-all fourmolu-all; do
			case "$name" in
			fourmolu-all) yaml=$name ;;
			*) yaml=${name%-all} ;;
			esac
			managed_entry "$phase" 0644 "tests-format/$yaml.yaml" "$DEST_TESTS_FORMAT/config" "$name"
		done
		install_list "$phase" "${TESTS_FORMAT_SCRIPTS:?}" "$DEST_TESTS_FORMAT"
	done
	# shellcheck disable=SC2086
	for source in ${TESTS_FORMAT_SCRIPTS:?}; do
		name=$(strip_extension "$source")
		if [ "${TESTS_FORMAT_LINKS:-0}" = "1" ]; then
			install -d "$DESTBIN" || die "cannot create $DESTBIN"
			if [ -L "$DESTBIN/$name" ] &&
				[ "$(readlink "$DESTBIN/$name")" = "$TESTS_FORMAT_DIR/$name" ]; then
				continue
			fi
			check_command_destination "$DESTBIN/$name"
			(
				stage=$(mktemp -d "$DESTBIN/.scripts-stage.XXXXXXXX")
				trap 'rm -f "$stage/link"; rmdir "$stage"' 0
				ln -s "$TESTS_FORMAT_DIR/$name" "$stage/link" &&
					mv -f "$stage/link" "$DESTBIN/$name"
			) || die "cannot publish compatibility link $name"
		fi
	done
	install_tests_format_profile
	log "Tests/Format helpers installed in $DEST_TESTS_FORMAT"
}

uninstall_platform() {
	install_family=$1
	status=0
	remove_managed_entries "$DESTBIN" || status=1
	if [ -n "${platform_extra:-}" ] && [ "$DESTBIN" != "$platform_extra" ]; then
		remove_managed_entries "$platform_extra" || status=1
	fi
	[ "$status" -eq 0 ] || return "$status"
	log "$install_family helpers removed"
}

uninstall_tests_format() {
	install_family=tests-format
	status=0
	remove_managed_entries "$DEST_TESTS_FORMAT" || status=1
	remove_managed_entries "$DEST_TESTS_FORMAT/config" || status=1
	# shellcheck disable=SC2086
	for source in ${TESTS_FORMAT_SCRIPTS:?}; do
		name=$(strip_extension "$source")
		if [ "${TESTS_FORMAT_LINKS:-0}" = "1" ] &&
			[ -L "$DESTBIN/$name" ] &&
			[ "$(readlink "$DESTBIN/$name")" = "$TESTS_FORMAT_DIR/$name" ]; then
			rm -f -- "$DESTBIN/$name"
		fi
	done
	rmdir "$DEST_TESTS_FORMAT/config" 2>/dev/null || true
	if [ -n "$TESTS_FORMAT_PROFILE_DIR" ]; then
		install_family=tests-format-profile
		remove_managed_entries "$DESTDIR/${TESTS_FORMAT_PROFILE_DIR#/}" || status=1
	fi
	return "$status"
}

format_sources() {
	status=0
	for validator in python shell perl make; do
		/bin/sh "tests-format/validate-$validator.sh" --format . || status=1
	done
	exit "$status"
}

show_help() {
	cat <<EOF
Usage: make [target]

Targets:
  all                      Install the OS-independent runtime helper (Perl only)
  install-debian           Install Debian helpers into ${DESTBIN} and update-haskell into ${DESTSBIN}
  install-openbsd          Install OpenBSD helper scripts into ${DESTBIN}
  install-secureblue       Install SecureBlue helpers into ${DESTBIN} and units into ${DEST_SYSTEMD_USER}
  install-shell            Install SecureBlue Bash shell helpers
  install-shell-bash       Install Bash helpers into ${DESTDIR}${BASH_CONF_DST_DIR}
  install-shell-openbsd    Guidance for installing shell helpers on OpenBSD
  install-perl             Install perl helper scripts into ${DESTBIN}
  install-tests-format     Install developer validators/formatters into ${DEST_TESTS_FORMAT}
  uninstall-debian         Remove managed Debian helpers from bin and sbin
  uninstall-openbsd        Remove OpenBSD helpers and wrapper links
  uninstall-secureblue     Remove SecureBlue helpers and user units
  uninstall-perl           Remove Perl helpers
  uninstall-tests-format   Remove developer validators/formatters
  uninstall-shell          Remove installed shell helpers
  check                    Run validation without formatting or caches
  format                   Apply formatters (reports drift as failure)
  test                     Run checks and isolated regression tests
  test-validate            Run only read-only validators
  test-manpages            Run mandoc lint when mandoc is installed
  test-python              Run cache-free Python validation with Ruff
  test-regression          Run only the regression tests
  test-storage             Run disposable SQLite and PostgreSQL integration checks
  test-tooling             Run validator/installer temporary-tree regressions
  test-delivery            Run delivery/release transaction regressions
  test-agent-knowledge     Run the agent-knowledge validator contract tests
  fix-permissions          Correct file modes from file(1) content
  check-permissions        Report wrong file modes (read-only, rc != 0)
  check-agent-knowledge    Enforce agent/skills synchronization for repository changes
  clean                    No-op clean target
  help                     Show this help

Variables: PREFIX=${PREFIX} DESTDIR=${DESTDIR} BINDIR=${BINDIR} SBINDIR=${SBINDIR} SYSTEMD_USER_UNIT_DIR=${SYSTEMD_USER_UNIT_DIR} TESTS_FORMAT_DIR=${TESTS_FORMAT_DIR} TESTS_FORMAT_LINKS=${TESTS_FORMAT_LINKS}
           TESTS_FORMAT_PROFILE_DIR=${TESTS_FORMAT_PROFILE_DIR} (empty disables PATH integration)
EOF
}

debian_admin_destination() {
	platform_list=${DEBIAN_SCRIPTS:?}
	case " $platform_list " in
	*" debian/update-haskell.bash "*) platform_extra=${DESTSBIN:?} ;;
	esac
}

platform_extra=
command=${1:-}
shift || true
case "$command" in
install-debian)
	debian_admin_destination
	with_platform_install_locks install debian install_platform
	;;
install-openbsd)
	platform_list=${OPENBSD_SCRIPTS:?}
	with_platform_install_locks install openbsd install_platform
	;;
install-secureblue)
	platform_list=${SECUREBLUE_SCRIPTS:?}
	platform_extra=$DEST_SYSTEMD_USER
	with_platform_install_locks install secureblue install_platform
	;;
install-shell-bash-unlock) manage_shell unlock ;;
install-shell-bash-copy) manage_shell install ;;
install-shell-bash) manage_shell install ;;
install-shell) log 'Shell helpers installed' ;;
install-shell-openbsd)
	log 'OpenBSD does not support chattr immutable flags like Linux.'
	log 'Copy shell/aliases.bash manually to your preferred shell profile location.'
	;;
install-perl) with_install_lock "$DESTBIN" install install_perl ;;
install-tests-format) with_install_lock "$DEST_TESTS_FORMAT" install install_tests_format ;;
uninstall-debian)
	debian_admin_destination
	with_platform_install_locks remove debian uninstall_platform
	;;
uninstall-openbsd) with_platform_install_locks remove openbsd uninstall_platform ;;
uninstall-secureblue)
	platform_extra=$DEST_SYSTEMD_USER
	with_platform_install_locks remove secureblue uninstall_platform
	;;
uninstall-shell) manage_shell remove ;;
uninstall-perl) with_platform_install_locks remove perl uninstall_platform ;;
uninstall-tests-format) with_install_lock "$DEST_TESTS_FORMAT" remove uninstall_tests_format ;;
format) format_sources ;;
help) show_help ;;
*)
	die "unknown operation: ${command:-<none>}"
	;;
esac
