#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#
# End-to-end tests in Docker. install.sh runs on Debian 13, Ubuntu 24.04 and Fedora 43 with systemd as on a VPS,
# then the image runs with docker compose. Each relay must connect two kolo-swarm nodes that cannot reach each other
# directly, and refuse a key that is not on its allow list. Needs Docker and Go.
#
#   test/run.sh [debian] [ubuntu] [fedora] [compose] [ubuntu-amd64]     (all by default; ubuntu-amd64 runs emulated
#                                                                         on an arm64 host, so it is slow)

set -euo pipefail
cd "$(dirname "$0")/.."

readonly DEBIAN=debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2
readonly UBUNTU=ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
readonly FEDORA=fedora:43@sha256:f01112b9a1f1d0504ad962d9adfa401425033f8ab067e0a821904ebdde5b8ca5
readonly P=myna-relay-test
readonly NET=$P
readonly HARNESS=$P-harness
readonly IMAGE=ghcr.io/ciranda-dev/myna-relay:latest
readonly MAX_EXPOSURE=4.0 # systemd-analyze security score of the unit, lower is safer

work=$(mktemp -d)
failed=0
C=
ARCH=

cleanup() {
	docker rm -f "$HARNESS" "$P-debian" "$P-ubuntu" "$P-fedora" "$P-ubuntu-amd64" >/dev/null 2>&1 || true
	docker compose -p "$P" down -v --remove-orphans >/dev/null 2>&1 || true
	docker network rm "$NET" >/dev/null 2>&1 || true
}
trap 'cleanup; rm -rf "$work"' EXIT

step() { printf '\n== %s\n' "$*"; }
ok() { printf 'ok: %s\n' "$*"; }
fail() {
	printf 'FAIL: %s\n' "$*"
	failed=1
}

# check DESCRIPTION COMMAND...: runs the command and records the result.
check() {
	local d=$1
	shift
	if "$@"; then ok "$d"; else fail "$d"; fi
}
matches() { [[ $1 =~ $2 ]]; }
h() { docker exec "$HARNESS" /w/harness "$@"; }
in_c() { docker exec "$C" bash -c "$1"; }

# wait_for DESCRIPTION COMMAND...: retries the command for 30 seconds.
wait_for() {
	local d=$1
	shift
	for _ in $(seq 1 30); do
		if "$@" >/dev/null 2>&1; then
			ok "$d"
			return
		fi
		sleep 1
	done
	fail "$d"
}

# expect_reserve LINE KEY CODE: the harness reserve exits CODE (0 reserved, 3 refused).
expect_reserve() {
	local code=0 out
	out=$(h reserve "$1" "/w/keys/$2.key" 2>&1) || code=$?
	if [[ $code == "$3" ]]; then ok "$2 reserve exit $code"; else fail "$2 reserve exit $code, want $3: $out"; fi
}

# run_logged NAME COMMAND...: runs the command with its output in a log, shown if it fails.
run_logged() {
	local log=$work/$1.log
	shift
	if "$@" >"$log" 2>&1; then return 0; fi
	cat "$log"
	return 1
}

unit_tests() {
	step "install.sh functions"
	eval "$(sed -n '/^is_public_ipv4()/,/^}/p' install.sh)"
	local a
	for a in 10.0.0.1 172.16.0.1 172.31.255.255 192.168.1.1 100.64.0.1 100.127.0.1 169.254.1.1 127.0.0.1 0.0.0.0 x.y.z.w ""; do
		if is_public_ipv4 "$a"; then fail "is_public_ipv4 $a"; fi
	done
	for a in 172.15.0.1 172.32.0.1 100.63.0.1 100.128.0.1 203.0.113.7 1.1.1.1; do
		is_public_ipv4 "$a" || fail "is_public_ipv4 $a"
	done
	ok "is_public_ipv4"
}

