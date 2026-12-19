#!/usr/bin/env bash
# Read-only host witness. The app pid, when present, comes from the test and must
# match the current app process on this exact disposable emulator.
set -euo pipefail
DEVICE="${1:?device required}"
EXPECTED_PID="${2:-}"
[[ "$DEVICE" =~ ^emulator-[0-9]+$ && ( -z "$EXPECTED_PID" || "$EXPECTED_PID" =~ ^[1-9][0-9]*$ ) ]] || exit 2
on_guest() { adb -s "$DEVICE" shell "$@"; }
[[ "$(on_guest getprop ro.kernel.qemu | tr -d '\r\n')" == 1 ]] || exit 2
[[ "$(on_guest id -u | tr -d '\r\n')" == 0 ]] || exit 2
if [[ -n "$EXPECTED_PID" ]]; then
  actual=$(on_guest pidof app.otpanda | tr -d '\r\n')
  [[ "$actual" == "$EXPECTED_PID" ]] || exit 2
fi
on_guest iptables -C OUTPUT '!' -o lo -j REJECT
on_guest ip6tables -C OUTPUT '!' -o lo -j REJECT
v4=$(on_guest iptables -S OUTPUT | tr -d '\r' | sed -n '2p')
v6=$(on_guest ip6tables -S OUTPUT | tr -d '\r' | sed -n '2p')
[[ "$v4" == '-A OUTPUT ! -o lo -j REJECT' || "$v4" == '-A OUTPUT ! -o lo -j REJECT --reject-with icmp-port-unreachable' ]] || exit 3
[[ "$v6" == '-A OUTPUT ! -o lo -j REJECT' || "$v6" == '-A OUTPUT ! -o lo -j REJECT --reject-with icmp6-port-unreachable' ]] || exit 3
printf '%s\n' 'Verified top-priority IPv4/IPv6 guest egress rules; loopback only'
