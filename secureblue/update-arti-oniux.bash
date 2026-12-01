#!/bin/bash
set -euo pipefail

# SecureBlue Arti and oniux install/update helper.
#
# Installs or updates the Rust-based Tor client (arti) and the oniux wrapper:
#   - Ensures Rust/cargo exist, using an existing toolchain, Homebrew rust, or
#     the rustup installer as a last resort.
#   - Resolves the newest release tag from the Tor Project GitLab with
#     git ls-remote and runs `cargo install --locked` from that tagged source.
#   - Copies the resulting binaries from CARGO_HOME/bin into /usr/local/bin,
#     using run0 for the privileged install.
#   - Runs Cargo through with-standard-malloc so hardened_malloc does not break
#     rustc or build scripts.
#
# Network trust is Git/HTTPS only: cargo builds tagged upstream commits and no
# separate tag signature is verified. The rustup fallback downloads a pinned
# native installer and checks its published SHA-256 over HTTPS. This is an
# integrity check, not an independent signature. Temporaries use the EXIT trap.
#
# OpenSSL handling: Homebrew's keg-only openssl@4/openssl is preferred and
# patched into the binary's rpath with patchelf because cargo does not emit an
# rpath. Without Homebrew, the system OpenSSL is used (already in the loader's
# default path), and patchelf is layered with rpm-ostree if needed. Binaries
# linked against a Homebrew OpenSSL depend on that prefix remaining present.
#
# oniux setup disables unconfined user namespaces through ujust; failure to do
# so is ignored.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

REPO_ARTI="https://gitlab.torproject.org/tpo/core/arti.git"
REPO_ONIUX="https://gitlab.torproject.org/tpo/core/oniux.git"

CARGO_BIN_DIR="${CARGO_HOME:-$HOME/.cargo}/bin"
# ROOT_CMD is empty when already root; TMP_FILES holds temporary downloads
# removed by the EXIT trap.
ROOT_CMD=""
TMP_FILES=()

