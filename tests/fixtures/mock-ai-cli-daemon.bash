#!/bin/bash
# Report the fixture daemon version before and after a simulated restart.
# See the LICENSE file at the top of the project tree for copyright
# and license details.
set -eu
version=$1
shift
version=${version##* }
running=${FIXTURE_DAEMON_VERSION:-$version}
if [[ -f $FIXTURE_ROOT/restarted ]]; then running=${FIXTURE_AFTER_VERSION:-$version}; fi
case "$*" in
--version) echo "$version" ;;
'app-server daemon version')
	printf '{"managedCodexVersion":"%s","appServerVersion":"%s"}\n' "$running" "$running"
	;;
'app-server daemon update --from-cli --yes')
	echo 'daemon update' >>"$FIXTURE_ROOT/events"
	printf '{"status":"updated","installedVersion":"%s","runningVersion":"%s"}\n' "$version" "${FIXTURE_AFTER_VERSION:-$version}"
	;;
'service status')
	if [[ -z ${FIXTURE_DAEMON_VERSION:-} ]]; then echo stopped; else echo http://localhost:1234; fi
	;;
'debug paths')
	printf 'state      %s\n' "$FIXTURE_ROOT"
	printf '{"url":"http://localhost:1234","version":"%s"}\n' "$running" >"$FIXTURE_ROOT/service.json"
	;;
'service restart')
	echo 'service restart' >>"$FIXTURE_ROOT/events"
	touch "$FIXTURE_ROOT/restarted"
	;;
*) exit 1 ;;
esac
