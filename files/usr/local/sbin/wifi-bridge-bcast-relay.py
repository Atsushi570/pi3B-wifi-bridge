#!/usr/bin/env python3
"""Relay UDP broadcast / multicast discovery packets between wlan0 and eth0.

The proxy-ARP bridge routes unicast IPv4 between the two sides, but
broadcasts and multicasts stay on the side they were sent on. Device
discovery (ECHONET Lite, SSDP, ...) relies on them, so apps on the Wi-Fi
side cannot find devices behind the bridge.

This relay copies matching frames to the other interface at layer 2:
the IP packet (including the source address) is left untouched and only
the Ethernet header is rewritten. Devices therefore answer the original
sender directly, and those unicast replies cross the bridge normally.

Matching: IPv4 / UDP, destination port in RELAY_PORTS, and destination
address is 255.255.255.255, the directed broadcast of wlan0's subnet, or
one of RELAY_GROUPS. Frames sent by this host are never relayed, which
prevents loops.

Configuration (environment, normally from /etc/default/wifi-bridge):
  WLAN_IF, ETH_IF        interface names (default wlan0 / eth0)
  BCAST_RELAY_PORTS      space-separated UDP ports (e.g. "3610 1900")
  BCAST_RELAY_GROUPS     space-separated multicast groups to join and relay
"""
import ipaddress
import os
import select
import socket
import struct
import subprocess
import sys
import time

ETH_P_IP = 0x0800
PACKET_OUTGOING = 4
SUBNET_REFRESH_SEC = 30


def log(msg):
    print(f"bcast-relay: {msg}", flush=True)


def iface_mac(ifname):
    with open(f"/sys/class/net/{ifname}/address") as f:
        return bytes.fromhex(f.read().strip().replace(":", ""))


def wlan_broadcast(ifname):
    """Directed broadcast address of ifname's first global IPv4 address."""
    out = subprocess.run(
        ["ip", "-4", "-o", "addr", "show", "dev", ifname, "scope", "global"],
        capture_output=True, text=True,
    ).stdout.split()
    if "inet" not in out:
        return None
    net = ipaddress.ip_interface(out[out.index("inet") + 1]).network
    return net.broadcast_address.packed


def multicast_mac(group):
    g = socket.inet_aton(group)
    return bytes([0x01, 0x00, 0x5E, g[1] & 0x7F, g[2], g[3]])


def join_groups(groups, ifnames):
    """Join groups so the NIC / AP actually deliver the multicast frames."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for ifname in ifnames:
        idx = socket.if_nametoindex(ifname)
        for g in groups:
            mreqn = socket.inet_aton(g) + socket.inet_aton("0.0.0.0") + struct.pack("@i", idx)
            try:
                s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreqn)
            except OSError as e:
                log(f"join {g} on {ifname} failed: {e}")
    return s  # keep open: memberships last as long as the socket


def main():
    wlan = os.environ.get("WLAN_IF", "wlan0")
    eth = os.environ.get("ETH_IF", "eth0")
    ports = {int(p) for p in os.environ.get("BCAST_RELAY_PORTS", "").split()}
    groups = os.environ.get("BCAST_RELAY_GROUPS", "").split()
    if not ports:
        log("BCAST_RELAY_PORTS is empty; nothing to do")
        return 0

    ifaces = [wlan, eth]
    macs = {i: iface_mac(i) for i in ifaces}
    own_macs = set(macs.values())
    group_addrs = {socket.inet_aton(g): multicast_mac(g) for g in groups}
    socks = {}
    for i in ifaces:
        s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ETH_P_IP))
        s.bind((i, 0))
        socks[s] = i
    _membership = join_groups(groups, ifaces)  # noqa: F841 (must stay alive)

    log(f"relaying UDP ports {sorted(ports)} groups {groups or '-'} between {wlan} and {eth}")
    bcast = None
    next_refresh = 0.0
    counts = {}
    next_report = time.time() + 3600

    while True:
        now = time.time()
        if now >= next_refresh:
            bcast = wlan_broadcast(wlan)
            next_refresh = now + SUBNET_REFRESH_SEC
        if now >= next_report:
            if counts:
                log("relayed in the last hour: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))
            counts.clear()
            next_report = now + 3600

        ready, _, _ = select.select(list(socks), [], [], 5)
        for s in ready:
            frame, addr = s.recvfrom(65535)
            src_if = socks[s]
            if addr[2] == PACKET_OUTGOING or len(frame) < 14 + 20 + 8:
                continue
            if frame[6:12] in own_macs:
                continue
            ip = frame[14:]
            ihl = (ip[0] & 0x0F) * 4
            if ip[0] >> 4 != 4 or ip[9] != 17 or len(ip) < ihl + 8:
                continue
            if struct.unpack("!H", ip[6:8])[0] & 0x1FFF:
                continue  # non-first fragment: no UDP header
            dport = struct.unpack("!H", ip[ihl + 2:ihl + 4])[0]
            if dport not in ports:
                continue
            dst = ip[16:20]
            if dst == b"\xff\xff\xff\xff" or (bcast and dst == bcast):
                dst_mac = b"\xff" * 6
            elif dst in group_addrs:
                dst_mac = group_addrs[dst]
            else:
                continue
            out_if = eth if src_if == wlan else wlan
            out_sock = next(k for k, v in socks.items() if v == out_if)
            try:
                out_sock.send(dst_mac + macs[out_if] + frame[12:14] + ip)
            except OSError as e:
                log(f"send on {out_if} failed: {e}")
                continue
            key = f"{src_if}->{out_if}:{dport}"
            counts[key] = counts.get(key, 0) + 1


if __name__ == "__main__":
    sys.exit(main())
