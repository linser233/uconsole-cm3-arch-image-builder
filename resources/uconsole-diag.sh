#!/bin/sh
#
# Collect boot diagnostics into /boot/diag.txt.
#
# /boot is the FAT boot partition, so the file can be read from any PC by just
# plugging the SD card in - no working display or network needed. This is the
# only way to debug a machine whose panel shows garbage.

out=/boot/diag.txt

dt_prop() {
    # p1: node, p2: property name
    [ -e "$1/$2" ] || return 0
    printf '%s = ' "$2"
    tr -d '\0' < "$1/$2"
    printf '\n'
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

    echo "=== drm connectors"
    for f in /sys/class/drm/*/status; do
        [ -e "$f" ] || continue
        printf '%s: %s\n' "$f" "$(cat "$f" 2> /dev/null)"
    done
    echo "--- enabled/modes"
    for f in /sys/class/drm/*/modes; do
        [ -e "$f" ] || continue
        printf '%s:\n' "$f"
        cat "$f" 2> /dev/null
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

    echo "=== dsi_state sysfs"
    for f in /sys/bus/mipi-dsi/devices/*/dsi_state; do
        [ -e "$f" ] || continue
        printf '%s: %s\n' "$f" "$(cat "$f" 2> /dev/null)"
    done

    echo "=== dmesg (panel / dsi / drm / backlight)"
    dmesg 2> /dev/null | grep -i -E 'cwu|cwu50|dsi|panel|drm|backlight|vcio|v3d|i2c|axp' || echo "(nothing matched)"

    echo "=== dmesg (last 400 lines)"
    dmesg 2> /dev/null | tail -n 400

    echo "=== done"
} > "$out" 2>&1

sync
