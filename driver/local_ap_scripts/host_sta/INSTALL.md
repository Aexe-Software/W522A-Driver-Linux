# host_sta/ — W522A STA-mode host-side bring-up (Tanix W2 / Amlogic / Ubuntu)

Deployed and validated on: kernel 6.18.64-meson64, Ubuntu 26.10, W155S1 SDIO module,
warm and cold boots, real cable-pull failover (see driver CHANGELOG.md, 2026-11-30 entries).

## Prerequisites (driver side, done from the repo root)

1. Build and install the kernel modules (see repo `install.sh`):
   - `aml_sdio.ko`, `vlsicomm.ko` -> `/lib/modules/$(uname -r)/kernel/drivers/net/wireless/aml-w1/`
     (verify: `modinfo -n aml_sdio vlsicomm`), then `depmod -a`.
   - `w1g16.ko` (32 kHz sleep-clock module) + `params.txt` -> `/root/w1g16/`
     (loaded by explicit insmod from there — NOT via modprobe).
2. RF calibration firmware present: `/lib/firmware/aml/aml_wifi_rf.txt`,
   `/lib/firmware/aml/aml_wifi_rf_fn_link.txt` (generic vendor tables).
3. Driver external configs installed: `cp driver/local_ap_scripts/aml_wifi_drv_cfg_*.conf
   /etc/aml-wifi/` (+ `wifimac.txt` with the station MAC). The driver reads role
   profiles from `/etc/aml-wifi/` — dmesg shows `W522A: ... external-profile base
   applied`; `/lib/firmware/aml/` holds only the RF tables.
4. SDIO host node enabled in the device tree (`fe088000.mmc`; reference dts/dtb
   in the driver tree root).

## Install (host side)

    install -m 755 w1-bringup.sh  w5watch.sh   /usr/local/sbin/
    install -m 644 w1-bringup.service w5watch.service /etc/systemd/system/
    install -m 644 20-w522a.network /etc/systemd/network/
    install -d /etc/systemd/system/wpa_supplicant@w522a.service.d
    install -m 644 wpa_supplicant@w522a.service.override.conf \
        /etc/systemd/system/wpa_supplicant@w522a.service.d/override.conf

    # wpa credentials (template -> real file; keep it secret, 0600):
    cp wpa_supplicant-w522a.conf.template /etc/wpa_supplicant/wpa_supplicant-w522a.conf
    chmod 600 /etc/wpa_supplicant/wpa_supplicant-w522a.conf
    $EDITOR /etc/wpa_supplicant/wpa_supplicant-w522a.conf   # set ssid/psk

    systemctl daemon-reload
    networkctl reload
    systemctl enable --now w1-bringup.service w5watch.service
    systemctl enable wpa_supplicant@w522a.service   # started by bringup via --no-block

Reboot and watch: `journalctl -fu w1-bringup` / `dmesg | grep w1b:` (see the big guide
W522A-WIFI-BRINGUP.md for the marker table and validation procedures).

## Files

- `w1-bringup.sh`     — one-shot bring-up: clock module, SDIO rebind/settle loop, driver
                        insmod (poll_interval_us=10000 adaptive_poll=0), mangle CS6 rule,
                        `--no-block` wpa start. Idempotent, 12-minute budget.
- `w5watch.sh`        — chip-wedge watchdog: probe wifi L3 path every 10 s; 3 consecutive
                        fails -> interface bounce (recovers a fully wedged chip in ~5 s).
- `w1-bringup.service`, `w5watch.service` — systemd units.
- `20-w522a.network`  — systemd-networkd profile: inert DHCP + RouteMetric=600 (fallback leg).
- `wpa_supplicant-w522a.conf.template` — credentials template (edit ssid/psk).
- `wpa_supplicant@w522a.service.override.conf` — drop-in: ordering + restart policy.

## Hard rules (do not violate on a live system)

- NEVER `rmmod vlsicomm` on a live box (SDIO teardown wedges/crashes the box).
  Recovery of the wifi chip = `ip link set w522a down; sleep 3; ip link set w522a up`
  (that is exactly what w5watch does).
- Do not add a static `Address=` to 20-w522a.network (route-hijack "network death").
- Module params from modprobe.d are NOT applied to vlsicomm (it is insmod'ed with
  explicit args by w1-bringup.sh; change params there + reboot).
