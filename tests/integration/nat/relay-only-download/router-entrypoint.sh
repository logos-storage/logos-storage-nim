#!/usr/bin/env bash

source "$(dirname "$0")/router-common.sh"

# Drop everything to and from the other NAT, so DCUtR can never open a direct
# connection. Traffic through the relay on bootstrap A is not affected.
iptables -I FORWARD -d "$BLOCKED_IP" -j DROP
iptables -I FORWARD -s "$BLOCKED_IP" -j DROP

echo "router ready (dropping traffic to and from $BLOCKED_IP, wan iface $wanif)"

hold_until_stopped
