#!/bin/bash
# Exercise the Relay checks on synthetic databases in a private directory.
# See the LICENSE file at the top of the project tree for copyright
# and license details.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root=$(mktemp -d "${TMPDIR:-/tmp}/relay-storage.XXXXXXXX")
cleanup() {
	if [[ -f $root/db/postmaster.pid ]]; then
		pg_ctl -D "$root/db" -m fast -w stop || {
			printf 'Inspect retained cluster %s\n' "$root" >&2
			return 1
		}
	fi
	rm -rf -- "$root"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
reject() {
	if "$@" 2>"$root/error"; then
		echo "Expected failure: $1" >&2
		exit 1
	fi
}
if [[ ${1:-} != --postgres-only ]]; then
	mkdir "$root/before" "$root/after"
	checker=(python3 -B debian/simplex-relay-check.py "$root/before" "$root/after")
	for store in chat agent; do
		file=relay_$store.db
		sqlite3 -batch -init /dev/null "$root/before/$file" "CREATE TABLE migrations(name TEXT PRIMARY KEY); INSERT INTO migrations VALUES ('m1');"
		cp "$root/before/$file" "$root/after/$file"
		sqlite3 -batch -init /dev/null "$root/after/$file" "INSERT INTO migrations VALUES ('m2');"
	done
	"${checker[@]}"
	sqlite3 -batch -init /dev/null "$root/after/relay_chat.db" "UPDATE migrations SET name='m0' WHERE name='m1';"
	reject "${checker[@]}"
	grep -q 'chat migration history diverged' "$root/error"
	cp "$root/before/relay_chat.db" "$root/after/relay_chat.db"
	printf 'invalid database' >"$root/after/relay_agent.db"
	reject "${checker[@]}"
	grep -q 'relay_agent.db' "$root/error"
	rm "$root/after/relay_agent.db"
	reject "${checker[@]}"
	[[ ! -e $root/after/relay_agent.db ]]
	reject python3 -B debian/simplex-relay-check.py
	echo "SQLite PASS elapsed_seconds=$SECONDS"
	if [[ ${1:-} == --sqlite-only ]]; then exit 0; fi
fi

# Never use a default database, external port, or caller's service settings.
[[ $EUID != 0 && $root =~ ^/[[:alnum:]/._-]+$ ]] || {
	echo 'Run as an ordinary user with a simple absolute TMPDIR' >&2
	exit 1
}
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS PGPASSFILE PGPASSWORD
export PGHOST=$root PGUSER=admin PGDATABASE=postgres PGPORT=5432
initdb -D "$root/db" -U admin --auth-host=reject --auth-local=trust --locale=C >/dev/null
pg_ctl -D "$root/db" -o "-c listen_addresses= -k $root -p 5432" -l "$root/log" -w start
psql -Xw -v ON_ERROR_STOP=1 -c 'CREATE ROLE relay LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE'
createdb -O relay original
createdb -O relay rehearsal
export PGUSER=relay
sql() { psql -XAtw -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
for schema in relay_chat_schema relay_agent_schema; do
	sql original "CREATE SCHEMA $schema; CREATE TABLE $schema.migrations(name text PRIMARY KEY); INSERT INTO $schema.migrations VALUES ('m1');"
done
pg_dump -Fc -w -d original --strict-names -n relay_chat_schema -n relay_agent_schema >"$root/relay.dump"
pg_restore -w --exit-on-error --no-owner --no-acl -d rehearsal <"$root/relay.dump"
# Already connected as the restricted role through the disposable socket.
runuser() {
	shift 3
	"$@"
}
error() {
	echo "$*" >&2; return 1
}
# shellcheck source=/dev/null
source debian/simplex-recovery.bash
validate_relay_schemas rehearsal
reject sql rehearsal 'CREATE ROLE unauthorized'
sql rehearsal "INSERT INTO relay_chat_schema.migrations VALUES ('m2')"
[[ $(sql original 'SELECT count(*) FROM relay_chat_schema.migrations') == 1 ]]
[[ $(sql rehearsal 'SELECT count(*) FROM relay_chat_schema.migrations') == 2 ]]
sql rehearsal 'DROP SCHEMA relay_agent_schema CASCADE'
reject validate_relay_schemas rehearsal
echo "PostgreSQL PASS dump_bytes=$(wc -c <"$root/relay.dump") total_seconds=$SECONDS"
