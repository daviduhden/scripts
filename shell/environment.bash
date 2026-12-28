# shellcheck shell=bash
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# Load the shared Linuxbrew environment when present.
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
	export HOMEBREW_PREFIX=/home/linuxbrew/.linuxbrew
	export HOMEBREW_CELLAR="$HOMEBREW_PREFIX/Cellar"
	export HOMEBREW_REPOSITORY="$HOMEBREW_PREFIX/Homebrew"

	case ${PATH-} in
	"$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin" | "$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin:"*) ;;
	*) export PATH="$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin${PATH+:$PATH}" ;;
	esac
	if [ -n "${MANPATH-}" ]; then
		MANPATH="${MANPATH%"${MANPATH##*[!:]}"}"
		export MANPATH=":${MANPATH#"${MANPATH%%[!:]*}"}"
	fi
	export INFOPATH="$HOMEBREW_PREFIX/share/info:${INFOPATH:-}"

	# Prefer Homebrew OpenSSH, GnuPG and Git via their formula bin directories.
	export PATH="$HOMEBREW_PREFIX/opt/openssh/bin:$HOMEBREW_PREFIX/opt/gnupg/bin:$HOMEBREW_PREFIX/opt/git/bin:$PATH"
fi

# Shared Linuxbrew Python can belong to another account, which pipx rejects.
if [[ -z ${PIPX_DEFAULT_PYTHON:-} && -x /usr/bin/python3 ]]; then
	export PIPX_DEFAULT_PYTHON=/usr/bin/python3
fi

# Point pinentry at this shell's terminal, even when Homebrew is absent.
if [ -t 0 ]; then
	GPG_TTY="$(tty)"
	export GPG_TTY
fi
