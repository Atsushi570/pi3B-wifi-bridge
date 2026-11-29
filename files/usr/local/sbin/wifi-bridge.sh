#!/bin/bash
# Pseudo L2 bridge supervisor (wlan0 -> eth0) using proxy ARP.
#
# - Copies wlan0's IPv4 address to eth0 as a /32 (eth0 needs an address so
#   parprouted and dhcp-helper can operate on it; /32 avoids a duplicate
#   subnet route).
# - Runs parprouted, which answers ARP on each side on behalf of the other
#   and installs /32 host routes for hosts it learns.
# - Watches wlan0; when its address changes (new DHCP lease), re-applies
#   the address and restarts parprouted and the DHCP relay.
# - ARP-scans the subnet on eth0 after each parprouted start and every
#   DOWNSTREAM_SCAN_INTERVAL seconds, so quiet hosts with static addresses
#   are learned without waiting for them to send something.
# - Switches back to the preferred (5GHz) profile after a fallback.
set -uo pipefail

WLAN_IF="${WLAN_IF:-wlan0}"
ETH_IF="${ETH_IF:-eth0}"
CHECK_INTERVAL="${CHECK_INTERVAL:-10}"
UPLINK_CONN="${UPLINK_CONN:-}"
UPLINK_BAND="${UPLINK_BAND:-}"
UPLINK_RETRY_INTERVAL="${UPLINK_RETRY_INTERVAL:-600}"
DOWNSTREAM_SCAN_INTERVAL="${DOWNSTREAM_SCAN_INTERVAL:-300}"
RELAY_UNIT="wifi-bridge-dhcp-helper.service"

parprouted_pid=""
current_ip=""
last_uplink_try=$(date +%s)
last_scan=0

log() { echo "wifi-bridge: $*"; }

wlan_ip() {
	ip -4 -o addr show dev "$WLAN_IF" scope global 2>/dev/null |
		awk '{split($4, a, "/"); print a[1]; exit}'
}

wlan_cidr() {
	ip -4 -o addr show dev "$WLAN_IF" scope global 2>/dev/null |
		awk '{print $4; exit}'
}

# parprouted only proxies for hosts it has seen ARP from. Probing every
# address of the upstream subnet on eth0 makes silent hosts reply, so they
# are learned (and reachable from upstream) right away.
scan_downstream() {
	(( DOWNSTREAM_SCAN_INTERVAL > 0 )) || return 0
	command -v arp-scan >/dev/null || return 0
	local cidr found
	cidr="$(wlan_cidr)"
	[[ -n "$cidr" ]] || return 0
	found="$(arp-scan --interface="$ETH_IF" --quiet --plain --retry=2 "$cidr" 2>/dev/null | wc -l)"
	last_scan=$(date +%s)
	log "scanned $cidr on $ETH_IF: $found host(s) answered"
}

stop_parprouted() {
	if [[ -n "$parprouted_pid" ]] && kill -0 "$parprouted_pid" 2>/dev/null; then
		kill "$parprouted_pid" 2>/dev/null
		wait "$parprouted_pid" 2>/dev/null
	fi
	parprouted_pid=""
}

start_parprouted() {
	# -d keeps it in the foreground so we can supervise it; its per-packet
	# debug output is discarded.
	parprouted -d "$WLAN_IF" "$ETH_IF" >/dev/null 2>&1 &
	parprouted_pid=$!
	log "parprouted started (pid $parprouted_pid)"
	# Give parprouted a moment to open its sockets before probing.
	sleep 2
	scan_downstream
}

apply_ip() {
	local new_ip="$1"
	stop_parprouted
	ip -4 addr flush dev "$ETH_IF" scope global
	if [[ -n "$new_ip" ]]; then
		ip addr add "$new_ip/32" dev "$ETH_IF"
		log "$ETH_IF <- $new_ip/32 (copied from $WLAN_IF)"
		start_parprouted
		systemctl try-restart "$RELAY_UNIT" || true
	else
		log "$WLAN_IF has no IPv4 address; bridge paused"
	fi
	current_ip="$new_ip"
}

