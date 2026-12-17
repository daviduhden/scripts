#!/bin/bash
# Cold snapshots and migration rehearsals sourced by update-simplex-servers.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

snapshot_simplexmq() {
	# Both trees have the same basename. Keep their contents and modes distinct.
	cp -aT -- "$1" "$3/config" && cp -aT -- "$2" "$3/state" &&
		diff -qr --no-dereference -- "$1" "$3/config" &&
		diff -qr --no-dereference -- "$2" "$3/state"
}

validate_relay_schemas() {
	local uri=$1 result
	result=$(runuser -u relay -- psql -XAtw -v ON_ERROR_STOP=1 -d "$uri" <<-'SQL'
		SELECT count(*) FROM pg_catalog.pg_namespace
		WHERE nspname IN ('relay_chat_schema', 'relay_agent_schema')
		AND nspowner = (SELECT oid FROM pg_catalog.pg_roles
			WHERE rolname = current_user AND NOT rolsuper)
		AND EXISTS (SELECT FROM pg_catalog.pg_class WHERE relnamespace = pg_namespace.oid AND relkind = 'r');
	SQL
	)
	[[ $result == 2 ]] || error 'Expected two populated Relay schemas owned by the ordinary relay role'
}

# Use peer authentication with separate cluster administration and client roles.
rehearse_relay_postgres() {
	local staged=$1 backup=$2 check=$3 pg_bin=$4
	local socket=$check/socket
	runuser -u relay -- pg_dump -w -Fc --strict-names --lock-wait-timeout=15s -d "$RELAY_PG_URI" \
		--schema=relay_chat_schema --schema=relay_agent_schema >"$backup/relay.dump"
	chown postgres:relay "$check"
	chmod 0710 "$check"
	install -d -m 0750 -o postgres -g relay "$socket"
	install -d -m 0700 -o relay -g relay "$check/tmp"
	runuser -u postgres -- "$pg_bin/initdb" -D "$check/db" --username=postgres --auth-local=peer --auth-host=reject \
		--locale=C.UTF-8 >"$backup/initdb.log" 2>&1
	runuser -u postgres -- "$pg_bin/pg_ctl" -D "$check/db" -l "$check/postgresql.log" \
		-o "-c listen_addresses= -k $socket" -w start
	local uri="postgresql://relay@/$RELAY_PG_DATABASE?host=$socket"
	runuser -u postgres -- "$pg_bin/psql" -Xw -v ON_ERROR_STOP=1 -h "$socket" -d postgres \
		-c 'CREATE ROLE relay LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION'
	runuser -u postgres -- "$pg_bin/createdb" -w -h "$socket" --owner=relay "$RELAY_PG_DATABASE"
	runuser -u relay -- pg_restore -w --exit-on-error --no-owner --no-acl -d "$uri" <"$backup/relay.dump"
	validate_relay_schemas "$uri"
	systemd-run --quiet --wait --collect --pipe -p User=relay -p PrivateNetwork=yes -p ProtectSystem=strict \
		-p "ReadWritePaths=$check/tmp" /usr/bin/timeout --kill-after=5s 60s "$staged" --maintenance --yes-migrate --execute /help \
		-d "$uri" --schema-prefix=relay --temp-folder "$check/tmp" </dev/null >"$backup/offline-migration.log" 2>&1 ||
		error "PostgreSQL Relay rehearsal failed. See $backup/offline-migration.log"
	validate_relay_schemas "$uri"
	runuser -u postgres -- "$pg_bin/pg_ctl" -D "$check/db" -m fast -w stop
}

# Existing deployments can keep root-owned configuration, custom units and drop-ins.
replace_simplexmq() {
	local binary=$1 config=$2 state=$3 unit=$4 ini=${5:-} commit=${6:-}
	local backup needed available directory active=0 started=$SECONDS
	if [[ -n $ini ]]; then
		[[ -f $ini && ! -L $ini ]] || error "Unexpected INI path: $ini"
		CONFIG_PENDING=$(mktemp "$config.source-code.XXXXXXXX")
		cp -a -- "$ini" "$CONFIG_PENDING"
		# Preserve custom source locations, but keep upstream commit links current.
		sed -Ei "s|^([[:space:]]*source_code[[:space:]]*=[[:space:]]*)https://github[.]com/simplex-chat/simplexmq/tree/[[:xdigit:]]{7,40}[[:space:]]*$|\1$REPO/tree/$commit|" "$CONFIG_PENDING"
	fi
	for directory in "$config" "$state"; do
		[[ -d $directory && ! -L $directory ]] || error "Unexpected state or configuration directory: $directory"
	done
	needed=$(du -sb -- "$config" "$state" | awk '{total += $1} END {printf "%.0f", total}')
	available=$(df -B1 --output=avail /root | tail -n 1)
	((available >= needed + 536870912)) || error "Insufficient space for $unit recovery snapshot"
	backup=$(mktemp -d "/root/simplex-$unit.XXXXXXXX")
	cp -a -- "$binary" "$backup/binary"
	if systemctl is-active --quiet "$unit"; then
		active=1
		if ! systemctl stop "$unit" || [[ $(systemctl show -p Result --value "$unit") != success ]]; then
			systemctl start "$unit"
			error "Could not stop $unit cleanly"
		fi
	fi
	if ! snapshot_simplexmq "$config" "$state" "$backup"; then
		if ((active)); then systemctl start "$unit"; fi
		error "Could not snapshot $unit; recovery directory: $backup"
	fi
	if [[ -n $ini ]]; then
		if ! mv -Tf -- "$CONFIG_PENDING" "$ini"; then
			if ((active)); then systemctl start "$unit"; fi
			error "Could not update the source link for $unit"
		fi
		CONFIG_PENDING=''
	fi
	if ! mv -Tf -- "$PENDING" "$binary"; then
		if [[ -n $ini ]]; then cp -a -- "$backup/config/${ini##*/}" "$ini"; fi
		if ((active)); then systemctl start "$unit"; fi
		error "Could not replace $unit; recovery directory: $backup"
	fi
	PENDING=''
	log "Recovery snapshot retained at $backup input_bytes=$needed elapsed_seconds=$((SECONDS - started))"
	if ((active)); then
		# A candidate can change persisted state as soon as it starts.
		if ! systemctl start "$unit" || ! verify_simplex_activation "$unit"; then
			systemctl stop "$unit"
			error "$unit stopped after failed activation; review state compatibility before restoring $backup"
		fi
	fi
}

