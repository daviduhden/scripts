#!/bin/bash

# Exercise the Debian build helper in a disposable Actions VM. The system
# manager runs only the synthetic worker below, with no external network.
# See the LICENSE file at the top of the project tree for copyright
# and license details.
set -euo pipefail
umask 077

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
	$EUID == 0 && -d /run/systemd/system ]] || {
		echo 'Requires a disposable GitHub-hosted VM with systemd' >&2
		exit 1
	}
cd "$(dirname "$0")/.."
source debian/isolated-build.bash

# Preserve the helper's arguments and exercise the real system manager.
# Only the synthetic workload can run without networking.
systemd-run() {
	/usr/bin/systemd-run -p PrivateNetwork=yes -p RuntimeMaxSec=45s \
		-p TimeoutStopSec=10s "$@"
}

build_worker() {
	local cred_dir=${BASH_SOURCE[0]%/*} value
	[[ $EUID != 0 && $EUID != 65534 && $2 == 'one argument' ]]
	[[ -O $HOME && -w $HOME && $(stat -Lc %a -- "$HOME") == 700 ]]
	[[ -r $cred_dir/worker && ! -w $cred_dir/worker ]]
	if [[ $1 == verifier ]]; then
		[[ -r $cred_dir/release-verify && ! -w $cred_dir/release-verify ]]
		read -r value <"$cred_dir/release-verify"
		[[ $value == 'synthetic input' ]]
	else
		[[ ! -e $cred_dir/release-verify ]]
	fi
	mkdir result
	printf '%s %s\n' "$EUID" "$1" >result/output
	[[ -O result/output && $(stat -c %a result/output) == 600 ]]
	if [[ $1 == failure ]]; then return 37; fi
}

fixture=$(mktemp -d /run/build-test.XXXXXXXX)
trap 'rm -rf -- "$fixture"' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$fixture/debian" "$fixture/scripts"
printf '%s\n' 'synthetic input' >"$fixture/scripts/release-verify.pl"

check_case() {
	local scenario=$1 helper=$2 task unit path
	printf 'Checking transient build case %s\n' "$scenario"
	# The helper owns the EXIT trap in this subshell. Check the three
	# paths from the parent only after its normal cleanup has run.
	(
		status=0
		run_isolated_build "$(declare -f build_worker)" "$helper" \
			"$scenario" 'one argument' || status=$?
		if [[ $scenario == failure ]]; then
			((status != 0))
		else
			((status == 0))
		fi
		regular_build_output "$BUILD_DIR/result/output"
		[[ $(stat -c %a -- "$BUILD_DIR/result") == 700 ]]
		[[ $(stat -c %a -- "$BUILD_DIR/result/output") == 600 ]]
		# Host ownership can differ on id-mapped mounts.
		read -r uid label <"$BUILD_DIR/result/output"
		[[ $uid =~ ^[1-9][0-9]*$ && $uid != 65534 && $label == "$scenario" ]]
		printf '%s\n' "$BUILD_TASK" >"$fixture/task"
	)
	read -r task <"$fixture/task"
	[[ $task =~ ^/run/sourcebuild_[[:alnum:]]{12}$ ]]
	unit=${task##*/}
	for path in "$task" "/var/cache/$unit" "/var/cache/private/$unit"; do
		[[ ! -e $path && ! -L $path ]]
	done
}

check_build_backend btop
[[ -z $BUILD_ACCOUNT ]]
check_case verifier "$fixture/debian/../scripts/release-verify.pl"
check_build_backend lyrebird
[[ -z $BUILD_ACCOUNT ]]
check_case plain ''
check_case failure ''
