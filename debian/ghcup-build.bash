#!/bin/bash
# Provision a pinned Haskell toolchain inside a transient build user's state.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

prepare_haskell_toolchain() {
	local ghc_version=$1 cabal_version=$2
	local ghcup_version=0.2.6.2 arch digest directory ghcup download compiler
	local metadata=https://raw.githubusercontent.com/haskell/ghcup-metadata/c2cf4487388dd6f31885bd95103eee9e2a3b30d9/ghcup-0.0.9.yaml

	export GHCUP_INSTALL_BASE_PREFIX="$STATE_DIRECTORY"
	directory=$GHCUP_INSTALL_BASE_PREFIX/.ghcup/bin
	ghcup=$directory/ghcup-$ghcup_version
	ghc=$directory/ghc-$ghc_version
	cabal=$directory/cabal-$cabal_version
	case $(uname -m) in
	x86_64)
		arch=x86_64
		digest=9ed5da5449b48043a0d17e767c05d2ef585e25a639bb934329496c6d2fad9cf8
		;;
	aarch64)
		arch=aarch64
		digest=65a5f05120288ee4f1a81d28825374b6af317456a351a586adfce90c6dc29e3b
		;;
	*)
		printf '%s\n' 'GHCup builds require x86_64 or aarch64' >&2; return 1
		;;
	esac
	mkdir -p "$directory"
	if [[ ! -x $ghcup ]]; then
		download=$(mktemp "$TMPDIR/ghcup.XXXXXXXX")
		curl -fsSL --proto '=https' --retry 3 \
			-o "$download" "https://downloads.haskell.org/~ghcup/$ghcup_version/$arch-linux-ghcup-$ghcup_version"
		printf '%s  %s\n' "$digest" "$download" | sha256sum --check --status
		chmod 0755 "$download"
		mv -fT -- "$download" "$ghcup"
	fi
	printf '%s  %s\n' "$digest" "$ghcup" | sha256sum --check --status
	if [[ ! -x $ghc || ! -x $cabal ]]; then
		"$ghcup" config set url-source "$metadata"
		if [[ ! -x $ghc ]]; then "$ghcup" install ghc "$ghc_version"; fi
		if [[ ! -x $cabal ]]; then "$ghcup" install cabal "$cabal_version"; fi
	fi
	[[ $("$ghc" --numeric-version) == "$ghc_version" &&
		$("$cabal" --numeric-version) == "$cabal_version" ]] || return 1
	compiler=$(realpath -e -- "$ghc")
	export PATH="${compiler%/*}:$PATH"
}
