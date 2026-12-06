# shellcheck shell=bash
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# Load the shared Linuxbrew environment when present.
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
	eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"

	# Prefer Homebrew OpenSSH, GnuPG and Git via their formula bin directories.
	export PATH="$HOMEBREW_PREFIX/opt/openssh/bin:$HOMEBREW_PREFIX/opt/gnupg/bin:$HOMEBREW_PREFIX/opt/git/bin:$PATH"
fi

# Point pinentry at this shell's terminal, even when Homebrew is absent.
if [ -t 0 ]; then
	GPG_TTY="$(tty)"
	export GPG_TTY
fi
