#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#
# Myna relay: installs and manages a relay for your own Myna devices on a Linux server.
#
#   curl -fsSL https://raw.githubusercontent.com/ciranda-dev/myna-relay/main/install.sh | sudo bash
#
# What it does, in order (run it again at any time: it keeps your key, port and devices):
#   1. installs kolo-node v0.1.1, whose "relay" command is the relay. kolo-node publishes no binaries yet,
#      so it is built here with "go install" of that tag, using Go from go.dev checked against the
#      SHA-256 below; Go's checksum database verifies every module. Go is removed after the build.
#   2. creates the system user "myna-relay" and a hardened systemd service "myna-relay".
#   3. listens on UDP port 443 if it is free, else 7448, and opens it in ufw or firewalld when they run.
#   4. lets only your devices' keys use the relay; the relay makes its own key once and keeps it.
#   5. prints the line to paste in Myna, in Settings > Devices > Add your relay.
#
# Your devices' keys: run "myna relay show" on a computer that has your Myna account ("myna-app.myna relay show"
# from the snap). Give them here as arguments (curl ... | sudo bash -s -- KEY KEY), or paste them when asked.
# Settings go after sudo, which drops the environment: curl ... | sudo MYNA_RELAY_PORT=7448 bash -s -- KEY
#   MYNA_RELAY_ALLOW  device keys, separated by spaces or commas
#   MYNA_RELAY_HOST   the address or DNS name in the line for Myna (found by itself otherwise)
#   MYNA_RELAY_PORT   the UDP port (443 if free, else 7448)
# Afterwards: myna-relay allow KEY | remove KEY | status | line | update | uninstall [--purge]

set -euo pipefail