log() {
	printf '%s [INFO]  %s\n' \
		"$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}
warn() {
	printf '%s [WARN]  %s\n' \
		"$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}
error() {
	printf '%s [ERROR] %s\n' \
		"$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

cleanup_tmp_files() {
	local file
	for file in "${TMP_FILES[@]}"; do
		[[ -n $file && -f $file ]] && rm -f -- "$file"
	done
}

trap cleanup_tmp_files EXIT

runtime_script=$(readlink -f -- "${BASH_SOURCE[0]:-$0}")
require_cmd() {
	command -v "$1" >/dev/null 2>&1 && return 0
	local helper="${runtime_script%/*}/ensure-runtime-command" dir
	if [[ ! -f $helper ]]; then helper="${runtime_script%/*}/../scripts/ensure-runtime-command.bash"; fi
	dir=$(/bin/bash "$helper" secureblue "$1") || return 1
	if ! command -v "$1" >/dev/null 2>&1; then export PATH="$dir:$PATH"; fi
	command -v "$1" >/dev/null
}

detect_root_cmd() {
	if [ "${EUID:-$(id -u)}" -eq 0 ]; then
		ROOT_CMD=""
		log "Running as root; no elevation helper" \
			"needed for privileged operations."
	elif command -v run0 >/dev/null 2>&1; then
		ROOT_CMD="run0"
		log "Using run0 for privileged operations."
	else
		error "run0 not found. Run this script as root or install run0."
		exit 1
	fi
}

run_root() {
	if [ -n "$ROOT_CMD" ]; then
		"$ROOT_CMD" "$@"
	else
		"$@"
	fi
}

# Put a Homebrew-provided cargo on PATH when cargo is not already available.
# Homebrew may be installed but absent from a non-login shell's PATH.
ensure_brew_path() {
	if command -v cargo >/dev/null 2>&1; then
		return 0
	fi

	local brew_prefix=""
	for prefix in \
		/var/home/linuxbrew/.linuxbrew \
		/home/linuxbrew/.linuxbrew \
		"$HOME/.linuxbrew"; do
		if [ -x "$prefix/bin/cargo" ]; then
			export PATH="$prefix/bin:$PATH"
			brew_prefix="$prefix"
			if [[ -d $brew_prefix/Cellar ]]; then
				local restricted
				restricted="$(find "$brew_prefix/Cellar" \
					-maxdepth 3 -type d \
					! -perm -o+rx 2>/dev/null |
					sed -n '1p' || true)"
				if [[ -n $restricted ]]; then
					warn "Some Homebrew cellar" \
						"directories have" \
						"restricted permissions."
					warn "Run this to fix: run0 find" \
						"$brew_prefix/Cellar" \
						"-maxdepth 4 -type d" \
						"! -perm -o+rx" \
						'-exec chmod o+rx {} \;'
				fi
			fi
			return 0
		fi
	done

	return 1
}

# Prefer an existing toolchain, then Homebrew, then rustup. The rustup path
# installs into the user's home and is intentionally the last resort.
ensure_rust() {
	ensure_brew_path || true

	if command -v cargo >/dev/null 2>&1 &&
		command -v rustc >/dev/null 2>&1; then
		log "Rust and cargo are already installed."
		return
	fi

	if command -v brew-proxy >/dev/null 2>&1 ||
		command -v brew >/dev/null 2>&1; then
		local brew_cmd
		brew_cmd="$(command -v brew-proxy 2>/dev/null ||
			command -v brew 2>/dev/null || true)"
		log "Homebrew detected ($brew_cmd), installing Rust..."
		if "$brew_cmd" list rust >/dev/null 2>&1; then
			log "Rust already installed with Homebrew, attempting upgrade..."
			"$brew_cmd" upgrade rust || log \
				"$brew_cmd upgrade rust failed or" \
				"was not needed."
		else
			"$brew_cmd" install rust
		fi

		ensure_brew_path

		if command -v cargo >/dev/null 2>&1; then
			log "Using cargo at: $(command -v cargo)"
			return
		fi

		warn "Rust is installed via Homebrew but cargo is not accessible."
		warn "Falling back to rustup for user-local Rust installation."
	fi

	log "Installing Rust via rustup..."
	if ! command -v curl >/dev/null 2>&1; then
		error "curl is required to install rustup but is not installed."
		exit 1
	fi
	# Use the documented native installer plus its published digest. No shell
	# bootstrap is executed, and the rustup release is pinned independently of
	# the Rust toolchain selected by rustup.
	local rustup_binary rustup_digest arch expected
	local rustup_version="${RUSTUP_VERSION:-1.29.3}"
	[[ $rustup_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
		error 'Invalid RUSTUP_VERSION'
		exit 1
	}
	case "$(uname -m)" in
	x86_64) arch=x86_64 ;;
	aarch64) arch=aarch64 ;;
	*)
		error 'Install a Rust toolchain manually on this architecture'
		exit 1
		;;
	esac
	require_cmd sha256sum
	rustup_binary=$(mktemp "${TMPDIR:-/tmp}/rustup-init.XXXXXX")
	rustup_digest=$(mktemp "${TMPDIR:-/tmp}/rustup-digest.XXXXXX")
	TMP_FILES+=("$rustup_binary" "$rustup_digest")
	local base="https://static.rust-lang.org/rustup/archive/$rustup_version/$arch-unknown-linux-gnu/rustup-init"
	curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' "$base" -o "$rustup_binary"
	curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' "$base.sha256" -o "$rustup_digest"
	expected=$(awk 'NR == 1 {print $1}' "$rustup_digest")
	[[ $expected =~ ^[[:xdigit:]]{64}$ ]] || {
		error 'Invalid rustup SHA-256'
		exit 1
	}
	printf '%s  %s\n' "${expected,,}" "$rustup_binary" | sha256sum -c -
	chmod 0700 "$rustup_binary"
	"$rustup_binary" -y

	if [ -f "$HOME/.cargo/env" ]; then
		# shellcheck source=/dev/null
		. "$HOME/.cargo/env"
	else
		export PATH="$HOME/.cargo/bin:$PATH"
	fi

	if command -v cargo >/dev/null 2>&1; then
		log "Using cargo at: $(command -v cargo)"
		return
	fi

	error "Rust installation seems to have failed" \
		"(cargo not found in PATH)."
	exit 1
}

brew_cmd_path() {
	command -v brew-proxy 2>/dev/null ||
		command -v brew 2>/dev/null || true
}

# Homebrew's OpenSSL is keg-only and not part of the default
# library search path. cargo does not record an rpath in the
# binaries it builds, so arti/oniux otherwise fail at runtime with
# "libssl.so.4: cannot open shared object file" when they were
# linked against Homebrew's OpenSSL. When Homebrew is unavailable
# the system OpenSSL (already in the loader's default search path)
# is used instead.
ensure_build_deps() {
	ensure_brew_path || true

	local brew_cmd
	brew_cmd="$(brew_cmd_path)"

	if [[ -z $brew_cmd ]]; then
		log "Homebrew not found; using system OpenSSL and SQLite."
		ensure_patchelf_rpm_ostree
		return 0
	fi

	local formula
	for formula in openssl sqlite patchelf; do
		if "$brew_cmd" list --formula "$formula" >/dev/null 2>&1; then
			log "$formula is already installed with Homebrew."
		else
			log "Installing $formula with Homebrew..."
			"$brew_cmd" install "$formula" || warn \
				"Failed to install $formula with" \
				"Homebrew."
		fi
	done
}