setup() {
	step "harness"
	cleanup
	ARCH=$(docker version -f '{{.Server.Arch}}')
	(cd test/harness && CGO_ENABLED=0 GOOS=linux GOARCH=$ARCH GOWORK=off go build -o "$work/harness" .)
	docker network create "$NET" >/dev/null
	use_image "$DEBIAN" "$ARCH"
	docker run -d --platform "linux/$ARCH" --name "$HARNESS" --network "$NET" -v "$work:/w" "$DEBIAN" sleep infinity >/dev/null
	h keys /w/keys >"$work/keys.txt"
	KEY_A=$(awk '$1 == "a" {print $2}' "$work/keys.txt")
	KEY_B=$(awk '$1 == "b" {print $2}' "$work/keys.txt")
	KEY_C=$(awk '$1 == "c" {print $2}' "$work/keys.txt")
	cat "$work/keys.txt"
}

# server NAME BASE EXTRA_PACKAGES ARCH: a systemd container on the test network.
server() {
	C=$P-$1
	use_image "$2" "$4"
	docker build -q --platform "linux/$4" -t "$C" --build-arg "BASE=$2" --build-arg "EXTRA=$3" -f test/systemd.Dockerfile test >/dev/null
	docker run -d --platform "linux/$4" --name "$C" --hostname "$1" --network "$NET" --privileged --cgroupns=host \
		-v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock "$C" >/dev/null
	in_c 'systemctl is-system-running --wait >/dev/null 2>&1' || true
	docker cp install.sh "$C:/root/install.sh" >/dev/null
	docker cp "$work/harness" "$C:/root/harness" >/dev/null
}

# use_image IMAGE ARCH: Docker keeps one platform per digest, so a cached copy for another architecture goes first.
use_image() {
	if [[ $(docker image inspect -f '{{.Architecture}}' "$1" 2>/dev/null) != "$2" ]]; then
		docker image rm -f "$1" >/dev/null 2>&1 || true
		docker pull -q --platform "linux/$2" "$1" >/dev/null
	fi
}

ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }

# first_install NAME HOW IP: the first install, in one of the ways a person can give the keys.
first_install() {
	local name=$1 how=$2 ip=$3 out
	case $how in
	args)
		# As in the README: the script on stdin, the keys as arguments, here with a comma as people paste them.
		run_logged "$name-install" docker exec -e "MYNA_RELAY_HOST=$ip" -e MYNA_RELAY_SCRIPT_URL=file:///root/install.sh "$C" \
			bash -c "bash -s -- $KEY_A, $KEY_B </root/install.sh"
		;;
	prompt)
		out=$(docker exec -e "MYNA_RELAY_HOST=$ip" "$C" bash /root/install.sh </dev/null 2>&1) || true
		if ! grep -q "waits for your devices' keys" <<<"$out"; then
			printf '%s\n' "$out"
			fail "$name: without keys or a terminal, it waits for them"
			return 1
		fi
		ok "$name: without keys or a terminal, it waits for them"
		check "$name: and the relay is not running" in_c '! systemctl is-active --quiet myna-relay && ! systemctl is-enabled --quiet myna-relay'
		check "$name: and there is no line yet" in_c '! myna-relay line'
		printf '%s\nnot-a-key\n%s\n\n' "$KEY_A" "$KEY_B" >"$work/$name-answers"
		docker cp "$work/$name-answers" "$C:/root/answers" >/dev/null
		run_logged "$name-install" docker exec -e "MYNA_RELAY_HOST=$ip" "$C" \
			bash -c 'script -qec "bash /root/install.sh" /dev/null </root/answers'
		check "$name: the prompt refused a bad key" grep -q "This is not a device key" "$work/$name-install.log"
		check "$name: the prompt took both keys" in_c "grep -q $KEY_A /etc/myna-relay/allow.txt && grep -q $KEY_B /etc/myna-relay/allow.txt"
		;;
	env)
		# No MYNA_RELAY_HOST: the script finds the address itself (here through checkip, as behind a cloud's NAT).
		run_logged "$name-install" docker exec -e "MYNA_RELAY_ALLOW=$KEY_A $KEY_B" "$C" bash /root/install.sh
		check "$name: found the public address as checkip sees it" \
			test "$(in_c 'cat /etc/myna-relay/host')" = "$(in_c 'curl -4fsS https://checkip.amazonaws.com')"
		;;
	esac
}

