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
readonly BIN_DIR=/usr/local/bin UNIT_DIR=/etc/systemd/system
readonly TOR_CONFIG=/etc/tor/torrc TOR_DATA=/var/lib/tor
readonly TOR_UNIT=tor@default.service
readonly XFTP_STORAGE=/srv/xftp
readonly RELAY_DATA=/var/opt/simplex-relay
WORK=''
PENDING=''
UNIT_PENDING=''
CONFIG_PENDING=''
INIT_STAGE=''
TOR_PENDING=''
TOR_PREVIOUS=''
PREVIOUS=''
ACTIVATING=0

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

usage() {
	cat <<'HELP'
Usage: update-simplex-servers {smp|xftp|all|chat-relay|webrtc} [OPTIONS]

Install or update SimpleX services on Debian 13+ (amd64, arm64).
  all               Install or update SMP and XFTP.
  chat-relay        Install the SimpleX Chat CLI as simplex-relay.service.
  webrtc            Install or update Debian's coturn package for STUN/TURN.
New services remain disabled until configured and enabled.

Options:
  --setup-clearnet FQDN   Initialize SMP/XFTP with a public DNS name.
  --setup-tor             Initialize SMP/XFTP as onion-only services.
                          Requires systemd IP filtering.
  --setup-dual FQDN       Initialize SMP/XFTP with public and onion addresses.
                          Tor modes install Tor from APT if needed.
                          All setup modes start and enable the selected units.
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
			"$WORK/network-policy" "$WORK/init.log"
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
			case "$server:$line" in
			'smp:port = 5223,443' | 'smp:port = 443,5223') line='port = 5223' ;;
			'xftp:[AUTH]')
				printf '%s\n' "$line"
				line="create_password = $password"
				;;
			esac
			printf '%s\n' "$line"
		done <"$fresh_ini" >"$CONFIG_PENDING"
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
			if timeout 2s /bin/bash -s -- "$port" 2>/dev/null <<'TCP'; then
				exec 3<>/dev/tcp/127.0.0.1/"$1"
TCP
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
		--connect-timeout 15 --max-time 300 --retry 2 "$1" -o "$2"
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
	local server=$1 account=$2 name=$3
	if [[ $server == chat-relay ]]; then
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
ExecStart=$BIN_DIR/$name --relay --headless --user-display-name "SimpleX Relay" -d $RELAY_DATA/relay --temp-folder $RELAY_DATA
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
ExecStart=$BIN_DIR/$name start +RTS -N -RTS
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
	apt-get install --no-remove -o Dpkg::Options::=--force-confold coturn
	if [[ -f $guard ]]; then
		systemctl disable coturn.service
		rm -- "$guard"
		systemctl daemon-reload
		log 'Configure /etc/turnserver.conf before enabling coturn.service'
	fi
}

publish_server() {
	local server=$1 tag=$2 arch=$3 helper=$4 repo=$5 network=$6 public_host=$7
	local name="$1-server" unit_name="$1-server" account=$1 data=simplex asset url digest actual banner
	local binary unit uid gid active=0 same=0 mode target options
	asset="$name-ubuntu-24_04-$arch"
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
	if [[ -n $network && -f $unit ]]; then
		write_unit "$server" "$account" "$name" | cmp -s "$unit" ||
			error "Use the existing unit to configure $name manually: $unit"
	fi
	if [[ -f $binary ]]; then
		actual=$(sha256sum -- "$binary")
		if [[ ${actual%% *} == "${digest#sha256:}" ]]; then same=1; fi
	fi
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

main() {
	local selection=${1:-} requested='' network='' public_host='' endpoint tag arch script_dir helper command_name server
	local repo=$REPO label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
	local -a arguments=("$@") servers packages=()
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
	if [[ -n $network && ($selection == chat-relay || $selection == webrtc) ]]; then
		error 'Network setup options apply to SMP and XFTP only'
	fi
	if [[ $selection == webrtc && -n $requested ]]; then
		error 'WebRTC follows APT; --version applies to SimpleX binaries only'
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
	if ((EUID != 0)); then
		exec /usr/bin/sudo -- /bin/bash "$(readlink -f -- "${BASH_SOURCE[0]}")" "${arguments[@]}"
	fi
	umask 077
	require_cmd flock
	exec 9>/run/update-simplex-servers.lock
	flock -n 9 || error 'Another SimpleX update is running'
	trap cleanup EXIT
	trap 'exit 1' HUP INT TERM
	if [[ $selection == webrtc ]]; then
		update_coturn
		return
	fi
	for command_name in curl perl sha256sum systemctl useradd runuser timeout; do
		require_cmd "$command_name"
	done
	if [[ $network == tor ]]; then
		[[ -f /sys/fs/cgroup/cgroup.controllers ]] || error 'systemd IP filtering requires cgroup v2'
	fi
	if [[ -n $network ]]; then
		if ! command -v openssl >/dev/null; then packages+=(openssl); fi
		if [[ $network != clearnet ]] && ! command -v tor >/dev/null; then packages+=(tor); fi
		if ((${#packages[@]})); then
			log "Installing prerequisites from APT: ${packages[*]}"
			apt-get install --no-remove --no-upgrade "${packages[@]}"
		fi
		require_cmd openssl
	fi
	if [[ $network == tor || $network == dual ]]; then
		require_cmd tor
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
	endpoint=https://api.github.com/repos/${repo#https://github.com/}/releases/latest
	if [[ -n $requested ]]; then endpoint=${endpoint%/latest}/tags/$requested; fi
	fetch "$endpoint" "$WORK/release.json" || error 'Could not fetch SimpleX release metadata'
	tag=$(perl "$helper" json-tag <"$WORK/release.json") || error 'Invalid release metadata'
	[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && (-z $requested || $tag == "$requested") ]] ||
		error 'Expected a stable SimpleX release tag'
	for server in "${servers[@]}"; do publish_server "$server" "$tag" "$arch" "$helper" "$repo" "$network" "$public_host"; done
}

main "$@"