# NetworkManager stops auto-connecting a profile after an authentication
# failure ("no secrets"), and the fallback profile (e.g. 2.4GHz, made by
# Raspberry Pi Imager) then stays active indefinitely. Periodically try to
# return to the preferred profile, but only when its SSID is visible on the
# preferred band, so a missing 5GHz AP does not cause a drop every interval.
uplink_visible() {
	local ssid esc line
	ssid="$(nmcli -g 802-11-wireless.ssid connection show "$UPLINK_CONN" 2>/dev/null)" || return 1
	[[ -n "$ssid" ]] || return 1
	# nmcli -g escapes ':' and '\'; the ssid read above is already escaped.
	esc="$ssid"
	while IFS= read -r line; do
		case "$UPLINK_BAND" in
		a) [[ "$line" == "$esc:5"* ]] && return 0 ;;
		bg) [[ "$line" == "$esc:2"* ]] && return 0 ;;
		*) [[ "$line" == "$esc:"* ]] && return 0 ;;
		esac
	done < <(nmcli -g SSID,FREQ device wifi list ifname "$WLAN_IF" --rescan no 2>/dev/null)
	return 1
}

ensure_uplink() {
	[[ -n "$UPLINK_CONN" ]] || return 0
	local active now
	active="$(nmcli -g GENERAL.CONNECTION device show "$WLAN_IF" 2>/dev/null)"
	[[ "$active" == "$UPLINK_CONN" ]] && return 0
	now=$(date +%s)
	(( now - last_uplink_try >= UPLINK_RETRY_INTERVAL )) || return 0
	last_uplink_try=$now
	if ! uplink_visible; then
		log "on '${active:-none}', '$UPLINK_CONN' not in range; staying"
		return 0
	fi
	log "on '${active:-none}'; switching back to '$UPLINK_CONN'"
	if nmcli --wait 60 connection up "$UPLINK_CONN" >/dev/null 2>&1; then
		log "switched to '$UPLINK_CONN'"
	else
		log "could not activate '$UPLINK_CONN'; NetworkManager will fall back"
	fi
}

cleanup() {
	log "stopping"
	stop_parprouted
	ip -4 addr flush dev "$ETH_IF" scope global 2>/dev/null
	exit 0
}
trap cleanup TERM INT

ip link set "$ETH_IF" up

# brcmfmac (Pi 3B+ / 4 built-in Wi-Fi) enables firmware ARP offload unless
# the interface is promiscuous. The offload swallows ARP requests for
# addresses other than the Pi's own, so upstream hosts intermittently fail
# to resolve downstream hosts (seconds-long stalls, ARP FAILED every ~10s).
# Promiscuous mode turns the offload off.
ip link set "$WLAN_IF" promisc on
# Let the kernel answer ARP on wlan0 for hosts routed via eth0 (the /32
# routes parprouted installs), including unicast ARP probes that
# parprouted does not answer. proxy_delay=0 replies to broadcasts at once.
# Not enabled on eth0: there it would answer for every upstream address and
# interfere with downstream hosts talking to each other.
echo 1 > "/proc/sys/net/ipv4/conf/$WLAN_IF/proxy_arp"
echo 0 > "/proc/sys/net/ipv4/neigh/$WLAN_IF/proxy_delay"

log "watching $WLAN_IF -> $ETH_IF every ${CHECK_INTERVAL}s"

while true; do
	ensure_uplink
	ip_now="$(wlan_ip)"
	if [[ "$ip_now" != "$current_ip" ]]; then
		apply_ip "$ip_now"
	elif [[ -n "$current_ip" ]] && ! kill -0 "$parprouted_pid" 2>/dev/null; then
		log "parprouted exited unexpectedly; restarting"
		start_parprouted
	elif [[ -n "$current_ip" ]] && (( DOWNSTREAM_SCAN_INTERVAL > 0 )) &&
		(( $(date +%s) - last_scan >= DOWNSTREAM_SCAN_INTERVAL )); then
		scan_downstream
	fi
	sleep "$CHECK_INTERVAL" &
	wait $!
done
