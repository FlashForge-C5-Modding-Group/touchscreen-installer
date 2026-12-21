#!/bin/sh
# x86-64 SDL demo only. Never invokes the real installer; the only file it
# writes is a /tmp marker for the demo Wi-Fi connection.
# OC_DEMO_OFFLINE=1 starts without internet (the Wi-Fi screens); the demo
# networks accept any 8 to 63 character password. OC_DEMO_INSTALLED=0.0.7.9
# shows the up-to-date screen. OC_DEMO_256=1 is a 256 MB printer (HelixScreen
# not recommended, with its warning page).
DEMO_ONLINE=/tmp/opencreator-demo-online
case "$1" in
    check)
        echo "MODEL ${OC_MACHINE:-Creator5Pro} ${OC_PID:-0029}"
        if [ "${OC_DEMO_OLD_KERNEL:-0}" = 1 ]; then
            echo 'KERNEL MISMATCH 1.9.0'
        else
            echo 'KERNEL OK 2.0.7'
        fi
        echo 'STAGE Demo mode: no printer files will be changed'
        if [ "${OC_DEMO_256:-0}" = 1 ]; then
            echo 'MEMORY 225'
            echo 'NOHELIX'
        else
            echo 'MEMORY 470'
        fi
        echo 'WARN Demo warning: backup drive has 120 MB free'
        echo 'BACKUP /tmp/opencreator-installer-demo/opencreator-20260101T000000Z-1'
        # OC_DEMO_INSTALLED=<version>: a previous install of that version
        # (this installer's version shows the up-to-date screen).
        if [ -n "${OC_DEMO_INSTALLED:-}" ]; then
            echo "VERSION ${OC_DEMO_VERSION:-0.2.0}"
            echo "RELEASE Public Beta 0.2.0"
            echo "PREVIOUS $OC_DEMO_INSTALLED soc fluidd yes"
        fi
        if [ "${OC_DEMO_OFFLINE:-0}" = 1 ] && [ ! -e "$DEMO_ONLINE" ]; then
            echo 'NETWORK DOWN'
        else
            echo 'NETWORK OK'
        fi ;;
    wifi-scan)
        echo 'STAGE Scanning for Wi-Fi networks'; sleep 2
        [ -e "$DEMO_ONLINE" ] || [ "${OC_DEMO_OFFLINE:-0}" != 1 ] && echo 'WIFINOW Home WiFi'
        echo 'WIFI -45 1 Home WiFi'
        echo 'WIFI -58 1 Home WiFi 5G'
        echo 'WIFI -67 1 NETGEAR42'
        echo 'WIFI -74 0 Coffee Shop Guest'
        echo 'WIFI -81 1 DIRECT-HP-Printer' ;;
    wifi-connect)
        echo "STAGE Connecting to $OC_WIFI_SSID"; sleep 2
        # Like the real backend: WPA passwords are 8 to 63 characters.
        if [ -n "$OC_WIFI_PSK" ] && { [ ${#OC_WIFI_PSK} -lt 8 ] || [ ${#OC_WIFI_PSK} -gt 63 ]; }; then
            echo "ERROR Wi-Fi passwords are 8 to 63 characters"
            exit 1
        fi
        : > "$DEMO_ONLINE"
        echo "STAGE Clock set: $(date -u '+%Y-%m-%d %H:%M UTC')"
        echo "STAGE Connected to $OC_WIFI_SSID" ;;
    install)
        echo 'PROGRESS 0 5'
        echo 'STAGE Simulating backup of PROGRAM, Moonraker, OpenCreator and web UIs'; sleep 1
        echo 'PROGRESS 1 5'
        echo 'STAGE Simulating Entware and LoopScript'; sleep 1
        echo 'PROGRESS 2 5'
        if [ "$4" = soc ]; then
            echo "STAGE Simulating Kalico, Moonraker, Mainsail and Fluidd (serving $5)"; sleep 1
        else
            echo 'STAGE Simulating the socat bridge'; sleep 1
        fi
        echo 'PROGRESS 3 5'
        echo "STAGE GrumpyScreen choice: $6"; sleep 1
        echo 'PROGRESS 5 5'
        echo 'STAGE Demo complete, no changes made' ;;
    restore)
        for i in 1 2 3; do echo "PROGRESS $i 3"; echo "STAGE Simulating restore step $i"; sleep 1; done
        echo 'STAGE Demo restore complete, no changes made' ;;
    rollback|stock-reset)
        for i in 1 2 3; do echo "PROGRESS $i 3"; echo "STAGE Simulating rollback step $i"; sleep 1; done
        echo 'STAGE Demo rollback complete, no changes made' ;;
    cleanup)
        for i in 1 2 3; do echo "PROGRESS $i 3"; echo "STAGE Simulating cleanup step $i"; sleep 1; done
        echo 'STAGE Demo cleanup complete, no changes made' ;;
    sysinfo)
        sleep 1
        echo "INFO Model|${OC_MACHINE:-Creator5Pro} (PID ${OC_PID:-0029})"
        echo 'SERIAL SNMQDEMO0001'
        echo 'INFO Serial number|SNMQDEMO0001'
        echo 'INFO RAM|512 MB (470 MB usable)'
        echo 'INFO eMMC|8 GB (7456 MB)'
        echo 'INFO /usr/data|3120 MB free of 5640 MB'
        echo 'INFO FlashForge firmware|1.9.9'
        echo 'INFO Kernel package|2.0.7'
        echo 'INFO MCU firmware|0e7985bd2'
        echo 'INFO OpenCreator|0.2.0, soc'
        echo 'INFO IP address|wlan0 192.168.1.42'
        echo 'INFOFILE /tmp/opencreator-installer-demo/system-info.txt' ;;
    support-logs)
        echo 'STAGE Collecting logs'; sleep 1
        echo 'LOGFILE /tmp/opencreator-installer-demo/support-20260101T000000Z.tar.gz'
        echo 'STAGE Logs saved (demo, nothing written)' ;;
    serial-set)
        sleep 1
        case $OC_SERIAL in
            ''|*[!A-Za-z0-9-]*) echo 'ERROR A serial number is 4 to 32 letters, digits or dashes; nothing was changed'; exit 1 ;;
        esac
        if [ ${#OC_SERIAL} -lt 4 ] || [ ${#OC_SERIAL} -gt 32 ]; then
            echo 'ERROR A serial number is 4 to 32 letters, digits or dashes; nothing was changed'; exit 1
        fi
        echo "SERIAL $OC_SERIAL"
        echo "STAGE Serial number set: SNMQDEMO0001 -> $OC_SERIAL (demo, nothing written)" ;;
    model-set)
        sleep 1
        case $OC_MODEL in
            Creator5) pid=0028 ;;
            Creator5Pro) pid=0029 ;;
            *) echo "ERROR Unknown model '$OC_MODEL'"; exit 1 ;;
        esac
        echo "MODEL $OC_MODEL $pid"
        echo "STAGE Model changed to $OC_MODEL (demo, nothing written). Restart the printer to use it" ;;
    *) echo 'ERROR Unknown demo action'; exit 1 ;;
esac
