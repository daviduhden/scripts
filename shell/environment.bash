# shellcheck shell=bash
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# Homebrew environment
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
	eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"

	# Prefer Homebrew OpenSSH, GnuPG and Git
	export PATH="$HOMEBREW_PREFIX/opt/openssh/bin:$HOMEBREW_PREFIX/opt/gnupg/bin:$HOMEBREW_PREFIX/opt/git/bin:$PATH"
fi

# GnuPG terminal integration
if [ -t 0 ]; then
	GPG_TTY="$(tty)"
	export GPG_TTY
fi