readonly KOLO_NODE_VERSION=v0.1.1
readonly GO_VERSION=1.27.5
readonly GO_SHA256_amd64=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
readonly GO_SHA256_arm64=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb
readonly SCRIPT_URL=${MYNA_RELAY_SCRIPT_URL:-https://raw.githubusercontent.com/ciranda-dev/myna-relay/main/install.sh}

readonly NAME=myna-relay
readonly LIBEXEC=/usr/local/libexec/myna-relay
readonly BIN=$LIBEXEC/kolo-node
readonly TOOL=/usr/local/bin/myna-relay
readonly CONF=/etc/myna-relay
readonly CONFIG=$CONF/config.json
readonly ALLOW=$CONF/allow.txt
readonly HOST_FILE=$CONF/host
readonly PUB_FILE=$CONF/relay.pub
readonly STATE=/var/lib/myna-relay
readonly UNIT=/etc/systemd/system/myna-relay.service
readonly SYSCTL=/etc/sysctl.d/90-myna-relay.conf

say() { printf '%s\n' "$*"; }
die() { printf 'myna-relay: %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<'EOF'
myna-relay: a relay for your own Myna devices

  myna-relay install [KEY...]    install or repair, adding these device keys
  myna-relay allow KEY...        let a device use the relay
  myna-relay remove KEY...       stop a device from using it
  myna-relay status              is it running, which devices, the line for Myna
  myna-relay line                print the line to paste in Myna
  myna-relay update              install the latest version of this script and the relay
  myna-relay uninstall [--purge] remove it; --purge also deletes its key and device list

A key is 64 hex characters. To list your devices' keys, run on a computer that has your Myna account:
  myna relay show                (from the snap: myna-app.myna relay show)
EOF
}

need_root() { [[ $EUID -eq 0 ]] || die "run it as root, for example with sudo"; }

valid_key() { [[ $1 =~ ^[0-9a-fA-F]{64}$ ]]; }

lower() { printf '%s' "$1" | tr 'A-F' 'a-f'; }

# allowed_keys prints the keys of the allow file, read as kolo-node reads it: "#" comments, any case, spaces ignored.
allowed_keys() {
	[[ -f $ALLOW ]] || return 0
	sed -e 's/#.*//' -e 's/[[:space:]]//g' "$ALLOW" | tr 'A-F' 'a-f' | grep -E '^[0-9a-f]{64}$' || true
}

# split_keys prints each key of its arguments, which may hold several separated by spaces or commas.
split_keys() { printf '%s\n' "$@" | tr -s '[:space:],' '\n' | grep -v '^$' || true; }

# write_allow writes the given keys, sorted and without duplicates, to the allow file.
write_allow() {
	local tmp
	tmp=$(mktemp "$CONF/allow.XXXXXX")
	{
		say "# Device keys that may use this relay, one per line. Change it with: myna-relay allow KEY, myna-relay remove KEY"
		printf '%s\n' "$@" | grep -E '^[0-9a-f]{64}$' | sort -u || true
	} >"$tmp"
	chmod 0644 "$tmp"
	mv "$tmp" "$ALLOW"
}

listen_port() { [[ ! -f $CONFIG ]] || sed -n 's/.*"listen": *"0\.0\.0\.0:\([0-9]*\)".*/\1/p' "$CONFIG"; }

udp_port_free() { [[ -z $(ss -Hlun "sport = :$1" 2>/dev/null) ]]; }

is_public_ipv4() {
	local a b
	[[ $1 =~ ^([0-9]+)\.([0-9]+)\.[0-9]+\.[0-9]+$ ]] || return 1
	a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
	! ((a == 10 || a == 127 || a == 0 || (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127)))
}

# detect_host prints the server's public IPv4 address: the one its own route uses, or, behind a cloud's NAT,
# the one Amazon's checkip service sees. MYNA_RELAY_HOST overrides it, for example with a DNS name.
detect_host() {
	local ip
	ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p') || true
	if is_public_ipv4 "$ip"; then
		say "$ip"
		return
	fi
	ip=$(curl -4fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]') || true
	if is_public_ipv4 "$ip"; then
		say "$ip"
		return
	fi
	return 1
}

relay_key() { [[ -s $PUB_FILE ]] && tr -d '[:space:]' <"$PUB_FILE"; }

relay_line() {
	local key
	key=$(relay_key) || return 1
	say "$(cat "$HOST_FILE"):$(listen_port)@$key"
}

print_line() {
	local line
	line=$(relay_line) || return 1
	cat <<EOF

Your relay is running. In Myna, open Settings > Devices > Add your relay, and paste:

    $line

Do it on each device that cannot connect directly. If your provider has its own firewall
(a "security group" or "firewall" page), allow UDP port $(listen_port) there too.
EOF
}

# install_packages installs what the script uses and a minimal image may lack.
install_packages() {
	local apt=() dnf=()
	need() { command -v "$1" >/dev/null || { apt+=("$2") && dnf+=("$3"); }; }
	need curl curl curl
	need tar tar tar
	need gzip gzip gzip
	need ss iproute2 iproute
	need ip iproute2 iproute
	need useradd passwd shadow-utils
	[[ -f /etc/ssl/certs/ca-certificates.crt || -f /etc/pki/tls/certs/ca-bundle.crt ]] || { apt+=(ca-certificates) && dnf+=(ca-certificates); }
	((${#apt[@]})) || return 0
	if command -v apt-get >/dev/null; then
		say "Installing ${apt[*]}"
		DEBIAN_FRONTEND=noninteractive apt-get update -qq
		DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${apt[@]}" >/dev/null
	elif command -v dnf >/dev/null; then
		say "Installing ${dnf[*]}"
		dnf install -y -q "${dnf[@]}"
	else
		die "install ${apt[*]} first: this script knows apt-get (Debian, Ubuntu) and dnf (Fedora)"
	fi
}

go_arch() {
	case $(uname -m) in
	x86_64 | amd64) say amd64 ;;
	aarch64 | arm64) say arm64 ;;
	*) die "this server is $(uname -m); the relay runs on x86_64 (amd64) and aarch64 (arm64)" ;;
	esac
}

installed_version() { [[ -x $BIN ]] && "$BIN" version 2>/dev/null | grep -o 'v[0-9][0-9.]*' | head -n1; }

install_relay() {
	if [[ $(installed_version) == "$KOLO_NODE_VERSION" ]]; then
		say "kolo-node $KOLO_NODE_VERSION is installed"
		return
	fi
	local arch sum tmp
	arch=$(go_arch)
	case $arch in
	amd64) sum=$GO_SHA256_amd64 ;;
	arm64) sum=$GO_SHA256_arm64 ;;
	esac
	# /var/tmp is on disk; /tmp is often in memory, too small on a 1 GB server for Go and its build cache.
	tmp=$(mktemp -d /var/tmp/myna-relay.XXXXXX)
	# shellcheck disable=SC2064 # expand tmp now: it is local
	trap "rm -rf '$tmp'" EXIT
	say "Downloading Go $GO_VERSION to build kolo-node $KOLO_NODE_VERSION (a minute or two)"
	curl -fsSL --retry 3 -o "$tmp/go.tar.gz" "https://go.dev/dl/go$GO_VERSION.linux-$arch.tar.gz" ||
		die "could not download Go from go.dev; check this server's internet connection and run the command again"
	printf '%s  %s\n' "$sum" "$tmp/go.tar.gz" | sha256sum -c --quiet - || die "the Go download does not match its checksum"
	tar -C "$tmp" -xzf "$tmp/go.tar.gz"
	GOPATH=$tmp/gopath GOCACHE=$tmp/cache GOBIN=$tmp/bin GOTOOLCHAIN=local GOFLAGS='-trimpath -modcacherw' CGO_ENABLED=0 \
		"$tmp/go/bin/go" install "github.com/ciranda-dev/kolo-node/cmd/kolo-node@$KOLO_NODE_VERSION" ||
		die "could not build kolo-node $KOLO_NODE_VERSION (error above): the server needs to reach proxy.golang.org, 1 GB of memory and 1 GB free in /var/tmp"
	install -d -m 0755 "$LIBEXEC"
	install -m 0755 "$tmp/bin/kolo-node" "$BIN.new"
	mv "$BIN.new" "$BIN"
	if command -v restorecon >/dev/null; then restorecon -R "$LIBEXEC"; fi
	rm -rf "$tmp"
	trap - EXIT
	[[ $(installed_version) == "$KOLO_NODE_VERSION" ]] || die "kolo-node was built but does not run from $LIBEXEC"
	say "Installed kolo-node $KOLO_NODE_VERSION"
}

