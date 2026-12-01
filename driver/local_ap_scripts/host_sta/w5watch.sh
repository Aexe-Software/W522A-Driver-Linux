#!/bin/bash
# w5watch.sh — vlsicomm chip-wedge watchdog: probe the wifi L3 path, bounce the
# interface when the chip wedges. NO rmmod, NO driver reload — a 3s link bounce
# fully recovers the chip (verified: TX+RX dead state -> healthy in ~5s).
#
# Wedge signature it heals: after sustained bulk TX (tens of MB, A-MPDU) the chip
# stops both TX and RX completely (no beacons received, SYNs retransmit from the
# kernel but never reach the air, ARP FAILED) while association stays COMPLETED
# and link quality looks fine. Probe target = the AP itself (no WAN dependency).
L=/root/w5watch.log
K(){ echo "w5w: $*" > /dev/kmsg 2>/dev/null; }
FAIL=0
BOUNCES=0
K "started (probe 10s, bounce at 3 consecutive fails)"
while true; do
  sleep 10
  # bringup still in progress or wifi leg absent -> idle, nothing to probe
  ip link show w522a >/dev/null 2>&1 || { FAIL=0; continue; }
  ip addr show w522a | grep -q 'inet ' || { FAIL=0; continue; }
  if ping -I w522a -c 2 -W 2 192.168.0.1 >/dev/null 2>&1; then
    FAIL=0
  else
    FAIL=$((FAIL+1))
    echo "$(date +%T) probe fail #$FAIL" >> $L
  fi
  if [ $FAIL -ge 3 ]; then
    BOUNCES=$((BOUNCES+1))
    echo "$(date +%T) WEDGE detected -> interface bounce #$BOUNCES (total bounces: $BOUNCES)" >> $L
    K "wedge detected -> bounce #$BOUNCES"
    ip link set w522a down
    sleep 3
    ip link set w522a up
    FAIL=0
    sleep 90   # post-assoc transitional window is up to ~2.5 min (documented):
               # probing during it triggers pointless re-bounces
  fi
done