# test_install NAME BASE EXTRA FIREWALL BUSY443 HOW [ARCH]
test_install() {
	local name=$1 firewall=$4 busy=$5 how=$6 arch=${7:-$ARCH} ip line want_port=443 key
	step "install.sh on $name ($arch)"
	server "$name" "$2" "$3" "$arch"
	ip=$(ip_of "$C")
	case $firewall in
	ufw) in_c 'ufw --force enable' >/dev/null ;;
	firewalld) in_c 'systemctl enable --now firewalld' >/dev/null ;;
	esac
	if [[ $busy == yes ]]; then
		docker exec -d "$C" /root/harness hold-udp 443
		sleep 1
		want_port=7448
	fi

	if ! first_install "$name" "$how" "$ip"; then
		fail "$name: install.sh failed"
		return
	fi
	tail -n 8 "$work/$name-install.log"
	local machine=aarch64
	if [[ $arch == amd64 ]]; then machine=x86_64; fi
	check "$name: the server is $machine" test "$(in_c 'uname -m')" = "$machine"
	if ! key=$(in_c 'cat /etc/myna-relay/relay.pub'); then
		cat "$work/$name-install.log"
		fail "$name: no relay key after the install"
		return
	fi
	line="$ip:$want_port@$key"
	check "$name: line for Myna" matches "$(in_c 'myna-relay line')" "^[A-Za-z0-9.-]+:$want_port@[0-9a-f]{64}$"
	check "$name: install printed it" grep -qF ":$want_port@$key" "$work/$name-install.log"

	check "$name: a and b connect through the relay" h connect "$line" /w/keys
	expect_reserve "$line" c 3
	check "$name: allow c" in_c "myna-relay allow $KEY_C >/dev/null"
	expect_reserve "$line" c 0
	check "$name: remove c" in_c "myna-relay remove $KEY_C >/dev/null"
	expect_reserve "$line" c 3
	check "$name: remove refuses a key not on the list" in_c "! myna-relay remove $KEY_C 2>/dev/null"
	check "$name: a mistyped key is called a mistyped key" in_c "myna-relay allow ${KEY_C:1} 2>&1 | grep -q 'not a device key'"

	in_c 'myna-relay status' | tee "$work/$name-status.log" || true
	check "$name: status says the relay answers" grep -q "the relay answers" "$work/$name-status.log"
	case $firewall in
	ufw) check "$name: ufw rule" in_c "ufw status | grep -q '^$want_port/udp .*ALLOW'" ;;
	firewalld) check "$name: firewalld rule" in_c "firewall-cmd --list-ports | grep -qw $want_port/udp" ;;
	esac
	check "$name: key file owned by myna-relay, mode 600, in a 700 directory" \
		in_c "[[ \$(stat -c '%U %a' /var/lib/myna-relay /var/lib/myna-relay/relay.key | tr '\n' ' ') == 'myna-relay 700 myna-relay 600 ' ]]"
	in_c 'systemd-analyze security myna-relay --no-pager | tail -n 1' || true
	check "$name: systemd exposure at most $MAX_EXPOSURE" in_c "systemd-analyze security --threshold=${MAX_EXPOSURE/./} myna-relay >/dev/null 2>&1"

	step "$name: no devices, then a relay that cannot start"
	check "$name: removing the last keys stops the relay" in_c "myna-relay remove $KEY_A $KEY_B | grep -q 'it is stopped'"
	check "$name: and it does not start at boot" in_c '! systemctl is-active --quiet myna-relay && ! systemctl is-enabled --quiet myna-relay'
	docker exec -d "$C" /root/harness hold-udp "$want_port"
	sleep 1
	check "$name: a busy port is reported with the relay's log" in_c "myna-relay allow $KEY_A $KEY_B 2>&1 | grep -q 'the relay did not start'"
	in_c "pkill -f '[h]arness hold-udp $want_port'" || true
	sleep 1
	check "$name: allowed again" in_c "myna-relay allow $KEY_A $KEY_B >/dev/null"

	step "$name: again, after a reboot, update"
	check "$name: second install" run_logged "$name-again" docker exec -e "MYNA_RELAY_HOST=$ip" "$C" bash /root/install.sh
	docker restart "$C" >/dev/null
	in_c 'systemctl is-system-running --wait >/dev/null 2>&1' || true
	if [[ $busy == yes ]]; then docker exec -d "$C" /root/harness hold-udp 443; fi
	wait_for "$name: running after the reboot" in_c 'systemctl is-active --quiet myna-relay'
	if [[ $name == ubuntu ]]; then
		# An older kolo-node must be rebuilt by update.
		in_c 'rm -f /usr/local/libexec/myna-relay/kolo-node && printf "#!/bin/sh\necho kolo-node v0.0.9\n" >/usr/local/libexec/myna-relay/kolo-node && chmod 755 /usr/local/libexec/myna-relay/kolo-node'
	fi
	check "$name: update" run_logged "$name-update" docker exec -e MYNA_RELAY_SCRIPT_URL=file:///root/install.sh "$C" myna-relay update
	check "$name: kolo-node v0.1.1 after update" in_c '/usr/local/libexec/myna-relay/kolo-node version | grep -q v0.1.1'
	check "$name: same key after install, reboot and update" test "$(in_c 'cat /etc/myna-relay/relay.pub')" = "$key"
	check "$name: connect after reboot and update" h connect "$line" /w/keys

	step "$name: uninstall"
	check "$name: uninstall" in_c 'myna-relay uninstall >/dev/null'
	check "$name: uninstall kept only the key and the device list" \
		in_c '! test -e /usr/local/bin/myna-relay && ! test -e /etc/systemd/system/myna-relay.service && test -s /var/lib/myna-relay/relay.key'
	case $firewall in
	ufw) check "$name: ufw rule removed" in_c "! ufw status | grep -q '^$want_port/udp'" ;;
	firewalld) check "$name: firewalld rule removed" in_c "! firewall-cmd --list-ports | grep -qw $want_port/udp" ;;
	esac
	check "$name: install after uninstall" run_logged "$name-reinstall" docker exec -e "MYNA_RELAY_HOST=$ip" "$C" bash /root/install.sh
	check "$name: same key after uninstall and install" test "$(in_c 'cat /etc/myna-relay/relay.pub')" = "$key"
	check "$name: uninstall --purge" in_c 'myna-relay uninstall --purge >/dev/null'
	check "$name: --purge removed everything" in_c '! test -e /var/lib/myna-relay && ! test -e /etc/myna-relay && ! id myna-relay 2>/dev/null'
	docker rm -f "$C" >/dev/null
}