# Homebrew is missing, so provide patchelf through the immutable
# system instead of a package manager that is not there.
ensure_patchelf_rpm_ostree() {
	if command -v patchelf >/dev/null 2>&1; then
		return 0
	fi

	if ! command -v rpm-ostree >/dev/null 2>&1; then
		warn "rpm-ostree not found; cannot install" \
			"patchelf. Binaries will still use the" \
			"system OpenSSL."
		return 0
	fi

	if rpm -q patchelf >/dev/null 2>&1; then
		log "patchelf is already layered with" \
			"rpm-ostree; a reboot may be required" \
			"before it is usable."
		return 0
	fi

	log "Installing patchelf with rpm-ostree" \
		"(a reboot may be required before it is usable)..."
	if ! run_root rpm-ostree install -y patchelf; then
		warn "Failed to layer patchelf with rpm-ostree."
	fi
}

is_default_libdir() {
	case "$1" in
	/usr/lib | /usr/lib64 | /lib | /lib64) return 0 ;;
	esac
	return 1
}

# Resolve the directory holding the OpenSSL shared libraries.
# Prefer Homebrew (openssl@4 first), then fall back to the system
# OpenSSL, which lives in the loader's default search path.
openssl_libdir() {
	local brew_cmd formula prefix dir lib

	brew_cmd="$(brew_cmd_path)"
	if [[ -n $brew_cmd ]]; then
		# Prefer openssl@4, which provides the libssl.so.4 and
		# libcrypto.so.4 that current arti builds link against.
		for formula in openssl@4 openssl; do
			if "$brew_cmd" list --formula "$formula" \
				>/dev/null 2>&1; then
				prefix="$("$brew_cmd" --prefix "$formula" \
					2>/dev/null || true)"
				if [[ -n $prefix && -d $prefix/lib ]]; then
					printf '%s\n' "$prefix/lib"
					return 0
				fi
			fi
		done
	fi

	for dir in /usr/lib64 /usr/lib /lib64 /lib; do
		for lib in "$dir"/libssl.so*; do
			if [[ -e $lib ]]; then
				printf '%s\n' "$dir"
				return 0
			fi
		done
	done

	return 1
}

set_library_path() {
	local binary="$1" rpath="$2"
	[[ -n $rpath ]] || return 0
	log "Setting runtime library path for $binary to $rpath."
	patchelf --set-rpath "$rpath" "$binary"
}

# Read the version that `cargo install --list` reports for a crate, stripping
# the leading v and trailing colon that cargo prints.
get_installed_cargo_version() {
	local crate="$1"
	cargo_np install --list 2>/dev/null |
		awk -v crate="$crate" '$1==crate {print $2}' |
		sed -E 's/^v//; s/:$//' |
		sed -n '1p'
}

cargo_np() {
	# Unsetting LD_PRELOAD alone does not disable the allocator loaded
	# through /etc/ld.so.preload. Secureblue's wrapper hides that file
	# for Cargo and all children, including rustc and build scripts.
	if command -v with-standard-malloc >/dev/null 2>&1; then
		with-standard-malloc cargo "$@"
	else
		env -u LD_PRELOAD cargo "$@"
	fi
}

# Resolve the highest version-sorted tag matching pattern, stripping the ref
# prefix and the ^{} suffix of annotated tags.
latest_git_tag() {
	local repo="$1"
	local pattern="${2:-refs/tags/*}"

	git ls-remote --tags --sort="version:refname" \
		"$repo" "$pattern" 2>/dev/null |
		awk '{print $2}' |
		sed 's#refs/tags/##; s#\^{}##' |
		uniq |
		tail -n1
}

build_arti() (
	local stage
	local -a branch=()
	if [[ -n ${1:-} ]]; then
		branch=(--branch "$1")
	fi
	stage=$(mktemp -d) || return 1
	trap 'rm -rf -- "$stage"' EXIT
	# Cargo's Git installer fetches the test corpora submodule unnecessarily.
	git clone --depth=1 --no-recurse-submodules "${branch[@]}" -- \
		"$REPO_ARTI" "$stage/source" || return 1
	cargo_np install --force --locked --features=full --path "$stage/source/crates/arti"
)

