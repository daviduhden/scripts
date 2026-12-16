#!/bin/bash
set -euo pipefail

# Install verified SimpleX release binaries and optionally provision SMP or
# XFTP for public, onion or dual access. The WebRTC target instead uses APT
# to install Coturn for later site configuration.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
readonly REPO=https://github.com/simplex-chat/simplexmq
readonly CHAT_REPO=https://github.com/simplex-chat/simplex-chat
readonly MASTER_GHC_VERSION=9.14.2 MASTER_CABAL_VERSION=3.16.1.0
readonly BIN_DIR=/usr/local/bin UNIT_DIR=/etc/systemd/system
readonly TOR_CONFIG=/etc/tor/torrc TOR_DATA=/var/lib/tor
readonly TOR_UNIT=tor@default.service
readonly APACHE_PUBLISH_UNIT=simplex-site-refresh.service
readonly XFTP_STORAGE=/srv/xftp
readonly RELAY_DATA=/var/opt/simplex-relay
readonly RELAY_PG_DATABASE=simplex_relay RELAY_PG_SOCKET=/var/run/postgresql
readonly RELAY_PG_URI="postgresql://relay@/$RELAY_PG_DATABASE?host=$RELAY_PG_SOCKET"
WORK=''
PENDING=''
UNIT_PENDING=''
CONFIG_PENDING=''
INIT_STAGE=''
TOR_PENDING=''
TOR_PREVIOUS=''
PREVIOUS=''
ACTIVATING=0
POSTGRES=0

log() { printf '%s [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '%s [WARN] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
error() {
	printf '%s [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
	exit 1
}

runtime_script=$(readlink -f -- "${BASH_SOURCE[0]:-$0}")
require_cmd() {
	command -v "$1" >/dev/null 2>&1 && return 0
	local helper="${runtime_script%/*}/ensure-runtime-command" dir
	if [[ ! -f $helper ]]; then helper="${runtime_script%/*}/../scripts/ensure-runtime-command.bash"; fi
	dir=$(/bin/bash "$helper" debian "$1") || return 1
	if ! command -v "$1" >/dev/null 2>&1; then export PATH="$dir:$PATH"; fi
	command -v "$1" >/dev/null
}

ensure_packages() {
	local dir=${runtime_script%/*} helper
	helper=$dir/ensure-apt-packages
	if [[ ! -f $helper ]]; then helper=$dir/../scripts/ensure-apt-packages.bash; fi
	/bin/bash "$helper" "$@"
}

usage() {
	cat <<'HELP'
Usage: update-simplex-servers {smp|xftp|all|chat-relay|webrtc} [OPTIONS]

Install or update SimpleX services on Debian 13+ (amd64, arm64).
  all               Install or update SMP and XFTP.
  chat-relay        Install the SimpleX Chat CLI as simplex-relay.service.
  webrtc            Install or update Debian's coturn package for STUN/TURN.
New services remain disabled until configured and enabled.

Options:
  --postgresql      Use PostgreSQL for SMP, XFTP and Chat Relay.
                    Chat Relay builds from master. With all, add
                    --build-master to include the Relay. No conversion.
  --setup-clearnet FQDN   Initialize SMP/XFTP with a public DNS name.
  --setup-tor             Initialize SMP/XFTP as onion-only services.
                          Requires systemd IP filtering.
  --setup-dual FQDN       Initialize SMP/XFTP with public and onion addresses.
                          Tor modes install Tor from APT if needed.
                          All setup modes start and enable the selected units.
  --build-master    Build master for existing services. With all, update SMP,
                    XFTP and Chat Relay. Publish SMP/XFTP pages after activation.
  --build-only      With --build-master, build and verify without activation.
  --check           Compare installed binaries with verified release metadata.
  --refresh-apache  Publish the generated pages on an existing VPS3 deployment.
  --version TAG     Select a stable vX.Y.Z release for SMP/XFTP or chat-relay.
                    WebRTC follows the configured APT repositories.
  -h, --help        Show this help message and exit.
HELP
}

cleanup() {
	local file
	if ((ACTIVATING)) && [[ -n $PREVIOUS ]]; then
		warn "Recovery binary retained at $PREVIOUS"
	else
		if [[ -n $PREVIOUS ]]; then rm -f -- "$PREVIOUS"; fi
	fi
	for file in "$PENDING" "$UNIT_PENDING" "$CONFIG_PENDING" "$TOR_PENDING" "$TOR_PREVIOUS"; do
		if [[ -n $file ]]; then rm -f -- "$file"; fi
	done
	if [[ -n $INIT_STAGE ]]; then rm -rf -- "$INIT_STAGE"; fi
	if [[ -n $WORK ]]; then
		rm -f -- "$WORK/release.json" "$WORK/download" "$WORK/tor-block" \
			"$WORK/network-policy" "$WORK/init.log" "$WORK/release-headers" \
			"$WORK"/release-page.* "$WORK/smp-server" "$WORK/xftp-server" \
			"$WORK/relay-options" "$WORK/relay-installed-revision"
		rmdir -- "$WORK"
	fi
}

# Validate the full candidate with Debian's Tor defaults. Keep the original
# inode until systemd accepts the reload, so a failed reload can restore torrc.
configure_tor() {
	local name=$1 port=$2 directory=$TOR_DATA/$1 expected block
	local -a verify=(tor --verify-config --defaults-torrc /usr/share/tor/tor-service-defaults-torrc)
	printf 'HiddenServiceDir %s\nHiddenServicePort %s 127.0.0.1:%s\n' \
		"$directory" "$port" "$port" >"$WORK/tor-block"

	expected=$(<"$WORK/tor-block")
	if grep -Fxq "HiddenServiceDir $directory" "$TOR_CONFIG"; then
		# Only reuse the exact mapping written by this updater.
		block=$(sed -n "/^# BEGIN scripts $name\$/,/^# END scripts $name\$/p" "$TOR_CONFIG")
		[[ $block == "# BEGIN scripts $name"$'\n'"$expected"$'\n'"# END scripts $name" ]] ||
			error "Unexpected existing Tor configuration for $name"
		"${verify[@]}" -f "$TOR_CONFIG" >/dev/null || error 'Tor configuration is invalid'
		systemctl start "$TOR_UNIT"
		if [[ -s $directory/hostname ]]; then return; fi
		systemctl reload "$TOR_UNIT"
		return
	fi
	TOR_PENDING=$(mktemp "${TOR_CONFIG}.new.XXXXXXXX")
	cp -p -- "$TOR_CONFIG" "$TOR_PENDING"
	{
		printf '\n# BEGIN scripts %s\n' "$name"
		cat "$WORK/tor-block"
		printf '# END scripts %s\n' "$name"
	} >>"$TOR_PENDING"
	"${verify[@]}" -f "$TOR_PENDING" >/dev/null || error 'Tor configuration is invalid'
	TOR_PREVIOUS=$(mktemp "${TOR_CONFIG}.previous.XXXXXXXX")
	ln -fT -- "$TOR_CONFIG" "$TOR_PREVIOUS"
	mv -Tf -- "$TOR_PENDING" "$TOR_CONFIG"
	TOR_PENDING=''
	if ! systemctl reload-or-restart "$TOR_UNIT"; then
		if ! mv -Tf -- "$TOR_PREVIOUS" "$TOR_CONFIG"; then
			warn "Tor recovery configuration retained at $TOR_PREVIOUS"
			TOR_PREVIOUS=''
			error 'Could not restore the previous Tor configuration'
		fi
		TOR_PREVIOUS=''
		systemctl reload-or-restart "$TOR_UNIT" || warn 'Tor failed to reload its restored configuration'
		error "Tor failed to activate the onion service for $name"
	fi
	rm -f -- "$TOR_PREVIOUS"
	TOR_PREVIOUS=''
}

is_empty_directory() (
	shopt -s nullglob dotglob
	local -a entries=("$1"/*)
	(("${#entries[@]}" == 0))
)

# SOCKS5 CONNECT with a domain address asks Tor to resolve the onion name
# and open the service stream. Read only the reply header and send no data
# to SimpleX. The timeout covers connect, negotiation and rendezvous.
probe_onion() {
	timeout 12s /bin/bash -euo pipefail -s -- "$1" "$2" 2>/dev/null <<'SOCKS'
		exec 3<>/dev/tcp/127.0.0.1/9050
		printf "\005\001\000" >&3
		read -r version status < <(head -c 2 <&3 | od -An -tu1)
		[[ $version == 5 && $status == 0 ]]
		printf "\005\001\000\003\076%s" "$1" >&3
		printf "%b" "\\0$(printf "%03o" "$(($2 / 256))")\\0$(printf "%03o" "$(($2 % 256))")" >&3
		read -r version status reserved address_type < <(head -c 4 <&3 | od -An -tu1)
		[[ $version == 5 && $status == 0 && $reserved == 0 && $address_type =~ ^[134]$ ]]
SOCKS
}

# Missing keys default to memory. Reject mixed or duplicate store settings.
check_store_ini() {
	local server=$1 ini=$2
	[[ -f $ini && ! -L $ini ]] || error "Unexpected INI path: $ini"
	awk -v server="$server" -v pg="$POSTGRES" '
		function matches(key) {
			if (pg) return count[key] == 1 && value[key] == "database"
			return count[key] == 0 || (count[key] == 1 && value[key] == "memory")
		}
		{
			gsub(/^[[:space:]]+|[[:space:]]+$/, "")
			if (/^\[/) { store = ($0 == "[STORE_LOG]"); next }
			if (!store || !/^store_(queues|messages|files)[[:space:]]*=/) next
			split($0, fields, /[[:space:]]*=[[:space:]]*/)
			count[fields[1]]++
			value[fields[1]] = fields[2]
		}
		END {
			if (server == "smp") exit !(matches("store_queues") && matches("store_messages"))
			exit !matches("store_files")
		}
	' "$ini" || error "Storage mismatch in $ini. Select the matching backend or migrate offline."
}

