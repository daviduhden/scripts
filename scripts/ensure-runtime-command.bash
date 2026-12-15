#!/bin/bash
# Locate an existing command or install its platform package. Print only the
# executable directory on stdout so callers can add it to their PATH.
# See the LICENSE file at the top of the project tree for copyright details.
set -euo pipefail

main() {
	[[ $# == 2 ]] || {
		printf 'Usage: ensure-runtime-command PLATFORM COMMAND\n' >&2
		return 2
	}
	local platform=$1 cmd=$2 package brew prefix dir path
	if path=$(type -P "$cmd") && [[ $path == /* && -x $path ]]; then
		printf '%s\n' "${path%/*}"
		return 0
	fi
	# Map the supported absolute Debian paths to their command and package names.
	if [[ $platform == debian && ($cmd == /usr/bin/perl || $cmd == /usr/bin/rpi-update) ]]; then cmd=${cmd##*/}; fi
	case "$platform:$cmd" in
	debian:flock | debian:mountpoint | debian:runuser) package=util-linux ;;
	debian:useradd | debian:groupadd) package=passwd ;;
	debian:ps) package=procps ;;
	debian:cabal) package=cabal-install ;;
	debian:systemd-run | debian:systemctl) package=systemd ;;
	debian:xz) package=xz-utils ;;
	debian:pkg-config) package=pkg-config ;;
	debian:ghc | debian:python3 | debian:tor) package=$cmd ;;
	debian:diff | debian:cmp) package=diffutils ;;
	debian:sha256sum | debian:install | debian:timeout | debian:mktemp | debian:sort | debian:uname | debian:od | debian:tr | debian:date | debian:cp | debian:rm | debian:mv | debian:sync | debian:cat | debian:nproc) package=coreutils ;;
	debian:find) package=findutils ;;
	debian:awk) package=mawk ;;
	debian:dtc) package=device-tree-compiler ;;
	debian:strings) package=binutils ;;
	debian:dracut | debian:lsinitrd) package=dracut-core ;;
	debian:depmod) package=kmod ;;
	debian:gmake) package='make' ;;
	debian:c++) package=g++ ;;
	debian:go) package=golang-go ;;
	debian:unzip | debian:jq | debian:sed | debian:grep | debian:curl | debian:git | debian:gh | debian:gpg | debian:perl | debian:openssl | debian:make | debian:cmake | debian:gzip | debian:tar | debian:bzip2 | debian:rpi-update) package=$cmd ;;
	secureblue:7z) package=sevenzip ;;
	secureblue:task) package=go-task ;;
	secureblue:cpanm) package=cpanminus ;;
	secureblue:ssh) package=openssh ;;
	secureblue:jq | secureblue:yt-dlp | secureblue:ffmpeg | secureblue:gh | secureblue:git | secureblue:curl | secureblue:perl | secureblue:go) package=$cmd ;;
	*)
		printf 'Missing required command: %s\n' "$cmd" >&2
		return 1
		;;
	esac
	if [[ $platform == debian ]]; then
		# Elevate only APT and send its output to stderr.
		local -a apt=(/usr/bin/apt-get)
		if ((EUID != 0)); then apt=(sudo -- "${apt[@]}"); fi
		"${apt[@]}" -o APT::Update::Error-Mode=any update >&2 || return
		"${apt[@]}" --assume-yes --no-install-recommends --no-remove install -- "$package" >&2 || return
		path=$(type -P "$cmd") || return
		dir=${path%/*}
	else
		if ((EUID == 0)); then
			printf 'Install Homebrew dependency %s as the desktop user.\n' "$package" >&2
			return 1
		fi
		brew=$(type -P brew-proxy || type -P brew || true)
		if [[ -z $brew ]]; then
			for prefix in /home/linuxbrew/.linuxbrew "$HOME/.linuxbrew"; do
				if [[ -x $prefix/bin/brew ]]; then
					brew=$prefix/bin/brew
					break
				fi
			done
		fi
		[[ -n $brew ]] || {
			printf 'Homebrew is required to install %s.\n' "$package" >&2
			return 1
		}
		# Resolve the formula's own bin directory for keg-only executables.
		prefix=$("$brew" --prefix "$package") || return
		dir=$prefix/bin
		if [[ ! -x $dir/$cmd ]]; then
			"$brew" install --formula "$package" >&2 || return
		fi
	fi
	[[ -x $dir/$cmd ]] || {
		printf '%s did not provide %s.\n' "$package" "$cmd" >&2
		return 1
	}
	printf '%s\n' "$dir"
}

main "$@"