install_tool() {
	local self=${BASH_SOURCE[0]:-}
	if [[ -f $self && $(readlink -f "$self") == "$(readlink -f "$TOOL" 2>/dev/null)" ]]; then
		return
	fi
	if [[ -f $self ]]; then
		install -m 0755 "$self" "$TOOL.new"
	else
		curl -fsSL --retry 3 -o "$TOOL.new" "$SCRIPT_URL" ||
			die "could not download the myna-relay tool from $SCRIPT_URL; run the command again"
		chmod 0755 "$TOOL.new"
	fi
	mv "$TOOL.new" "$TOOL"
}

ensure_user() {
	id -u "$NAME" >/dev/null 2>&1 && return
	useradd --system --no-create-home --home-dir "$STATE" --shell /usr/sbin/nologin "$NAME"
}

# write_config keeps the port of an earlier install unless MYNA_RELAY_PORT names another; the limits suit a server
# with 1 GB of memory and up to 6 devices.
write_config() {
	local saved port=${MYNA_RELAY_PORT:-}
	saved=$(listen_port)
	if [[ -n $port ]] && { ! [[ $port =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); }; then
		die "MYNA_RELAY_PORT must be a port number, not $port"
	fi
	if [[ -z $port ]]; then
		port=$saved
	fi
	if [[ -z $port ]]; then
		if udp_port_free 443; then port=443; elif udp_port_free 7448; then port=7448; else
			die "UDP ports 443 and 7448 are both in use: run again as: curl -fsSL $SCRIPT_URL | sudo MYNA_RELAY_PORT=<a free port> bash"
		fi
	elif [[ $port != "$saved" ]] && ! udp_port_free "$port"; then
		die "UDP port $port is in use by another program: choose another MYNA_RELAY_PORT"
	fi
	if [[ -n $saved && $saved != "$port" ]]; then
		close_firewall "$saved"
		say "Moving the relay from UDP port $saved to $port: paste the new line in Myna on each device"
	fi
	install -d -m 0755 "$CONF"
	cat >"$CONFIG.new" <<EOF
{
  "listen": "0.0.0.0:$port",
  "identity": "$STATE/relay.key",
  "allow-file": "$ALLOW",
  "log-format": "text",
  "relay-max-conns": 16,
  "relay-max-conns-per-ip": 8,
  "relay-max-sessions": 4,
  "relay-stream-window": 65536,
  "relay-conn-window": 65536
}
EOF
	chmod 0644 "$CONFIG.new"
	mv "$CONFIG.new" "$CONFIG"
}

write_host() {
	local host=${MYNA_RELAY_HOST:-}
	if [[ -z $host && -s $HOST_FILE ]]; then
		return
	fi
	if [[ -z $host ]]; then
		host=$(detect_host) || die "could not find this server's public IPv4 address: run again as: curl -fsSL $SCRIPT_URL | sudo MYNA_RELAY_HOST=<its address or DNS name> bash"
	fi
	[[ $host =~ ^[A-Za-z0-9.-]+$ ]] || die "MYNA_RELAY_HOST must be an IPv4 address or a DNS name"
	say "$host" >"$HOST_FILE"
}

write_unit() {
	local caps='CapabilityBoundingSet=
AmbientCapabilities=
PrivateUsers=yes'
	# A port under 1024 needs CAP_NET_BIND_SERVICE, which a private user namespace would not give on the host.
	if (($(listen_port) < 1024)); then
		caps='CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE'
	fi
	cat >"$UNIT" <<EOF
# Installed by myna-relay (https://github.com/ciranda-dev/myna-relay); "myna-relay update" rewrites it.
[Unit]
Description=Myna relay (kolo-node relay)
Documentation=https://github.com/ciranda-dev/myna-relay
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=exec
ExecStart=$BIN relay -config $CONFIG
Restart=on-failure
RestartSec=5s
RestartPreventExitStatus=2
User=$NAME
Group=$NAME
StateDirectory=myna-relay
StateDirectoryMode=0700
UMask=0077
$caps
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectProc=invisible
ProcSubset=pid
RestrictAddressFamilies=AF_INET AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RemoveIPC=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallErrorNumber=EPERM
MemoryMax=720M
Environment=GOMEMLIMIT=660MiB

[Install]
WantedBy=multi-user.target
EOF
	systemctl daemon-reload
}

# write_sysctl gives quic-go the UDP buffers it asks for, as kolo-node's deploy guide says.
write_sysctl() {
	printf 'net.core.rmem_max=7500000\nnet.core.wmem_max=7500000\n' >"$SYSCTL"
	sysctl -q -p "$SYSCTL" >/dev/null 2>&1 || say "Note: could not apply $SYSCTL now; it applies at the next boot"
}

open_firewall() {
	local port
	port=$(listen_port)
	if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
		ufw allow "$port/udp" comment "$NAME" >/dev/null
		say "Opened UDP port $port in ufw"
	elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
		firewall-cmd --quiet --permanent --add-port="$port/udp"
		firewall-cmd --quiet --reload
		say "Opened UDP port $port in firewalld"
	else
		say "No ufw or firewalld is running. If this server has other firewall rules (iptables, nftables), allow UDP port $port there."
	fi
}

close_firewall() {
	local port=$1
	[[ -n $port ]] || return 0
	if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
		ufw delete allow "$port/udp" >/dev/null 2>&1 || true
	elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
		firewall-cmd --quiet --permanent --remove-port="$port/udp" 2>/dev/null || true
		firewall-cmd --quiet --reload || true
	fi
}

# restart_relay restarts the relay and saves the public key it logs; its key file is never read here.
restart_relay() {
	local since key
	since=$(date '+%Y-%m-%d %H:%M:%S')
	systemctl enable --quiet "$NAME"
	systemctl restart "$NAME" || true # a unit that cannot start at all is reported below, with its log
	for _ in $(seq 1 30); do
		key=$(journalctl -u "$NAME" --since "$since" -o cat --no-pager 2>/dev/null | sed -n 's/.*msg=identity key=\([0-9a-f]\{64\}\).*/\1/p' | tail -n1) || true
		if [[ -n $key ]]; then
			say "$key" >"$PUB_FILE.new"
			chmod 0644 "$PUB_FILE.new"
			mv "$PUB_FILE.new" "$PUB_FILE"
			sleep 1
			systemctl is-active --quiet "$NAME" && return 0
			break
		fi
		systemctl is-failed --quiet "$NAME" && break
		sleep 1
	done
	journalctl -u "$NAME" --since "$since" -o cat --no-pager | tail -n 20 >&2
	systemctl stop "$NAME" || true
	die "the relay did not start; its log is above. Please open an issue with it at https://github.com/ciranda-dev/myna-relay/issues"
}

ask_keys() {
	{ : </dev/tty; } 2>/dev/null || return 0
	say "Paste your devices' keys, one per line, then an empty line."
	say "To list them, run on a computer that has your Myna account: myna relay show"
	say "(from the snap: myna-app.myna relay show)"
	local line k given
	while IFS= read -r line </dev/tty; do
		[[ -z ${line//[[:space:],]/} ]] && break
		mapfile -t given < <(split_keys "$line")
		for k in "${given[@]}"; do
			if valid_key "$k"; then
				NEW_KEYS+=("$(lower "$k")")
			else
				say "This is not a device key (64 hex characters), try again: $k"
			fi
		done
	done
}

cmd_install() {
	need_root
	command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] || die "this server does not run systemd; use the Docker way instead (see the README)"
	NEW_KEYS=()
	local k old given
	mapfile -t given < <(split_keys "$@" "${MYNA_RELAY_ALLOW:-}")
	for k in "${given[@]}"; do
		valid_key "$k" || die "not a device key (64 hex characters): $k"
		NEW_KEYS+=("$(lower "$k")")
	done
	install_packages
	install_relay
	ensure_user
	write_config
	write_host
	mapfile -t old < <(allowed_keys)
	if ((${#old[@]} + ${#NEW_KEYS[@]} == 0)); then
		ask_keys
	fi
	write_allow "${old[@]}" "${NEW_KEYS[@]}"
	write_sysctl
	write_unit
	open_firewall
	install_tool
	if [[ -z $(allowed_keys) ]]; then
		systemctl disable --now --quiet "$NAME" 2>/dev/null || true
		cat <<EOF

The relay is installed but waits for your devices' keys: it only lets your own devices in.
To list them, run on a computer that has your Myna account:

    myna relay show        (from the snap: myna-app.myna relay show)

Then, here on the server, for each key run:

    sudo myna-relay allow KEY

It then starts and prints the line to paste in Myna.
EOF
		return
	fi
	restart_relay
	print_line
}

cmd_allow() {
	need_root
	(($#)) || die "usage: myna-relay allow KEY..."
	local k old given keys=()
	mapfile -t given < <(split_keys "$@")
	for k in "${given[@]}"; do
		valid_key "$k" || die "not a device key (64 hex characters): $k"
		keys+=("$(lower "$k")")
	done
	mapfile -t old < <(allowed_keys)
	write_allow "${old[@]}" "${keys[@]}"
	say "$(allowed_keys | wc -l) device(s) may use the relay"
	restart_relay
	print_line
}

cmd_remove() {
	need_root
	(($#)) || die "usage: myna-relay remove KEY..."
	local k old given keep=()
	mapfile -t old < <(allowed_keys)
	mapfile -t given < <(split_keys "$@" | tr 'A-F' 'a-f')
	for k in "${given[@]}"; do
		valid_key "$k" || die "not a device key (64 hex characters): $k"
		[[ " ${old[*]} " == *" $k "* ]] || die "not on the list, nothing changed: $k"
	done
	for k in "${old[@]}"; do
		[[ " ${given[*]} " == *" $k "* ]] || keep+=("$k")
	done
	write_allow "${keep[@]}"
	if ((${#keep[@]} == 0)); then
		systemctl disable --now --quiet "$NAME"
		say "No device may use the relay any more, so it is stopped. Add one with: myna-relay allow KEY"
		return
	fi
	say "${#keep[@]} device(s) may use the relay"
	restart_relay
}

cmd_status() {
	[[ -f $CONFIG ]] || die "not installed"
	local state line
	state=$(systemctl is-active "$NAME" 2>/dev/null || true)
	say "relay:    $state (kolo-node $(installed_version || say unknown), UDP port $(listen_port))"
	if [[ $state != active && -n $(allowed_keys) ]]; then
		say "          not running: see its log with: journalctl -u $NAME"
	fi
	say "devices:  $(allowed_keys | wc -l) allowed"
	[[ -n $(allowed_keys) ]] || say "          none: add one with: sudo myna-relay allow KEY"
	allowed_keys | sed 's/^/          /'
	if line=$(relay_line); then
		say "for Myna: $line"
		if [[ $state == active ]]; then
			if "$BIN" check -timeout 5s -relay "127.0.0.1:$(listen_port)@$(relay_key)" >/dev/null 2>&1; then
				say "check:    the relay answers on this server"
			else
				say "check:    the relay does not answer on this server; see: journalctl -u $NAME"
			fi
		fi
	fi
}

cmd_line() {
	relay_line || die "the relay has not started yet: add a device with myna-relay allow KEY"
}

cmd_update() {
	need_root
	local tmp
	tmp=$(mktemp)
	curl -fsSL --retry 3 -o "$tmp" "$SCRIPT_URL"
	bash -n "$tmp" || die "the downloaded script is not valid; nothing changed"
	install -m 0755 "$tmp" "$TOOL"
	rm -f "$tmp"
	exec "$TOOL" install
}

cmd_uninstall() {
	need_root
	local purge=0 port
	[[ ${1:-} == --purge ]] && purge=1
	port=$(listen_port || true)
	systemctl disable --now --quiet "$NAME" 2>/dev/null || true
	rm -f "$UNIT" "$SYSCTL"
	systemctl daemon-reload
	close_firewall "$port"
	rm -rf "$LIBEXEC"
	rm -f "$TOOL"
	if ((purge)); then
		rm -rf "$CONF" "$STATE"
		userdel "$NAME" 2>/dev/null || true
		say "Removed the relay, its key and its device list."
	else
		say "Removed the relay. Its key and device list stay in $STATE and $CONF, so installing again gives the same line for Myna."
		say "To delete them too: curl -fsSL $SCRIPT_URL | sudo bash -s -- uninstall --purge"
	fi
}

main() {
	local cmd=${1:-install}
	# Anything that looks like keys means install, so a mistyped key gets "not a device key", not the usage.
	if [[ $cmd =~ ^[0-9a-fA-F,]+$ ]]; then
		cmd=install
	else
		shift || true
	fi
	case $cmd in
	install) cmd_install "$@" ;;
	allow) cmd_allow "$@" ;;
	remove) cmd_remove "$@" ;;
	status) cmd_status ;;
	line) cmd_line ;;
	update) cmd_update ;;
	uninstall) cmd_uninstall "$@" ;;
	help | -h | --help) usage ;;
	*)
		printf 'myna-relay: not a command or a device key (64 hex characters): %s\n\n' "$cmd" >&2
		usage >&2
		exit 2
		;;
	esac
}

main "$@"
