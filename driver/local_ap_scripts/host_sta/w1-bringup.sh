#!/bin/bash
# W1 WiFi bring-up v6 (idempotent, patient, settle-aware, live-kmsg-instrumented):
#   w1g16 -> aml_sdio -> loop { rebind if bus empty -> settle 60s -> insmod vlsicomm }
#   Warm-reboot chips are "dirty": the driver probe takes the mmc_hw_reset path,
#   drops the card, and the insmod fails. Re-enumerate + >=60s settle -> success.
#   Progress logged to /dev/kmsg (netconsole visibility).
K(){ echo "w1b: $* up=$(cut -d' ' -f1 /proc/uptime)" > /dev/kmsg 2>/dev/null; }
P=/root/w1g16
D=/sys/bus/platform/drivers/meson-gx-mmc
KO=/root/w522a/driver/vlsicomm.ko
END=$(( $(date +%s) + 720 ))

grep -q '^w1g16 ' /proc/modules || insmod $P/w1g16.ko $(tr '\n' ' ' < $P/params.txt)
modprobe aml_sdio 2>/dev/null
K "start (12min budget)"

# v6: chip-FW bug workaround. The vlsicomm AC_BE queue (DSCP0/TID0) never
# transmits a single frame; latency_classify rescues only ICMP/ARP/DHCP/EAPOL
# into AC_VO, so plain TCP/UDP over wifi dies (SYN leaves the kernel, never
# reaches the air). Steer ALL egress on w522a to the working AC_VO queue via
# DSCP CS6 (TID6). The rule matches by -o at packet time, so it is safe to add
# before the interface exists. Idempotent.
iptables -t mangle -C POSTROUTING -o w522a -j DSCP --set-dscp-class CS6 2>/dev/null || \
  iptables -t mangle -A POSTROUTING -o w522a -j DSCP --set-dscp-class CS6
K "v6 mangle-cs6-acvo rc=$?"
# future-proofing for IPv6 (currently link-local only); failure is non-fatal
ip6tables -t mangle -C POSTROUTING -o w522a -j DSCP --set-dscp-class CS6 2>/dev/null || \
  ip6tables -t mangle -A POSTROUTING -o w522a -j DSCP --set-dscp-class CS6 2>/dev/null || true

TRY=0
while [ $(date +%s) -lt $END ]; do
  ip link show w522a >/dev/null 2>&1 && break
  TRY=$((TRY+1))
  N=$(ls /sys/bus/sdio/devices/ 2>/dev/null | wc -l)
  if [ "$N" -lt 7 ]; then
    K "try$TRY rebind (devs=$N)"
    echo fe088000.mmc > $D/unbind 2>/dev/null
    sleep 2
    echo fe088000.mmc > $D/bind 2>/dev/null
  else
    K "try$TRY bus-ok (devs=$N)"
  fi
  sleep 60
  N=$(ls /sys/bus/sdio/devices/ 2>/dev/null | wc -l)
  if [ "$N" -ge 7 ]; then
    if ! grep -q '^vlsicomm ' /proc/modules; then
      insmod $KO poll_interval_us=10000 adaptive_poll=0 2>/dev/null
      K "try$TRY insmod rc=$?"
    fi
  else
    K "try$TRY bus-lost after settle (devs=$N)"
  fi
  sleep 10
done

if ! ip link show w522a >/dev/null 2>&1; then
  K "FAILED w522a never appeared (tries=$TRY)"
  echo "w1-bringup: w522a did not appear after $TRY tries"
  exit 1
fi

systemctl start --no-block wpa_supplicant@w522a.service 2>/dev/null
K "SUCCESS w522a up (tries=$TRY)"
echo "w1-bringup: w522a up"
exit 0