check_server_storage() {
	local server=$1 ini=/etc/opt/simplex/smp-server.ini
	if [[ $server == xftp ]]; then ini=/etc/opt/simplex-xftp/file-server.ini; fi
	if [[ -e $ini || -L $ini ]]; then
		check_store_ini "$server" "$ini"
		if ((POSTGRES)) && [[ $server == smp && (-e /var/opt/simplex/messages || -e /var/opt/simplex/smp-server-messages.log) ]]; then
			error 'SMP local messages require offline migration'
		fi
	elif ((POSTGRES)) && systemctl is-active --quiet "$server-server.service"; then
		error "Cannot verify the active $server-server storage without its INI"
	fi
}

# Upstream uses peer authentication and requires an existing schema.
check_empty_schema() {
	local server=$1 result
	result=$(timeout 15s runuser -u "$server" -- env -i PATH=/usr/bin:/bin \
		psql -XAtw -v ON_ERROR_STOP=1 -h /var/run/postgresql -U "$server" -d "$server"_server_store <<-SQL
			SELECT count(*) FROM pg_catalog.pg_namespace n
			WHERE n.nspname = '${server}_server' AND pg_catalog.pg_get_userbyid(n.nspowner) = current_user
			AND NOT EXISTS (SELECT FROM pg_catalog.pg_class WHERE relnamespace = n.oid);
		SQL
	) ||
		error "Cannot connect to the local $server PostgreSQL database"
	[[ $result == 1 ]] || error "Expected an empty ${server}_server schema owned by $server"
}

setup_server() {
	local server=$1 config_dir=$2 data_dir=$3 uid=$4 gid=$5 network=$6 public_host=$7
	local name=$1-server ini='smp-server.ini' port=5223 hostname_file onion='' password='' line
	local dropin policy other_policy candidate attempt restart=0 active=0 prefix fresh_ini
	local cert_host=$public_host hosts=$public_host
	local -a init=(init)
	if [[ $server == xftp ]]; then
		ini='file-server.ini'
		port=443
		init+=(-l --path "$XFTP_STORAGE" --quota 20gb)
	else
		init+=(--yes --store-log --disable-web)
	fi
	ini=$config_dir/$ini
	dropin=$UNIT_DIR/$name.service.d
	[[ ! -L $dropin ]] || error "Unexpected systemd drop-in directory: $dropin"
	if [[ -e $dropin ]]; then prepare_directory "$dropin" 0 0; fi
	candidate=$WORK/network-policy
	policy=$dropin/simplex-network.conf
	other_policy=$dropin/tor.conf
	# Only Tor-only mode restricts the service to loopback. Dual mode adds
	# the Tor dependency while keeping the public listener reachable.
	if [[ $network == tor ]]; then
		policy=$dropin/tor.conf
		other_policy=$dropin/simplex-network.conf
		cat >"$candidate" <<UNIT
[Unit]
Wants=$TOR_UNIT
After=$TOR_UNIT

[Service]
IPAddressDeny=any
IPAddressAllow=localhost
UNIT
	else
		{
			printf '# Managed SimpleX setup: %s %s\n' "$network" "$public_host"
			if [[ $network == dual ]]; then
				printf '[Unit]\nWants=%s\nAfter=%s\n' "$TOR_UNIT" "$TOR_UNIT"
			fi
		} >"$candidate"
	fi
	if [[ -e $other_policy || -L $other_policy ]]; then
		error "Existing network policy for $name: $other_policy"
	fi
	if [[ -e $policy || -L $policy ]]; then
		if [[ ! -f $policy || -L $policy ]] || ! cmp -s "$candidate" "$policy"; then
			error "Existing network policy for $name does not match the requested setup: $policy"
		fi
	else
		if ! is_empty_directory "$config_dir" || ! is_empty_directory "$data_dir"; then
			error "Refusing to initialize $name over existing configuration or data"
		fi
		if [[ $server == xftp ]]; then
			is_empty_directory "$XFTP_STORAGE" || error 'Refusing to initialize over existing XFTP files'
		fi
	fi

	if ((POSTGRES)) && [[ ! -f $ini ]]; then check_empty_schema "$server"; fi

	if [[ $network != clearnet ]]; then
		configure_tor "$name" "$port"
		hostname_file=$TOR_DATA/$name/hostname
		for ((attempt = 0; attempt < 15; attempt++)); do
			if [[ -s $hostname_file ]] && read -r onion <"$hostname_file" &&
				[[ $onion =~ ^[a-z2-7]{56}\.onion$ ]]; then break; fi
			sleep 1
		done
		[[ $onion =~ ^[a-z2-7]{56}\.onion$ ]] || error "Tor did not create a valid hostname for $name"
		if [[ $network == tor ]]; then
			cert_host=$onion
			hosts=$onion
		else
			# Advertise both addresses on the same identity, with public DNS first.
			hosts=$public_host,$onion
		fi
	fi

	if [[ ! -f $ini ]]; then
		if ! is_empty_directory "$config_dir" || ! is_empty_directory "$data_dir"; then
			error "Incomplete initialization for $name, inspect $config_dir and $data_dir"
		fi
		if [[ $server == xftp ]]; then
			is_empty_directory "$XFTP_STORAGE" || error 'Refusing to initialize over existing XFTP files'
		fi
		# The vendor initializer can clear its configured directories. Give it
		# disposable paths beside the live config so publication is one rename.
		INIT_STAGE=$(mktemp -d "${config_dir}.init.XXXXXXXX")
		chmod 0711 "$INIT_STAGE"
		install -d -m 0700 -o "$uid" -g "$gid" "$INIT_STAGE/work"
		prefix=${server^^}_SERVER
		runuser -u "$server" -- env "${prefix}_CFG_PATH=$INIT_STAGE/work/config" \
			"${prefix}_LOG_PATH=$INIT_STAGE/work/log" \
			"$BIN_DIR/$name" "${init[@]}" --fqdn "$cert_host" >"$WORK/init.log" 2>&1 ||
			error "Could not initialize $name"
		fresh_ini=$INIT_STAGE/work/config/${ini##*/}
		[[ -d $INIT_STAGE/work/config && ! -L $INIT_STAGE/work/config &&
			-f $fresh_ini && ! -L $fresh_ini ]] || error "Initializer did not create $ini"
		CONFIG_PENDING=$(mktemp "$INIT_STAGE/config.XXXXXXXX")
		if [[ $server == xftp ]]; then password=$(openssl rand -hex 32); fi
		while IFS= read -r line || [[ -n $line ]]; do
			line=${line//"$INIT_STAGE/work/config"/"$config_dir"}
			line=${line//"$INIT_STAGE/work/log"/"$data_dir"}
			if [[ $line == "host = $cert_host" ]]; then line="host = $hosts"; fi
			if ((POSTGRES)); then
				case "$server:$line" in
				'smp:store_queues = memory' | 'smp:store_messages = memory' | 'xftp:store_files = memory')
					line="${line%memory}database"
					;;
				esac
			fi
			case "$server:$line" in
			'smp:port = 5223,443' | 'smp:port = 443,5223') line='port = 5223' ;;
			'xftp:[AUTH]')
				printf '%s\n' "$line"
				line="create_password = $password"
				;;
			esac
			printf '%s\n' "$line"
		done <"$fresh_ini" >"$CONFIG_PENDING"
		check_store_ini "$server" "$CONFIG_PENDING"
		grep -Fxq "host = $hosts" "$CONFIG_PENDING" || error "Unexpected transport host in $ini"
		grep -Fxq "port = $port" "$CONFIG_PENDING" || error "Unexpected transport port in $ini"
		grep -Eq '^create_password = [^[:space:]]+$' "$CONFIG_PENDING" ||
			error "Missing creation password in $ini"
		chown "$uid:$gid" "$CONFIG_PENDING"
		mv -Tf -- "$CONFIG_PENDING" "$fresh_ini"
		CONFIG_PENDING=''
	fi
	# Publish the network policy before making the initialized config visible.
	prepare_directory "$dropin" 0 0
	if [[ ! -f $policy ]]; then
		UNIT_PENDING=$(mktemp "$dropin/.network.XXXXXXXX")
		install -m 0644 -- "$candidate" "$UNIT_PENDING"
		ln -T -- "$UNIT_PENDING" "$policy"
		rm -f -- "$UNIT_PENDING"
		UNIT_PENDING=''
		restart=1
	fi
	if [[ -n $INIT_STAGE ]]; then
		chmod 0750 "$INIT_STAGE/work/config"
		# GNU mv rejects a nonempty destination, including concurrent edits.
		mv -Tf -- "$INIT_STAGE/work/config" "$config_dir"
		rm -rf -- "$INIT_STAGE"
		INIT_STAGE=''
	fi
	if [[ ! -f $ini || -L $ini ]] ||
		! grep -Fxq "host = $hosts" "$ini" || ! grep -Fxq "port = $port" "$ini"; then
		error "Existing configuration for $name does not match the requested addresses and port"
	fi
	systemctl daemon-reload
	if systemctl is-active --quiet "$name.service"; then
		active=1
		if ((restart)); then systemctl restart "$name.service"; fi
	else
		systemctl start "$name.service"
	fi
	systemctl is-active --quiet "$name.service" || error "$name did not start"
	# Check the local listener for clearnet and the SOCKS route for onion modes.
	for ((attempt = 0; attempt < 5; attempt++)); do
		if [[ $network == clearnet ]]; then
			if timeout 2s /bin/bash -s -- "$port" 2>/dev/null <<'TCP'
				exec 3<>/dev/tcp/127.0.0.1/"$1"
TCP
			then
				break
			fi
		elif probe_onion "$onion" "$port"; then
			break
		fi
		sleep 2
	done
	if ((attempt == 5)); then
		if ((active == 0)); then systemctl stop "$name.service" || warn "Could not stop $name"; fi
		if [[ $network == clearnet ]]; then error "Could not connect to $name at 127.0.0.1:$port"; fi
		error "Could not connect to $name at $onion:$port through Tor SOCKS on 127.0.0.1:9050"
	fi
	systemctl enable "$name.service"
	log "$name enabled ($network), hosts: $hosts, TCP port: $port"
}

