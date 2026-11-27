#!/usr/bin/env bash
# Show the state of the Wi-Fi bridge for troubleshooting.
set -u
# shellcheck disable=SC1091
source /etc/default/wifi-bridge 2>/dev/null || true
WLAN_IF="${WLAN_IF:-wlan0}"
ETH_IF="${ETH_IF:-eth0}"

section() { printf '\n--- %s ---\n' "$*"; }

section "Regulatory domain"
iw reg get 2>/dev/null | sed -n '1,3p'
section "Wi-Fi link ($WLAN_IF)"
iw dev "$WLAN_IF" link
section "Addresses"
ip -4 -br addr show dev "$WLAN_IF"
ip -4 -br addr show dev "$ETH_IF"
section "Host routes for downstream clients (added by parprouted)"
ip -4 route show dev "$ETH_IF"
section "Neighbors on $ETH_IF"
ip -4 neigh show dev "$ETH_IF"
section "ip_forward"
sysctl net.ipv4.ip_forward
section "Services"
systemctl --no-pager --lines=0 status wifi-bridge.service wifi-bridge-dhcp-helper.service
section "Recent log"
journalctl --no-pager -n 20 -u wifi-bridge.service -u wifi-bridge-dhcp-helper.service