compose_line() { docker compose -p "$P" logs relay 2>/dev/null | grep -oE "relay:$1@[0-9a-f]{64}" | sort -u; }
has_line() { [[ -n $(compose_line "$1") ]]; }

test_compose() {
	local line other=amd64 t0
	step "docker compose"
	docker compose -p "$P" build -q
	docker image inspect -f 'image: user {{.Config.User}}, {{.Size}} bytes, {{.Architecture}}' "$IMAGE"
	check "non-root image" matches "$(docker image inspect -f '{{.Config.User}}' "$IMAGE")" '^(65532|nonroot)(:.*)?$'

	MYNA_RELAY_ALLOW="$KEY_A,$KEY_B" MYNA_RELAY_HOST=relay docker compose -p "$P" up -d
	docker network connect "${P}_default" "$HARNESS"
	wait_for "compose printed the line" has_line 443
	docker compose -p "$P" logs relay | tail -n 12
	line=$(compose_line 443)
	if ! matches "$line" '^relay:443@[0-9a-f]{64}$'; then
		fail "compose printed no line"
		return
	fi
	check "compose: a and b connect through the relay" h connect "$line" /w/keys
	expect_reserve "$line" c 3

	t0=$SECONDS
	docker compose -p "$P" stop -t 30 relay >/dev/null 2>&1
	check "compose: stop is clean and quick (the signal reaches the relay)" \
		bash -c "(( $SECONDS - $t0 < 10 )) && docker compose -p $P logs relay | grep -q 'msg=stopped'"

	MYNA_RELAY_ALLOW="$KEY_A $KEY_B $KEY_C" MYNA_RELAY_HOST=relay MYNA_RELAY_PORT=7448 docker compose -p "$P" up -d
	wait_for "compose: moved to port 7448" has_line 7448
	check "compose: same key after the container was recreated" test "${line#*@}" = "$(compose_line 7448 | cut -d@ -f2)"
	expect_reserve "relay:7448@${line#*@}" c 0

	MYNA_RELAY_ALLOW='' docker compose -p "$P" up -d
	wait_for "compose: an empty allow list is refused" bash -c "docker compose -p $P logs relay | grep -q 'MYNA_RELAY_ALLOW is empty'"
	docker network disconnect "${P}_default" "$HARNESS"
	docker compose -p "$P" down -v >/dev/null 2>&1

	step "image for the other architecture"
	if [[ $(docker version -f '{{.Server.Arch}}') == amd64 ]]; then other=arm64; fi
	docker build -q --platform "linux/$other" -t "$P-image-$other" . >/dev/null
	# Read the binaries instead of running them: this host may have no emulation for the other architecture.
	docker create --name "$P-image-$other" "$P-image-$other" >/dev/null
	docker cp "$P-image-$other:/usr/local/bin/kolo-node" "$work/kolo-node-$other" >/dev/null
	docker cp "$P-image-$other:/usr/local/bin/entrypoint" "$work/entrypoint-$other" >/dev/null
	docker rm "$P-image-$other" >/dev/null
	local want=x86-64
	if [[ $other == arm64 ]]; then want=aarch64; fi
	check "linux/$other image: static $want binaries" bash -c "file '$work/kolo-node-$other' '$work/entrypoint-$other' | grep -c 'ELF 64-bit.*$want.*statically linked' | grep -qx 2"
	docker rmi "$P-image-$other" >/dev/null
}

targets=("$@")
((${#targets[@]})) || targets=(debian ubuntu fedora compose ubuntu-amd64)
unit_tests
setup
for t in "${targets[@]}"; do
	case $t in
	debian) test_install debian "$DEBIAN" procps none yes prompt ;;
	ubuntu) test_install ubuntu "$UBUNTU" "ufw procps" ufw no args ;;
	fedora) test_install fedora "$FEDORA" "firewalld procps-ng util-linux" firewalld no env ;;
	ubuntu-amd64)
		if docker run --rm --platform linux/amd64 "$UBUNTU" true >/dev/null 2>&1; then
			# No ufw here: iptables does not work under user-mode emulation; ufw is tested on the native ubuntu target.
			test_install ubuntu-amd64 "$UBUNTU" procps none no args amd64
		else
			printf '\nskip: ubuntu-amd64 needs amd64 emulation in Docker (Rosetta or QEMU), which this host lacks\n'
		fi
		;;
	compose) test_compose ;;
	*) fail "unknown target $t" ;;
	esac
done
step "result"
if ((failed)); then
	echo "FAILED"
	exit 1
fi
echo "all passed"