fetch() {
	curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
		--connect-timeout 15 --max-time 300 --retry 2 "${@:3}" "$1" -o "$2"
}

prepare_directory() {
	local directory=$1 user=$2 group=$3
	if [[ -e $directory || -L $directory ]]; then
		[[ -d $directory && ! -L $directory &&
			$(stat -c '%u:%g' -- "$directory") == "$user:$group" ]] ||
			error "Unexpected directory owner or type: $directory"
	else
		install -d -m 0750 -o "$user" -g "$group" -- "$directory"
	fi
}

write_unit() {
	local server=$1 account=$2 name=$3 migration_args=""
	if ((POSTGRES)); then migration_args=" --confirm-migrations up"; fi
	if [[ $server == chat-relay ]]; then
		local database_args="-d $RELAY_DATA/relay"
		if ((POSTGRES)); then
			database_args="--database=$RELAY_PG_URI --schema-prefix=relay --create-schema --yes-migrate"
		fi
		cat <<UNIT
[Unit]
Description=SimpleX Chat relay
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
User=$account
Group=$account
WorkingDirectory=$RELAY_DATA
Environment=HOME=$RELAY_DATA
ExecStart=$BIN_DIR/$name --relay --headless --user-display-name "SimpleX Relay" $database_args --temp-folder $RELAY_DATA
StandardInput=null
UMask=0077
Restart=on-failure
RestartSec=10s
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT
		return
	fi
	cat <<UNIT
[Unit]
Description=SimpleX ${server^^} server
After=network.target

[Service]
Type=simple
User=$account
Group=$account
ExecStart=$BIN_DIR/$name start$migration_args +RTS -N -RTS
KillSignal=SIGINT
TimeoutStopSec=infinity
Restart=on-failure
RestartSec=10s
LimitNOFILE=65535
NoNewPrivileges=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT
}

update_coturn() {
	local dropin=$UNIT_DIR/coturn.service.d guard installed
	guard=$dropin/90-simplex-install.conf
	installed=$(dpkg-query -W -f='${db:Status-Status}' coturn 2>/dev/null) || installed=''
	# The condition on this drop-in blocks startup while the file exists.
	# Keep it across failed installs so a retry still disables the unit.
	if [[ $installed != installed && ! -e $guard && ! -L $guard ]]; then
		prepare_directory "$dropin" 0 0
		UNIT_PENDING=$(mktemp "$dropin/.install.XXXXXXXX")
		printf '[Unit]\nConditionPathExists=!%s\n' "$guard" >"$UNIT_PENDING"
		chmod 0644 "$UNIT_PENDING"
		ln -T -- "$UNIT_PENDING" "$guard"
		rm -f -- "$UNIT_PENDING"
		UNIT_PENDING=''
	fi
	if [[ -e $guard || -L $guard ]]; then
		prepare_directory "$dropin" 0 0
		if [[ ! -f $guard || -L $guard || $(stat -c %u -- "$guard") != 0 ]] ||
			! printf '[Unit]\nConditionPathExists=!%s\n' "$guard" | cmp -s "$guard"; then
			error "Unexpected Coturn install guard: $guard"
		fi
		# Debian's postinst may enable and start the service. Block startup
		# until APT finishes and the unit has been disabled.
		systemctl daemon-reload
	fi
	if [[ $installed != installed ]]; then apt-get -o APT::Update::Error-Mode=any update; fi
	apt-get install --no-remove -o Dpkg::Options::=--force-confold coturn
	if [[ -f $guard ]]; then
		systemctl disable coturn.service
		rm -- "$guard"
		systemctl daemon-reload
		log 'Configure /etc/turnserver.conf before enabling coturn.service'
	fi
}

# Existing deployments can keep root-owned configuration, custom units and drop-ins.
replace_simplexmq() {
	local binary=$1 config=$2 state=$3 unit=$4 ini=${5:-} commit=${6:-}
	local backup needed available directory active=0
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
	if ! cp -a -- "$config" "$state" "$backup/"; then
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
		if [[ -n $ini ]]; then cp -a -- "$backup/${config##*/}/${ini##*/}" "$ini"; fi
		if ((active)); then systemctl start "$unit"; fi
		error "Could not replace $unit; recovery directory: $backup"
	fi
	PENDING=''
	log "Recovery snapshot retained at $backup"
	if ((active)); then
		# A candidate can change persisted state as soon as it starts.
		if ! systemctl start "$unit" || ! sleep 2 || ! systemctl is-active --quiet "$unit"; then
			systemctl stop "$unit"
			error "$unit stopped after failed activation; review state compatibility before restoring $backup"
		fi
	fi
}

server_asset() {
	local suffix=""
	if ((POSTGRES)); then suffix=-postgres; fi
	printf '%s-server%s-ubuntu-24_04-%s\n' "$1" "$suffix" "$2"
}