verify_simplex_activation() {
	local unit=$1 attempt
	for ((attempt = 0; attempt < 5; attempt++)); do
		sleep 1 && systemctl is-active --quiet "$unit" &&
			[[ $(systemctl show "$unit" -p NRestarts --value) == 0 ]] || return 1
	done
}

# Release and master candidates must pass the same checks before touching live data.
activate_relay_candidate() (
	local staged=$1 binary=$2 unit=$3 pg_bin=$4
	local backup check='' override='' stopped=0 activated=0 command_name started=$SECONDS needed available
	trap '
		if [[ -n $pg_bin && -n $check && -f $check/db/postmaster.pid ]]; then
			if ! runuser -u postgres -- "$pg_bin/pg_ctl" -D "$check/db" -m fast -w stop; then
				warn "PostgreSQL rehearsal directory retained at $check"
				check=""
			fi
		fi
		if [[ -n $check ]]; then rm -rf -- "$check"; fi
		if [[ -n $override ]]; then rm -f -- "$override"; systemctl daemon-reload; fi
		if [[ $stopped == 1 && $activated == 0 ]]; then systemctl start "$unit"; fi
	' EXIT
	for command_name in rsync lsof; do require_cmd "$command_name"; done
	if ((! POSTGRES)); then require_cmd python3; fi
	needed=$(du -sb -- "$RELAY_DATA" | cut -f1)
	available=$(df -B1 --output=avail /root | tail -n 1)
	((available >= needed + 536870912)) || error 'Insufficient space for local Relay snapshot'
	backup=$(mktemp -d /root/simplex-relay.XXXXXXXX)
	cp -a -- "$binary" "$UNIT_DIR/$unit" "$backup/"
	log "Chat Relay recovery snapshot: $backup local_bytes=$needed"
	if systemctl is-active --quiet "$unit"; then
		systemctl stop "$unit"
		stopped=1
	elif ((POSTGRES)); then
		error 'Expected an active PostgreSQL Chat Relay service'
	fi
	[[ $(systemctl show "$unit" -p MainPID --value) == 0 ]] || error 'Relay process is still running'
	if lsof +D "$RELAY_DATA" >"$backup/open-files" 2>&1; then error 'Relay state is still in use'; fi
	rsync -aHAX "$RELAY_DATA/" "$backup/state/"
	local snapshot_diff
	snapshot_diff=$(rsync -aHAXnci --delete "$RELAY_DATA/" "$backup/state/")
	[[ -z $snapshot_diff ]] ||
		error 'Relay snapshot verification failed'
	if ((! stopped && ! POSTGRES)) && is_empty_directory "$RELAY_DATA"; then
		mv -fT "$staged" "$binary"
		return
	fi
	check=$(mktemp -d /var/opt/.simplex-relay-check.XXXXXXXX)
	if ((POSTGRES)); then
		rehearse_relay_postgres "$staged" "$backup" "$check" "$pg_bin"
	else
		rsync -aHAX "$backup/state/" "$check/"
		chown relay:relay "$check"
		systemd-run --quiet --wait --collect --pipe -p User=relay -p PrivateNetwork=yes -p ProtectSystem=strict \
			-p "ReadWritePaths=$check" /usr/bin/timeout 60s "$staged" --maintenance --yes-migrate --execute /help \
			-d "$check/relay" --temp-folder "$check" </dev/null >"$backup/offline-migration.log" 2>&1 ||
			error "Relay migration rehearsal failed. See $backup/offline-migration.log"
		local migration_check=${BASH_SOURCE[0]%/*}/simplex-relay-check
		if [[ ${BASH_SOURCE[0]} == *.bash ]]; then migration_check+=.py; fi
		python3 "$migration_check" "$backup/state" "$check"
		local dropins=/run/systemd/system/$unit.d exec_line
		exec_line=$(systemctl cat "$unit" | awk '/^ExecStart=/ {line=$0} END {print line}')
		[[ $exec_line == "ExecStart=$binary "* && $exec_line != *\\ && "$exec_line " == *" -d $RELAY_DATA/relay "* ]] ||
			error 'Unexpected Relay ExecStart'
		if ((stopped)) && [[ $exec_line != *--yes-migrate* ]]; then
			mkdir -p "$dropins"
			override=$(mktemp "$dropins/99-update-migrations.XXXXXXXX.conf")
			printf '[Service]\nExecStart=\n%s --yes-migrate\n' "$exec_line" >"$override"
			systemctl daemon-reload
		fi
	fi
	log "Relay snapshot and rehearsal elapsed_seconds=$((SECONDS - started))"
	chown --reference="$binary" "$staged"
	chmod --reference="$binary" "$staged"
	mv -fT "$staged" "$binary"
	activated=1
	if ((! stopped)); then return 0; fi
	if ! systemctl start "$unit" || ! verify_simplex_activation "$unit"; then
		systemctl stop "$unit"
		error "Relay stopped after failed activation; review state before restoring $backup"
	fi
	log "Relay update through activation elapsed_seconds=$((SECONDS - started))"
)