# Skip the rebuild only when both the installed cargo version matches the
# newest tag and the system binary is present. If tag discovery fails, build
# from the repository default branch instead of aborting.
install_or_update_arti() {
	local crate="arti"
	local updated=0
	log "Checking $crate version (git tags from $REPO_ARTI)..."

	local installed latest_tag latest_ver
	installed="$(get_installed_cargo_version "$crate" || true)"
	latest_tag="$(latest_git_tag "$REPO_ARTI" 'refs/tags/arti-v*' || true)"

	if [[ -z $latest_tag ]]; then
		error "Could not determine latest arti tag;" \
			"installing from repo without explicit" \
			"tag."
		build_arti || return 1
		updated=1
	else
		latest_ver="${latest_tag#arti-v}"
		if [[ $installed == "$latest_ver" ]] &&
			[[ -x /usr/local/bin/arti ]]; then
			log "arti is already at the latest" \
				"version ($installed," \
				"tag $latest_tag). Skipping" \
				"reinstall."
			updated=0
		else
			log "Installing/updating arti to" \
				"version $latest_ver" \
				"(tag $latest_tag)" \
				"with --features=full..."
			build_arti "$latest_tag" || return 1
			updated=1
		fi
	fi

	if [[ $updated -eq 1 ]]; then
		if [[ -x "$CARGO_BIN_DIR/arti" ]]; then
			set_library_path "$CARGO_BIN_DIR/arti" "$1"
			log "Installing arti binary into" \
				"/usr/local/bin" \
				"(may require root)..."
			run_root install -m 0755 "$CARGO_BIN_DIR/arti" /usr/local/bin/
		else
			error "arti binary not found at" \
				"$CARGO_BIN_DIR/arti. Check" \
				"previous error messages."
			return 1
		fi
	else
		log "arti already up to date; skipping install to /usr/local/bin."
	fi
}

install_or_update_oniux() {
	# oniux is intended to run without unconfined user namespaces. This is a
	# host policy change performed even when the binary is already current,
	# and a failure is deliberately ignored (for example when ujust is absent).
	ujust set-unconfined-userns off >/dev/null 2>&1 || true
	local crate="oniux"
	local updated=0
	log "Checking $crate version (git tags from $REPO_ONIUX)..."

	local installed latest_tag latest_ver
	installed="$(get_installed_cargo_version "$crate" || true)"
	latest_tag="$(latest_git_tag "$REPO_ONIUX" 'refs/tags/v*' || true)"

	if [[ -z $latest_tag ]]; then
		error "Could not determine latest oniux" \
			"tag; installing from repo without" \
			"explicit tag."
		cargo_np install --locked --git "$REPO_ONIUX" "$crate"
		updated=1
	else
		latest_ver="${latest_tag#v}"
		if [[ $installed == "$latest_ver" ]] &&
			[[ -x /usr/local/bin/oniux ]]; then
			log "oniux is already at the latest" \
				"version ($installed," \
				"tag $latest_tag). Skipping" \
				"reinstall."
			updated=0
		else
			log "Installing/updating oniux to" \
				"version $latest_ver" \
				"(tag $latest_tag)..."
			cargo_np install --locked \
				--git "$REPO_ONIUX" --tag "$latest_tag" \
				"$crate"
			updated=1
		fi
	fi

	if [[ $updated -eq 1 ]]; then
		if [[ -x "$CARGO_BIN_DIR/oniux" ]]; then
			set_library_path "$CARGO_BIN_DIR/oniux" "$1"
			log "Installing oniux binary into" \
				"/usr/local/bin" \
				"(may require root)..."
			run_root install -m 0755 "$CARGO_BIN_DIR/oniux" /usr/local/bin/
		else
			error "oniux binary not found at" \
				"$CARGO_BIN_DIR/oniux. Check" \
				"previous error messages."
			return 1
		fi
	else
		log "oniux already up to date; skipping install to /usr/local/bin."
	fi
}

check_prereqs() {
	detect_root_cmd
	require_cmd install
	require_cmd mkdir
	require_cmd awk
	require_cmd mktemp
	ensure_rust
	require_cmd git
	ensure_build_deps
}

run_update() {
	local libdir brew_cmd sqlite_prefix rpath=''
	if libdir="$(openssl_libdir)" && ! is_default_libdir "$libdir"; then
		rpath="$libdir"
		export OPENSSL_DIR="${libdir%/lib}"
		export PKG_CONFIG_PATH="$libdir/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
	fi
	brew_cmd="$(brew_cmd_path)"
	if [[ -n $brew_cmd ]]; then
		sqlite_prefix="$("$brew_cmd" --prefix sqlite)"
		if [[ ! -f $sqlite_prefix/lib/libsqlite3.so || ! -f $sqlite_prefix/include/sqlite3.h ]]; then
			error "Missing Homebrew SQLite development files under $sqlite_prefix."
			return 1
		fi
		export SQLITE3_LIB_DIR="$sqlite_prefix/lib"
		export SQLITE3_INCLUDE_DIR="$sqlite_prefix/include"
		export PKG_CONFIG_PATH="$SQLITE3_LIB_DIR/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
		rpath="${rpath:+$rpath:}$SQLITE3_LIB_DIR"
	fi
	mkdir -p "$CARGO_BIN_DIR"
	install_or_update_arti "$rpath"
	install_or_update_oniux "$rpath"
	log "Done. Make sure /usr/local/bin is in your PATH."
}

main() {
	check_prereqs
	run_update
}

main "$@"