publish_server() {
	local server=$1 tag=$2 arch=$3 helper=$4 repo=$5 network=$6 public_host=$7 check=$8
	local name="$1-server" unit_name="$1-server" account=$1 data=simplex asset url digest actual banner
	local binary unit uid gid active=0 same=0 mode target options existing=0 current available
	asset=$(server_asset "$server" "$arch")
	case "$server" in
	xftp) data=simplex-xftp ;;
	chat-relay)
		# SimpleX Chat publishes its own asset names and uses a separate unit.
		name=simplex-chat-relay
		unit_name=simplex-relay
		account=relay
		asset="simplex-chat-ubuntu-24_04-${arch/x86-64/x86_64}"
		;;
	esac
	binary=$BIN_DIR/$name
	unit=$UNIT_DIR/$unit_name.service
	if [[ $server == chat-relay ]] && ((! check)); then check_relay_storage; fi

	url="$repo/releases/download/$tag/$asset"
	digest=$(perl "$helper" json-asset-digest "$url" <"$WORK/release.json") ||
		error "Release has no verified asset for $asset"
	[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || error "Missing SHA-256 for $asset"
	for target in "$binary" "$unit"; do
		if [[ -e $target || -L $target ]]; then
			[[ -f $target && ! -L $target && $(stat -c %u -- "$target") == 0 ]] ||
				error "Refusing to use an unexpected destination: $target"
			mode=$(stat -c %a -- "$target")
			(((8#$mode & 022) == 0)) || error "Destination is writable by others: $target"
		fi
	done
	if ((check)); then
		if [[ ! -f $binary ]]; then
			log "$name is not installed; selected release: $tag"
		else
			actual=$(sha256sum -- "$binary")
			if [[ ${actual%% *} == "${digest#sha256:}" ]]; then
				log "$name already matches $tag"
			else
				log "$name differs from the verified $tag binary"
			fi
		fi
		return
	fi
	if [[ -n $network && -f $unit ]]; then
		write_unit "$server" "$account" "$name" | cmp -s "$unit" ||
			error "Use the existing unit to configure $name manually: $unit"
	fi
	if [[ -f $binary ]]; then
		actual=$(sha256sum -- "$binary")
		if [[ ${actual%% *} == "${digest#sha256:}" ]]; then same=1; fi
	fi
	if ((POSTGRES && ! same)) && [[ -n $network || ! -f $unit || ! -f $binary ]] && systemctl is-active --quiet "$unit_name.service"; then
		error "Update active $name without --setup first to preserve the cold snapshot"
	fi
	if [[ $server != chat-relay && -z $network && -f $binary && -f $unit ]]; then
		existing=1
		if ((same)); then
			log "$name already matches $tag"
			return
		fi
		current=$(timeout 15s runuser -u nobody -- "$binary" --version | sed -nE '1s/.* v([0-9]+\.[0-9]+\.[0-9]+)(\.[0-9]+)? .*/\1/p')
		[[ -n $current ]] || error "Could not determine installed version of $name"
		dpkg --compare-versions "$current" le "${tag#v}" || error "Refusing to downgrade $name"
		for target in "$WORK" "$BIN_DIR"; do
			available=$(df -B1 --output=avail "$target" | tail -n 1)
			((available >= 536870912)) || error "Insufficient space to stage $name at $target"
		done
		if ((! POSTGRES)) && [[ $server == smp ]] && dpkg --compare-versions "${tag#v}" ge 7.1.0; then
			if [[ -d /var/opt/simplex/messages ]] ||
				grep -Eq '^[[:space:]]*store_(queues|messages)[[:space:]]*=[[:space:]]*(journal|database)' /etc/opt/simplex/smp-server.ini; then
				error 'SMP requires a separate storage migration before this update'
			fi
		fi
	fi
	if [[ $server != chat-relay ]]; then check_server_storage "$server"; fi
	if ((same == 0)); then
		fetch "$url" "$WORK/download" || error "Download failed for $asset"
		actual=$(sha256sum -- "$WORK/download")
		[[ ${actual%% *} == "${digest#sha256:}" ]] || error "SHA-256 mismatch for $asset"
		PENDING=$(mktemp "$BIN_DIR/.$name.XXXXXXXX")
		install -m 0755 -- "$WORK/download" "$PENDING"
		# Check that the verified build runs on this host before publishing it.
		banner=$(timeout --kill-after=2s 15s runuser -u nobody -- "$PENDING" --version 2>&1) ||
			error "$name cannot run on this host: $banner"
		[[ $banner == *"${tag#v}"* ]] || error "$name did not report $tag"
		if [[ $server == chat-relay ]]; then
			options=$(timeout --kill-after=2s 15s runuser -u nobody -- "$PENDING" --help) ||
				error 'Could not verify relay options'
			[[ $options == *--relay* && $options == *--headless* ]] ||
				error "$tag does not support headless chat relays"
		fi
	fi
	if ((existing)); then
		chown --reference="$binary" "$PENDING"
		chmod --reference="$binary" "$PENDING"
		replace_simplexmq "$binary" "/etc/opt/$data" "/var/opt/$data" "$unit_name.service"
		log "$name $tag installed at $binary"
		return
	fi
	if ! id "$account" >/dev/null 2>&1; then
		useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$account"
	fi
	uid=$(id -u "$account")
	gid=$(id -g "$account")
	[[ $uid != 0 && $gid != 0 && $(id -gn "$account") == "$account" ]] ||
		error "Unexpected service account or group: $account"
	if [[ $server == chat-relay ]]; then
		prepare_directory "$RELAY_DATA" "$uid" "$gid"
	else
		prepare_directory "/etc/opt/$data" "$uid" "$gid"
		prepare_directory "/var/opt/$data" "$uid" "$gid"
		if [[ $server == xftp ]]; then prepare_directory "$XFTP_STORAGE" "$uid" "$gid"; fi
	fi

	if [[ ! -f $unit ]]; then
		UNIT_PENDING=$(mktemp "$UNIT_DIR/.$name.XXXXXXXX")
		write_unit "$server" "$account" "$name" >"$UNIT_PENDING"
		chmod 0644 "$UNIT_PENDING"
		ln -T -- "$UNIT_PENDING" "$unit"
		rm -f -- "$UNIT_PENDING"
		UNIT_PENDING=''
	fi
	systemctl daemon-reload
	if ((same)); then
		log "$name already matches $tag"
		if [[ -n $network ]]; then setup_server "$server" "/etc/opt/$data" "/var/opt/$data" "$uid" "$gid" "$network" "$public_host"; fi
		return
	fi

	if systemctl is-active --quiet "$unit_name.service"; then
		active=1
		[[ -f $binary ]] || error "Active $name has no managed binary at $binary"
	fi
	if [[ -f $binary ]]; then
		PREVIOUS=$(mktemp "$BIN_DIR/.$name.previous.XXXXXXXX")
		ln -fT -- "$binary" "$PREVIOUS"
	fi
	# Cleanup retains the previous inode if interrupted during activation.
	# The explicit rollback below handles a failed systemd restart.
	ACTIVATING=1
	mv -Tf -- "$PENDING" "$binary"
	PENDING=''
	if ((active)) && ! systemctl restart "$unit_name.service"; then
		if ! mv -Tf -- "$PREVIOUS" "$binary"; then
			log "Recovery binary retained at $PREVIOUS"
			PREVIOUS=''
			error "Could not restore $name"
		fi
		PREVIOUS=''
		systemctl restart "$unit_name.service" || error "Previous binary restored, but $name failed to restart"
		error "Update failed; previous $name binary restored"
	fi
	ACTIVATING=0
	if [[ -n $PREVIOUS ]]; then
		rm -f -- "$PREVIOUS"
		PREVIOUS=''
	fi
	log "$name $tag installed at $binary"
	if [[ -n $network ]]; then setup_server "$server" "/etc/opt/$data" "/var/opt/$data" "$uid" "$gid" "$network" "$public_host"; fi
}

# SimpleX renders the static site at startup. Wait for the selected release
# before asking the existing publisher to copy its allowlisted files to Apache.
refresh_apache() {
	local server=$1 version=${2#v} commit=${3:-} data=simplex attempt page
	if [[ $server == xftp ]]; then data=simplex-xftp; fi
	page=/var/opt/$data/www/index.html
	for ((attempt = 0; attempt < 15; attempt++)); do
		systemctl is-active --quiet "$server-server.service" || error "$server-server is not active"
		if grep -Eq -- "<td>${version//./[.]}([.][0-9]+)? / " "$page" 2>/dev/null &&
			{ [[ -z $commit ]] || grep -Fq -- "$commit" "$page"; }; then
			systemctl start "$APACHE_PUBLISH_UNIT" ||
				error "Apache publication failed; inspect journalctl -u $APACHE_PUBLISH_UNIT"
			log "Published generated SimpleX pages for Apache after checking $server-server"
			return
		fi
		sleep 1
	done
	error "The generated $server-server page does not show $version"
}

# The compiler and upstream build hooks run with a transient, unprivileged
# identity. Keep services running during the build and cap its resource use.
build_master() {
	local build_only=$1 publish=$2 commit remote_ref server binary data ini artifact banner version digest record
	local build_dir=/var/lib/private/simplexmq-build
	local -a servers=("${@:3}") targets=() updates=()
	local -A versions=()

	require_cmd git
	read -r commit remote_ref < <(timeout 60s git -C / ls-remote --exit-code "$REPO.git" refs/heads/master) ||
		error 'Could not resolve SimpleXMQ master'
	[[ $commit =~ ^[0-9a-f]{40}$ && $remote_ref == refs/heads/master ]] ||
		error 'Unexpected SimpleXMQ master reference'
	for server in "${servers[@]}"; do
		binary=$BIN_DIR/$server-server
		record=/var/lib/simplexmq-$server-postgresql-revision
		if ((build_only)); then
			targets+=("exe:$server-server")
			updates+=("$server")
			continue
		fi
		[[ -f $binary && ! -L $binary && -f $UNIT_DIR/$server-server.service ]] ||
			error "Master activation requires an installed $server-server"
		banner=$(timeout 15s runuser -u nobody -- "$binary" --version) ||
			error "Could not determine the installed build of $server-server"
		digest=$(sha256sum <"$binary")
		if [[ $banner == *" / ${commit:0:7}" ]] &&
			{ ((! POSTGRES)) || [[ -f $record && ! -L $record && $(<"$record") == "$commit ${digest%% *}" ]]; }; then
			version=$(sed -nE '1s/.* v([0-9]+([.][0-9]+){2,3}) .*/\1/p' <<<"$banner")
			[[ -n $version ]] || error "Unexpected version banner for $server-server"
			if ((publish)); then refresh_apache "$server" "$version" "$commit"; fi
		else
			targets+=("exe:$server-server")
			updates+=("$server")
		fi
	done
	if ((${#targets[@]} == 0)); then
		log "Selected binaries already match master at $commit"
		return
	fi

	(($(df -B1 --output=avail /var/lib | tail -n 1) >= 10737418240)) ||
		error 'SimpleXMQ source builds require at least 10 GiB of free space'
	local command_name
	for command_name in curl pkg-config systemd-run; do require_cmd "$command_name"; done
	ensure_packages \
		build-essential ca-certificates xz-utils libffi-dev \
		libgmp-dev libncurses-dev zlib1g-dev libnuma-dev libssl-dev
	local toolchain=${runtime_script%/*}/ghcup-build
	if [[ $runtime_script == *.bash ]]; then toolchain+=.bash; fi
	# shellcheck disable=SC2016 # The transient service expands its own environment.
	systemd-run --unit=simplexmq-build --wait --collect --expand-environment=no \
		-p "LoadCredential=ghcup-build:$toolchain" \
		--property=DynamicUser=yes --property=StateDirectory=simplexmq-build \
		--property=ProtectSystem=strict --property=ProtectHome=yes \
		--property=ExecPaths=/var/lib/simplexmq-build \
		--property=PrivateTmp=yes --property=PrivateDevices=yes \
		--property=MemoryHigh=1800M --property=MemoryMax=2200M \
		--property=CPUQuota=100% --property=CPUWeight=10 --property=TasksMax=96 --property=Nice=15 \
		--property=RuntimeMaxSec=3h /bin/bash -euo pipefail -c '
			export HOME="$STATE_DIRECTORY" CABAL_DIR="$STATE_DIRECTORY/cabal" LC_ALL=C
			# Keep compiler temporaries on disk with the build state.
			export TMPDIR="$STATE_DIRECTORY/tmp"
			mkdir -p "$TMPDIR"
			cd "$STATE_DIRECTORY"
			repo=$1 commit=$2 postgres=$3
			ghc_version=$4 cabal_version=$5
			shift 5
			if [[ ! -d src/.git ]]; then git init -q src; fi
			cd src
			git fetch --no-tags --depth=1 "$repo" "$commit"
			git checkout --detach "$commit"
			[[ $(git rev-parse HEAD) == "$commit" ]]
			# Git metadata used in version banners is not a Cabal source input.
			# Keep the package store, but rebuild project objects for this checkout.
			build=$(mktemp -d "$STATE_DIRECTORY/build.${commit:0:12}.XXXXXXXX")
			trap '\''rm -rf -- "$build"'\'' EXIT
			source "$CREDENTIALS_DIRECTORY/ghcup-build"
			prepare_haskell_toolchain "$ghc_version" "$cabal_version"
			git submodule update --init --recursive --depth 1
			if ((postgres)); then
				# Cabal fetches source-repository packages even when unused.
				sed -E "/^source-repository-package$/ {N; N; /location: https:\/\/github[.]com\/simplex-chat\/(direct-sqlcipher|sqlcipher-simple)[.]git$/ {N; d;};}" \
					cabal.project >cabal.project.build
				printf "\npackage simplexmq\n    flags: +server_postgres +client_postgres\n" >>cabal.project.build
			else
				# Use the exact dependency and gitlink from upstream. A recursive
				# clone pulls legacy SQLCipher history rejected by Kicksecure.
				sqlcipher_repo=https://github.com/simplex-chat/direct-sqlcipher.git
				sqlcipher_dep="$STATE_DIRECTORY/direct-sqlcipher"
				if [[ ! -d $sqlcipher_dep/.git ]]; then git init -q "$sqlcipher_dep"; fi
				dependency=$(sed -n "/location:.*direct-sqlcipher[.]git/{n;s/^[[:space:]]*tag:[[:space:]]*//;p;}" cabal.project)
				[[ $dependency =~ ^[0-9a-f]{40}$ ]]
				git -C "$sqlcipher_dep" fetch --no-tags --depth=1 "$sqlcipher_repo" "$dependency"
				git -C "$sqlcipher_dep" checkout --detach "$dependency"
				gitlink=$(git -C "$sqlcipher_dep" rev-parse HEAD:sqlcipher)
				[[ $gitlink =~ ^[0-9a-f]{40}$ ]]
				[[ -d $sqlcipher_dep/sqlcipher/.git ]] || git init -q "$sqlcipher_dep/sqlcipher"
				git -C "$sqlcipher_dep/sqlcipher" fetch --no-tags --depth=1 https://github.com/sqlcipher/sqlcipher.git "$gitlink"
				git -C "$sqlcipher_dep/sqlcipher" checkout --detach "$gitlink"
				sed -E "/^packages: [.]$/s|$| ../direct-sqlcipher|; /^source-repository-package$/ {N; N; /location: https:\/\/github[.]com\/simplex-chat\/direct-sqlcipher[.]git$/ {N; d;};}" \
					cabal.project >cabal.project.build
				grep -Fxq "packages: . ../direct-sqlcipher" cabal.project.build
			fi
			if [[ ! -f $CABAL_DIR/config ]]; then "$cabal" user-config init; fi
			sed -i "s|http://hackage.haskell.org/|https://hackage.haskell.org/|" "$CABAL_DIR/config"
			"$cabal" update --project-file=cabal.project.build
			# Limit GHC heap growth without passing RTS flags to build probes.
			mkdir -p "$STATE_DIRECTORY/bin"
			printf "%s\n" "#!/bin/sh" "exec \"$ghc\" +RTS -A4m -c -M1400m -RTS \"\$@\"" \
				>"$STATE_DIRECTORY/bin/ghc"
			chmod 0755 "$STATE_DIRECTORY/bin/ghc"
			"$cabal" build --builddir="$build" --project-file=cabal.project.build --with-compiler="$STATE_DIRECTORY/bin/ghc" \
				-j1 --disable-optimization "$@"
			if ((postgres)); then
				jq -e '\''
					[."install-plan"[] | select(."pkg-name" == "simplexmq")] |
					length > 0 and all(.[]; .flags.server_postgres == true and .flags.client_postgres == true)
				'\'' "$build/cache/plan.json" >/dev/null || { echo "SimpleXMQ PostgreSQL plan mismatch" >&2; exit 1; }
			fi
			for target in "$@"; do
				binary=$("$cabal" list-bin -v0 --builddir="$build" --project-file=cabal.project.build --with-compiler="$STATE_DIRECTORY/bin/ghc" --disable-optimization "$target" | tail -n 1)
				[[ -n $binary && $(realpath -e -- "$binary") == "$(realpath -e -- "$build")/"* && -x $binary ]]
				install -m 0755 "$binary" "$STATE_DIRECTORY/${target#exe:}"
			done
		' build "$REPO.git" "$commit" "$POSTGRES" "$MASTER_GHC_VERSION" "$MASTER_CABAL_VERSION" "${targets[@]}" ||
		error 'Master build failed. See journalctl -u simplexmq-build.service'

	# Validate every artifact before stopping either service.
	for server in "${updates[@]}"; do
		artifact=$build_dir/$server-server
		[[ -f $artifact && ! -L $artifact ]] || error "Missing build artifact for $server-server"
		install -m 0755 -- "$artifact" "$WORK/$server-server"
		chmod 0711 "$WORK"
		banner=$(timeout 15s runuser -u nobody -- "$WORK/$server-server" --version) ||
			error "Could not run the built $server-server"
		[[ $banner == *" / ${commit:0:7}" ]] || error "Build commit mismatch for $server-server"
		version=$(sed -nE '1s/.* v([0-9]+([.][0-9]+){2,3}) .*/\1/p' <<<"$banner")
		[[ -n $version ]] || error "Unexpected version banner for $server-server"
		versions[$server]=$version
	done
	if ((build_only)); then
		log "Built and verified SimpleXMQ $commit"
		return
	fi

	for server in "${updates[@]}"; do
		binary=$BIN_DIR/$server-server
		data=simplex
		ini='smp-server.ini'
		if [[ $server == xftp ]]; then
			data=simplex-xftp
			ini='file-server.ini'
		fi
		[[ -f $binary && ! -L $binary && -f $UNIT_DIR/$server-server.service ]] ||
			error "Master activation requires an installed $server-server"
		check_server_storage "$server"
		if ((! POSTGRES)) && [[ $server == smp ]] && { [[ -d /var/opt/simplex/messages ]] ||
			grep -Eq '^[[:space:]]*store_(queues|messages)[[:space:]]*=[[:space:]]*(journal|database)' "/etc/opt/$data/$ini"; }; then
			error 'SMP requires a separate storage migration review'
		fi
		PENDING=$(mktemp "$BIN_DIR/.$server-server.XXXXXXXX")
		install -- "$WORK/$server-server" "$PENDING"
		chown --reference="$binary" "$PENDING"
		chmod --reference="$binary" "$PENDING"
		replace_simplexmq "$binary" "/etc/opt/$data" "/var/opt/$data" "$server-server.service" "/etc/opt/$data/$ini" "$commit"
		if ((POSTGRES)); then
			digest=$(sha256sum <"$binary")
			record=$(mktemp /var/lib/.simplexmq-revision.XXXXXXXX)
			printf '%s %s\n' "$commit" "${digest%% *}" >"$record"
			mv -Tf -- "$record" "/var/lib/simplexmq-$server-postgresql-revision"
		fi
		if ((publish)); then refresh_apache "$server" "${versions[$server]}" "$commit"; fi
	done
}

check_relay_storage() {
	local unit=$UNIT_DIR/simplex-relay.service binary=$BIN_DIR/simplex-chat-relay exec_start options
	if [[ -e $unit || -L $unit ]]; then
		exec_start=$(systemctl show -p ExecStart --value simplex-relay.service)
		if ((POSTGRES)); then
			[[ $exec_start == *"--database=$RELAY_PG_URI "* &&
				$exec_start == *"--schema-prefix=relay "* && $exec_start == *"--yes-migrate"* ]] ||
				error 'Expected the managed PostgreSQL Relay arguments in ExecStart'
		elif [[ $exec_start == *--schema-prefix* || $exec_start == *postgresql:* ]]; then
			error 'Use --postgresql for this Relay'
		fi
	fi
	if [[ -x $binary ]]; then
		options=$(timeout --kill-after=2s 15s runuser -u nobody -- "$binary" --help) ||
			error 'Could not verify the installed Relay backend'
		if ((POSTGRES)) && [[ $options != *--schema-prefix* ]]; then
			error 'The installed SQLite Relay requires a separate data migration'
		elif ((! POSTGRES)) && [[ $options == *--schema-prefix* ]]; then
			error 'Use --postgresql for the installed PostgreSQL Relay'
		fi
	fi
	if ((POSTGRES)); then
		local file
		for file in "$RELAY_DATA"/relay_*.db*; do
			[[ ! -e $file && ! -L $file ]] || error 'Relay SQLite state requires a separate migration'
		done
	fi
}

# Restore only the Relay schemas into a disposable local cluster.
rehearse_relay_postgres() {
	local staged=$1 backup=$2 check=$3 pg_bin=$4
	local socket=$check/socket
	runuser -u relay -- pg_dump -w -Fc --strict-names --lock-wait-timeout=15s -d "$RELAY_PG_URI" \
		--schema=relay_chat_schema --schema=relay_agent_schema >"$backup/relay.dump"
	install -d -m 0700 -o relay -g relay "$socket"
	runuser -u relay -- "$pg_bin/initdb" -D "$check/db" --auth-local=peer --auth-host=reject \
		--locale=C.UTF-8 >"$backup/initdb.log" 2>&1
	runuser -u relay -- "$pg_bin/pg_ctl" -D "$check/db" -l "$check/postgresql.log" \
		-o "-c listen_addresses= -k $socket" -w start
	local uri="postgresql://relay@/$RELAY_PG_DATABASE?host=$socket"
	runuser -u relay -- "$pg_bin/createdb" -w -h "$socket" "$RELAY_PG_DATABASE"
	runuser -u relay -- pg_restore -w --exit-on-error --no-owner --no-acl -d "$uri" <"$backup/relay.dump"
	systemd-run --quiet --wait --collect --pipe -p User=relay -p PrivateNetwork=yes -p ProtectSystem=strict \
		-p "ReadWritePaths=$check" /usr/bin/timeout --kill-after=5s 60s "$staged" --maintenance --yes-migrate --execute /help \
		-d "$uri" --schema-prefix=relay --temp-folder "$check" </dev/null >"$backup/offline-migration.log" 2>&1 ||
		error "PostgreSQL Relay rehearsal failed. See $backup/offline-migration.log"
	runuser -u relay -- "$pg_bin/pg_ctl" -D "$check/db" -m fast -w stop
}

record_relay_revision() {
	local binary=$1 commit=$2 backend=$3 revision=$4 digest
	digest=$(sha256sum <"$binary")
	printf '%s %s %s %s %s\n' "$commit" "${digest%% *}" "$MASTER_GHC_VERSION" "$MASTER_CABAL_VERSION" "$backend" >"$WORK/relay-installed-revision"
	install -m 0600 "$WORK/relay-installed-revision" "$revision"
}

build_relay_master() (
	local build_only=$1 binary=$BIN_DIR/simplex-chat-relay unit=simplex-relay.service
	local state=/var/lib/private/simplex-relay-build commit ref digest candidate installed expected
	local revision=/var/lib/simplex-relay-installed-revision
	local backup='' check='' staged='' override='' stopped=0 activated=0
	local pg_bin='' backend=sqlite probe=relay fresh=0 unit_pending=''
	if ((POSTGRES)); then backend=postgresql; fi
	trap '
		rm -f -- "$staged" "$unit_pending"
		if [[ -n $pg_bin && -n $check && -f $check/db/postmaster.pid ]]; then
			if ! runuser -u relay -- "$pg_bin/pg_ctl" -D "$check/db" -m fast -w stop; then
				warn "PostgreSQL rehearsal directory retained at $check"
				check=""
			fi
		fi
		if [[ -n $check ]]; then rm -rf -- "$check"; fi
		if [[ -n $override ]]; then rm -f -- "$override"; systemctl daemon-reload; fi
		if [[ $stopped == 1 && $activated == 0 ]]; then systemctl start "$unit"; fi
	' EXIT

	if ((! build_only)); then check_relay_storage; fi
	if [[ ! -x $binary || ! -f $UNIT_DIR/$unit ]]; then
		((POSTGRES)) || error 'Expected an existing Chat Relay installation'
		if ((! build_only)); then
			[[ ! -e $binary && ! -L $binary && ! -e $UNIT_DIR/$unit && ! -L $UNIT_DIR/$unit ]] ||
				error 'Incomplete Relay installation. Review the existing files first'
			fresh=1
		fi
	fi
	if ! id relay >/dev/null 2>&1; then probe=nobody; fi
	for command_name in git curl systemd-run; do require_cmd "$command_name"; done
	read -r commit ref < <(timeout 60s git -C / ls-remote --exit-code "$CHAT_REPO.git" refs/heads/master) ||
		error 'Could not resolve SimpleX Chat master'
	[[ $commit =~ ^[0-9a-f]{40}$ && $ref == refs/heads/master ]] || error 'Unexpected SimpleX Chat master reference'
	if ((! build_only && ! fresh)); then
		digest=$(sha256sum <"$binary")
		expected="$commit ${digest%% *} $MASTER_GHC_VERSION $MASTER_CABAL_VERSION"
		if [[ -f $revision ]]; then
			installed=$(<"$revision")
			if [[ $installed == "$expected $backend" || ($backend == sqlite && $installed == "$expected") ]]; then
				log "Chat Relay already matches master at $commit"
				return 0
			fi
		fi
	fi
	(($(df -B1 --output=avail /var/lib | tail -n 1) >= 10737418240)) ||
		error 'Chat Relay builds require at least 10 GiB of free space'
	ensure_packages build-essential ca-certificates xz-utils libffi-dev libgmp-dev libncurses-dev libnuma-dev libssl-dev zlib1g-dev
	local toolchain=${runtime_script%/*}/ghcup-build
	if [[ $runtime_script == *.bash ]]; then toolchain+=.bash; fi
	# shellcheck disable=SC2016 # Expanded inside the transient service.
	systemd-run --unit=simplex-relay-build --wait --collect --expand-environment=no \
		-p "LoadCredential=ghcup-build:$toolchain" \
		-p DynamicUser=yes -p StateDirectory=simplex-relay-build -p StateDirectoryMode=0700 \
		-p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
		-p ExecPaths=/var/lib/simplex-relay-build -p CPUQuota=100% -p Nice=15 \
		-p MemoryMax=5G -p MemorySwapMax=0 -p OOMPolicy=kill -p RuntimeMaxSec=3h \
		/bin/bash -euo pipefail -c '
			export HOME="$STATE_DIRECTORY" CABAL_DIR="$STATE_DIRECTORY/cabal" LC_ALL=C.UTF-8
			unset GHCRTS
			work=$(mktemp -d "$STATE_DIRECTORY/src.XXXXXXXX")
			trap '\''rm -rf -- "$work"'\'' EXIT
			export TMPDIR="$work/tmp"
			mkdir "$TMPDIR"
			source "$CREDENTIALS_DIRECTORY/ghcup-build"
			prepare_haskell_toolchain "$3" "$4"
			cd "$work"
			git init -q
			git fetch --depth=1 --no-tags "$1" "$2"
			git checkout --detach "$2"
			[[ $(git rev-parse HEAD) == "$2" ]]
			if (( $5 )); then
				sed -E "/^source-repository-package$/ {N; N; /location: https:\/\/github[.]com\/simplex-chat\/(direct-sqlcipher|sqlcipher-simple)[.]git$/ {N; d;};}" \
					cabal.project >cabal.project.build
				printf "\npackage simplex-chat\n    flags: +client_postgres\n\npackage simplexmq\n    flags: +client_postgres\n" >>cabal.project.build
			else
				# Fetch the pinned native dependency without unrelated legacy history.
				dep=$(sed -n "/location:.*direct-sqlcipher[.]git/{n;s/^[[:space:]]*tag:[[:space:]]*//;p;}" cabal.project)
				[[ $dep =~ ^[0-9a-f]{40}$ ]]
				git init -q sqlcipher-dep
				git -C sqlcipher-dep fetch --depth=1 --no-tags https://github.com/simplex-chat/direct-sqlcipher.git "$dep"
				git -C sqlcipher-dep checkout --detach "$dep"
				gitlink=$(git -C sqlcipher-dep rev-parse HEAD:sqlcipher)
				[[ $gitlink =~ ^[0-9a-f]{40}$ ]]
				git init -q sqlcipher-dep/sqlcipher
				git -C sqlcipher-dep/sqlcipher fetch --depth=1 --no-tags https://github.com/sqlcipher/sqlcipher.git "$gitlink"
				git -C sqlcipher-dep/sqlcipher checkout --detach "$gitlink"
				sed -E "/^packages: [.]$/s|$| sqlcipher-dep|; /^source-repository-package$/ {N; N; /location: https:\/\/github[.]com\/simplex-chat\/direct-sqlcipher[.]git$/ {N; d;};}" cabal.project >cabal.project.build
				grep -Fxq "packages: . sqlcipher-dep" cabal.project.build
			fi
			if [[ ! -f $CABAL_DIR/config ]]; then "$cabal" user-config init; fi
			sed -i "s|http://hackage.haskell.org/|https://hackage.haskell.org/|" "$CABAL_DIR/config"
			opts=(--project-file=cabal.project.build --with-compiler="$ghc" --disable-optimization)
			"$cabal" update --project-file=cabal.project.build
			"$cabal" build "${opts[@]}" -j1 exe:simplex-chat
			bin=$("$cabal" list-bin -v0 "${opts[@]}" exe:simplex-chat | tail -n 1)
			[[ -n $bin && $(realpath -e -- "$bin") == "$(realpath -e -- "$work/dist-newstyle")/"* && -x $bin ]]
			install -m 0755 "$bin" "$work/candidate"
			mv -fT "$work/candidate" "$STATE_DIRECTORY/candidate"
			printf "%s\n" "$2" >"$STATE_DIRECTORY/revision"
		' build "$CHAT_REPO.git" "$commit" "$MASTER_GHC_VERSION" "$MASTER_CABAL_VERSION" "$POSTGRES" ||
		error 'Chat Relay build failed. See journalctl -u simplex-relay-build.service'
	candidate=$state/candidate
	[[ -f $candidate && ! -L $candidate && $(<"$state/revision") == "$commit" ]] || error 'Missing verified relay candidate'
	staged=$(mktemp "$BIN_DIR/.simplex-chat-relay.XXXXXXXX")
	install -m 0755 "$candidate" "$staged"
	runuser -u "$probe" -- "$staged" --help >"$WORK/relay-options"
	local option
	for option in --relay --headless --relay-address-server --relay-web-domain --relay-web-dir --relay-web-cors-file --relay-web-interval --relay-web-item-count --server --temp-folder --log-level --maintenance --yes-migrate; do
		grep -Fq -- "$option" "$WORK/relay-options" || error "Candidate lacks $option"
	done
	if ((POSTGRES)); then
		grep -Fq -- --schema-prefix "$WORK/relay-options" || error 'Candidate lacks PostgreSQL support'
	fi
	runuser -u "$probe" -- "$staged" --version | sed -n '1p'
	if ((build_only)); then return 0; fi

	if ((POSTGRES)); then
		ensure_packages postgresql-client
		require_cmd psql
		if [[ $probe == nobody ]]; then
			useradd --system --user-group --no-create-home --shell /usr/sbin/nologin relay
		fi
		[[ $(id -u relay) != 0 && $(id -g relay) != 0 && $(id -gn relay) == relay ]] ||
			error 'Unexpected Relay service account or group'
		local owner
		owner=$(runuser -u relay -- psql -XAtw -d "$RELAY_PG_URI" -c \
			'SELECT pg_catalog.pg_get_userbyid(datdba) FROM pg_catalog.pg_database WHERE datname = current_database()')
		[[ $owner == relay ]] || error 'Expected a dedicated simplex_relay database owned by relay'
		if ((fresh)); then
			prepare_directory "$RELAY_DATA" "$(id -u relay)" "$(id -g relay)"
			unit_pending=$(mktemp "$UNIT_DIR/.simplex-relay.XXXXXXXX")
			write_unit chat-relay relay simplex-chat-relay >"$unit_pending"
			chmod 0644 "$unit_pending"
			ln -T -- "$staged" "$binary"
			if ! ln -T -- "$unit_pending" "$UNIT_DIR/$unit"; then
				rm -f -- "$binary"
				error 'Could not publish the PostgreSQL Relay unit'
			fi
			systemctl daemon-reload
			record_relay_revision "$binary" "$commit" "$backend" "$revision"
			log 'Installed PostgreSQL Chat Relay. The new service is disabled'
			return 0
		fi
		local pg_version
		pg_version=$(runuser -u relay -- psql -XAtw -d "$RELAY_PG_URI" -c 'SHOW server_version_num')
		[[ $pg_version =~ ^[0-9]{6}$ ]] || error 'Unexpected PostgreSQL server version'
		pg_bin=/usr/lib/postgresql/${pg_version:0:2}/bin
		for command_name in initdb pg_ctl createdb; do
			[[ -x $pg_bin/$command_name ]] || error "Missing PostgreSQL rehearsal tool: $pg_bin/$command_name"
		done
		for command_name in pg_dump pg_restore; do require_cmd "$command_name"; done
	fi
	systemctl is-active --quiet "$unit" || error 'Expected an active Chat Relay service'
	for command_name in rsync lsof; do require_cmd "$command_name"; done
	if ((! POSTGRES)); then require_cmd python3; fi
	backup=$(mktemp -d /root/simplex-relay-master.XXXXXXXX)
	cp -a -- "$binary" "$UNIT_DIR/$unit" "$backup/"
	log "Chat Relay recovery snapshot: $backup"
	systemctl stop "$unit"
	stopped=1
	[[ $(systemctl show "$unit" -p MainPID --value) == 0 ]] || error 'Relay process is still running'
	if lsof +D "$RELAY_DATA" >"$backup/open-files" 2>&1; then error 'Relay state is still in use'; fi
	rsync -aHAX "$RELAY_DATA/" "$backup/state/"
	local snapshot_diff
	snapshot_diff=$(rsync -aHAXnci --delete "$RELAY_DATA/" "$backup/state/")
	[[ -z $snapshot_diff ]] ||
		error 'Relay snapshot verification failed'
	check=$(mktemp -d /var/opt/.simplex-relay-check.XXXXXXXX)
	if ((POSTGRES)); then
		chown relay:relay "$check"
		rehearse_relay_postgres "$staged" "$backup" "$check" "$pg_bin"
	else
		rsync -aHAX "$backup/state/" "$check/"
		chown relay:relay "$check"
		systemd-run --quiet --wait --collect --pipe -p User=relay -p PrivateNetwork=yes -p ProtectSystem=strict \
			-p "ReadWritePaths=$check" /usr/bin/timeout 60s "$staged" --maintenance --yes-migrate --execute /help \
			-d "$check/relay" --temp-folder "$check" </dev/null >"$backup/offline-migration.log" 2>&1 ||
			error "Relay migration rehearsal failed. See $backup/offline-migration.log"
		local migration_check=${runtime_script%/*}/simplex-relay-check
		if [[ $runtime_script == *.bash ]]; then migration_check+=.py; fi
		python3 "$migration_check" "$backup/state" "$check"
		local dropins=/run/systemd/system/$unit.d exec_line
		exec_line=$(grep '^ExecStart=' "$UNIT_DIR/$unit")
		[[ $exec_line == "ExecStart=$binary "* && $exec_line != *$'\n'* ]] ||
			error 'Unexpected Relay ExecStart'
		mkdir -p "$dropins"
		override=$(mktemp "$dropins/99-update-migrations.XXXXXXXX.conf")
		printf '[Service]\nExecStart=\n%s --yes-migrate\n' "$exec_line" >"$override"
		systemctl daemon-reload
	fi
	chown --reference="$binary" "$staged"
	chmod --reference="$binary" "$staged"
	mv -fT "$staged" "$binary"
	activated=1
	if ! systemctl start "$unit" || ! sleep 5 || ! systemctl is-active --quiet "$unit" ||
		[[ $(systemctl show "$unit" -p NRestarts --value) != 0 ]]; then
		systemctl stop "$unit"
		error "Relay stopped after failed activation; review state before restoring $backup"
	fi
	record_relay_revision "$binary" "$commit" "$backend" "$revision"
	log "Installed Chat Relay master at $commit"
)

main() {
	local page=1 refresh=0 check=0 master=0 build_only=0
	local selection=${1:-} requested='' network='' public_host='' endpoint tag arch script_dir helper command_name server
	local repo=$REPO label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
	local -a arguments=("$@") servers
	case "$selection" in
	'' | --help | -h)
		usage
		return
		;;
	smp | xftp | chat-relay | webrtc) servers=("$selection") ;;
	all) servers=(smp xftp) ;;
	*)
		usage >&2
		return 2
		;;
	esac
	shift
	while (($#)); do
		case "$1" in
		--setup-clearnet | --setup-tor | --setup-dual)
			[[ -z $network ]] || error 'Select only one network setup mode'
			network=${1#--setup-}
			if [[ $network != tor ]]; then
				public_host=${2:-}
				public_host=${public_host,,}
				[[ ${#public_host} -le 253 && $public_host =~ ^($label\.)+$label$ && $public_host != *.onion ]] ||
					error "$1 requires a public DNS hostname"
				shift
			fi
			;;
		--postgresql) POSTGRES=1 ;;
		--build-master) master=1 ;;
		--build-only) build_only=1 ;;
		--check) check=1 ;;
		--refresh-apache) refresh=1 ;;
		--version)
			if [[ -n $requested || ! ${2:-} =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
				usage >&2
				return 2
			fi
			requested=$2
			shift
			;;
		-h | --help)
			usage
			return
			;;
		*)
			usage >&2
			return 2
			;;
		esac
		shift
	done
	if ((POSTGRES)) && [[ $selection == webrtc ]]; then
		error '--postgresql does not apply to WebRTC'
	fi
	if ((POSTGRES)) && [[ $selection == chat-relay ]]; then
		if ((check)) || [[ -n $requested ]]; then
			error 'PostgreSQL Chat Relay requires a master build. Release digest checks and --version are unavailable'
		fi
		master=1
	fi
	if [[ -n $network && ($selection == chat-relay || $selection == webrtc) ]]; then
		error 'Network setup options apply to SMP and XFTP only'
	fi
	if [[ $selection == webrtc && -n $requested ]]; then
		error 'WebRTC follows APT; --version applies to SimpleX binaries only'
	fi

	if ((build_only && ! master)); then error '--build-only requires --build-master'; fi
	if ((master)); then
		if ((check)) || [[ -n $network || -n $requested || $selection == webrtc ]]; then
			error '--build-master requires an existing SimpleX deployment'
		fi
		if ((! build_only && ! POSTGRES)) && [[ $selection != chat-relay ]]; then refresh=1; fi
	fi

	if ((refresh)) && [[ -n $network || $selection == chat-relay || $selection == webrtc ]]; then
		error '--refresh-apache applies only to existing SMP and XFTP deployments'
	fi

	if ((check)) && { ((refresh)) || [[ -n $network || $selection == webrtc ]]; }; then
		error '--check applies to SimpleX binaries and cannot be combined with setup or publication'
	fi

	# shellcheck disable=SC1091 # System-provided distribution metadata.
	source /etc/os-release
	if [[ ${ID:-} != debian || ! ${VERSION_ID:-} =~ ^[0-9]+$ ]] || ((VERSION_ID < 13)); then
		error 'Debian 13 or newer is required'
	fi
	case "$(dpkg --print-architecture)" in
	amd64) arch=x86-64 ;;
	arm64) arch=aarch64 ;;
	*) error 'Supported Debian architectures are amd64 and arm64' ;;
	esac
	if ((! check)) && [[ $EUID != 0 ]]; then
		exec /usr/bin/sudo -- /bin/bash "$(readlink -f -- "${BASH_SOURCE[0]}")" "${arguments[@]}"
	fi
	umask 077
	trap cleanup EXIT
	trap 'exit 1' HUP INT TERM
	if ((check)); then
		for command_name in curl perl sha256sum; do
			command -v "$command_name" >/dev/null || error "Missing command: $command_name"
		done
	else
		require_cmd flock
		exec 9>/run/update-simplex-servers.lock
		flock -n 9 || error 'Another SimpleX update is running'
		exec 8>/run/lock/simplex-update.lock
		flock -n 8 || error 'Another SimpleX update is running'
		if [[ $selection == webrtc ]]; then
			require_cmd systemctl
			require_cmd cmp
			update_coturn
			return
		fi
		for command_name in curl perl sha256sum runuser useradd systemctl cmp timeout; do
			require_cmd "$command_name"
		done
		if ((! build_only)) && [[ $selection != chat-relay ]]; then
			for server in "${servers[@]}"; do check_server_storage "$server"; done
		fi
		if ((POSTGRES)); then
			ensure_packages libpq5
			if ((master)); then
				require_cmd jq
				ensure_packages libpq-dev
			fi
			if [[ -n $network ]]; then
				ensure_packages postgresql-client
				require_cmd psql
			fi
			warn 'Back up PostgreSQL separately. Local recovery snapshots exclude database contents.'
		fi
		if [[ -n $network ]]; then require_cmd openssl; fi
		if [[ $network == tor || $network == dual ]]; then require_cmd tor; fi
		ensure_packages ca-certificates libgmp10 libssl3t64 zlib1g
	fi
	if ((refresh)); then
		[[ $(systemctl show -p LoadState --value "$APACHE_PUBLISH_UNIT") == loaded ]] ||
			error "Missing Apache publication unit: $APACHE_PUBLISH_UNIT"
		for server in "${servers[@]}"; do
			if [[ ! -f $BIN_DIR/$server-server || ! -f $UNIT_DIR/$server-server.service ]] ||
				! systemctl is-active --quiet "$server-server.service"; then
				error "Expected an existing active $server-server installation"
			fi
		done
	fi
	if ((master)); then
		WORK=$(mktemp -d /tmp/update-simplex-servers.XXXXXXXX)
		if [[ $selection != chat-relay ]]; then build_master "$build_only" "$refresh" "${servers[@]}"; fi
		if [[ $selection == all || $selection == chat-relay ]]; then build_relay_master "$build_only"; fi
		return
	fi
	if [[ $network == tor ]]; then
		[[ -f /sys/fs/cgroup/cgroup.controllers ]] || error 'systemd IP filtering requires cgroup v2'
	fi
	if [[ $network == tor || $network == dual ]]; then
		[[ -f $TOR_CONFIG && ! -L $TOR_CONFIG && $(stat -c %u -- "$TOR_CONFIG") == 0 ]] ||
			error "Expected a regular root-owned Tor configuration at $TOR_CONFIG"
		[[ -r /usr/share/tor/tor-service-defaults-torrc ]] || error 'Install the Debian tor package first'
		[[ $(systemctl show -p LoadState --value "$TOR_UNIT") == loaded ]] ||
			error "Missing Debian Tor unit: $TOR_UNIT"
	fi
	script_dir=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
	helper=$script_dir/release-verify
	if [[ ! -f $helper ]]; then helper=$script_dir/../scripts/release-verify.pl; fi
	[[ -f $helper ]] || error 'Missing release-verify helper'
	WORK=$(mktemp -d /tmp/update-simplex-servers.XXXXXXXX)

	if [[ $selection == chat-relay ]]; then repo=$CHAT_REPO; fi
	endpoint=https://api.github.com/repos/${repo#https://github.com/}/releases
	if [[ $selection == chat-relay ]]; then
		if [[ -n $requested ]]; then endpoint+=/tags/$requested; else endpoint+=/latest; fi
		fetch "$endpoint" "$WORK/release.json" || error 'Could not fetch SimpleX Chat release metadata'
	else
		while :; do
			fetch "$endpoint?per_page=100&page=$page" "$WORK/release-page.$page" \
				-D "$WORK/release-headers" || error "Could not fetch SimpleXMQ release page $page"
			grep -Eiq '^link:.*rel="next"' "$WORK/release-headers" || break
			((page < 100)) || error 'Unexpected number of SimpleXMQ release pages'
			((page += 1))
		done
		local -a choose=(json-simplexmq-release)
		if [[ -n $requested ]]; then choose+=("$requested"); fi
		perl "$helper" "${choose[@]}" -- "$WORK"/release-page.* >"$WORK/release.json" ||
			error 'Could not select an eligible SimpleXMQ release'
	fi
	tag=$(perl "$helper" json-tag <"$WORK/release.json") || error 'Invalid release metadata'
	[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && (-z $requested || $tag == "$requested") ]] ||
		error 'Expected a stable SimpleX release tag'
	for server in "${servers[@]}"; do
		publish_server "$server" "$tag" "$arch" "$helper" "$repo" "$network" "$public_host" "$check"
		if ((refresh)); then refresh_apache "$server" "$tag"; fi
	done
}

main "$@"
