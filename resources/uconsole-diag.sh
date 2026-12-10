#!/bin/sh
#
# Collect boot diagnostics into /boot/diag.txt.
#
# /boot is the FAT boot partition, so the file can be read from any PC by just
# plugging the SD card in - no working display or network needed. This is the
# only way to debug a machine whose panel shows garbage.
#
# The most important lines for the uConsole panel problem are
#
#   === panel driver module       (which panel_ver the driver was started with)
#   === dmesg (panel / dsi / ...) ("panel_id: rdid=... -> new/old init sequence")
#   === devicetree: dsi / panel   (compatible, reset-gpio(s), rotation, string + hex)
#
# so keep the layout stable - docs/panel-v3-diagnosis.md refers to it.

out=/boot/diag.txt

dt_prop() {
    # p1: node, p2: property name
    # prints the printable part (string properties like compatible/rotation) and
    # the raw bytes in hex, so numeric properties such as reset-gpio are visible
    # too (a plain `tr -d '\0'` used to hide them completely)
    [ -e "$1/$2" ] || return 0
    printf '%s = ' "$2"
    tr -cd '[:print:]' < "$1/$2"
    printf ' [hex:'
    od -An -v -tx1 < "$1/$2" | tr -s ' \n' ' '
    printf ']\n'
}

{
    echo "=== date"
    date -u
    echo "=== uname"
    uname -a
    echo "=== cmdline"
    cat /proc/cmdline 2> /dev/null
    echo "=== dmesg line count"
    dmesg 2> /dev/null | wc -l

    echo "=== /boot/config.txt"
    cat /boot/config.txt 2> /dev/null

    echo "=== /boot/overlays (uconsole related)"
    ls /boot/overlays 2> /dev/null | grep -i -E 'uconsole|clockwork' || echo "(none)"
    echo "=== /boot files"
    ls -l /boot 2> /dev/null | head -n 40

    echo "=== modules (cwu50 / drm / panel / backlight)"
    lsmod 2> /dev/null | grep -i -E 'cwu|drm|panel|backlight' || echo "(none)"

    echo "=== panel driver module"
    modinfo -p panel-cwu50 2> /dev/null || echo "(modinfo panel-cwu50 failed)"
    for p in /sys/module/panel_cwu50/parameters/*; do
        [ -e "$p" ] || continue
        printf '%s = %s\n' "$p" "$(cat "$p" 2> /dev/null)"
    done
    echo "=== /etc/modprobe.d"
    grep -Hs . /etc/modprobe.d/*.conf 2> /dev/null || echo "(no *.conf)"

    echo "=== drm connectors"
    for f in /sys/class/drm/*/status; do
        [ -e "$f" ] || continue
        printf '%s: %s\n' "$f" "$(cat "$f" 2> /dev/null)"
    done
    echo "--- enabled/dpms/modes"
    for f in /sys/class/drm/*/enabled /sys/class/drm/*/dpms; do
        [ -e "$f" ] || continue
        printf '%s: %s\n' "$f" "$(cat "$f" 2> /dev/null)"
    done
    for f in /sys/class/drm/*/modes; do
        [ -e "$f" ] || continue
        printf '%s:\n' "$f"
        cat "$f" 2> /dev/null
    done

    echo "=== backlight"
    for b in /sys/class/backlight/*; do
        [ -e "$b" ] || continue
        printf '%s: brightness=%s max=%s actual=%s\n' "$b" \
            "$(cat "$b/brightness" 2> /dev/null)" \
            "$(cat "$b/max_brightness" 2> /dev/null)" \
            "$(cat "$b/actual_brightness" 2> /dev/null)"
    done

    echo "=== devicetree: dsi / panel nodes"
    for n in /sys/firmware/devicetree/base/soc/*dsi*/panel@* /sys/firmware/devicetree/base/*dsi*/panel@*; do
        [ -e "$n" ] || continue
        echo "-- $n"
        ls "$n"
        dt_prop "$n" compatible
        dt_prop "$n" reset-gpio
        dt_prop "$n" reset-gpios
        dt_prop "$n" rotation
    done

    echo "=== mipi-dsi devices"
    for d in /sys/bus/mipi-dsi/devices/*; do
        [ -e "$d" ] || continue
        printf '%s: driver=%s' "$d" "$(basename "$(readlink -f "$d/driver" 2> /dev/null)" 2> /dev/null)"
        [ -e "$d/dsi_state" ] && printf ' dsi_state=%s' "$(cat "$d/dsi_state" 2> /dev/null)"
        printf '\n'
    done

    echo "=== dmesg (panel / dsi / drm / backlight)"
    dmesg 2> /dev/null | grep -i -E 'cwu|cwu50|panel|dsi|drm|backlight|vcio|v3d|i2c|axp' || echo "(nothing matched)"

    echo "=== dmesg (last 400 lines)"
    dmesg 2> /dev/null | tail -n 400

    echo "=== done"
} > "$out" 2>&1

sync
