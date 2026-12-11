#!/bin/bash
set -euo pipefail

# Install missing Debian prerequisites together, including libraries without
# an executable to probe. See the top-level LICENSE for license details.

export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
missing=()
for package in "$@"; do
	[[ $package =~ ^[a-z0-9][a-z0-9.+-]+$ ]] || {
		printf 'Invalid Debian package name: %s\n' "$package" >&2
		exit 2
	}
	status=$(dpkg-query -W -f='${db:Status-Status}' -- "$package" 2>/dev/null) || status=''
	if [[ $status != installed ]]; then missing+=("$package"); fi
done
if (("${#missing[@]}")); then
	printf 'Installing missing Debian prerequisites: %s\n' "${missing[*]}" >&2
	apt-get -o APT::Update::Error-Mode=any update
	DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --no-remove install -- "${missing[@]}"
fi
