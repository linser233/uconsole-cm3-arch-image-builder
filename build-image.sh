#!/usr/bin/env bash

# quit on error
set -e

###############################################################
# Preparation 
###############################################################

source shlib/misc.lib
source shlib/image-ops.lib
source shlib/uconsole.lib

if ! check_is_root; then
    printf "This tool requires root privilege!\n"
    exit 1
fi

error_handler() {
    printf "Got error, cleaning up...\n"

	if [[ $(findmnt -M "${WORKING_DIR}/mount_point") ]]; then
		umount -R "${WORKING_DIR}/mount_point" || :
		losetup -d "${_LOOP_DEVICE}"
	fi
	if [ -f "${_IMAGE_FILE_PATH}" ]; then
		printf "You might want to delete %s manually.\n" "${_IMAGE_FILE_PATH}"
		printf "That file will NOT be overwritten if exists.\n"
	fi
	exit
}

BUILDER_CONFIG_FILE=$1
BUILDER_CONFIG_FILE=${BUILDER_CONFIG_FILE:-settings.env}
[ -f "$BUILDER_CONFIG_FILE" ] && source "$BUILDER_CONFIG_FILE" || {
    printf "Settings(%s) load failed! Exiting!\n" "$BUILDER_CONFIG_FILE"
    exit 1
}

# pick the kernel package and make sure it can drive the installed panel
# do this before anything is written to disk, so a mismatch fails fast
if ! uc_prepare_kernel_and_panel; then
    exit 1
fi

trap error_handler ERR EXIT

mkdir -p "${WORKING_DIR}"
mkdir -p "${WORKING_DIR}/mount_point"

_IMAGE_FILE_PATH="${WORKING_DIR}/${IMAGE_NAME}"
_MOUNT_POINT=$(readlink -e "${WORKING_DIR}/mount_point")
_PACSTRAP_EXTRA_PARAMS=()

# check if a custom pacman config is provided
# otherwise pacman will use host system's config
if [ -n "$PACSTRAP_PACMAN_CONFIG" ]; then
    _PACSTRAP_EXTRA_PARAMS+=("-C")
    _PACSTRAP_EXTRA_PARAMS+=("$PACSTRAP_PACMAN_CONFIG")
fi

###############################################################
# Build OS image - Step 1 - Create partitions
###############################################################

# create empty image
create_image "${_IMAGE_FILE_PATH}" "${IMAGE_SIZE}"

# write partition table
initialize_partition_table_mbr "${_IMAGE_FILE_PATH}" "${MBR_PARTITION_SETUP[@]}"

# make image a loop device
_LOOP_DEVICE=$(losetup -f -P --show "${_IMAGE_FILE_PATH}")

# sometimes the partition table is not loaded(we're fast XD)
partprobe "${_LOOP_DEVICE}"

# containers have no udev, so the /dev/<loop>pN nodes for the freshly scanned
# partitions are missing even though the kernel knows about them. Create them
# from sysfs (on a normal system with udev they already exist and this is a no-op).
for _sysdir in /sys/class/block/"$(basename "${_LOOP_DEVICE}")"p*; do
    [ -e "${_sysdir}" ] || continue
    _part_name=$(basename "${_sysdir}")
    if [ -e "/dev/${_part_name}" ]; then
        continue
    fi
    _part_major=$(cut -d: -f1 "${_sysdir}/dev")
    _part_minor=$(cut -d: -f2 "${_sysdir}/dev")
    printf "Creating missing device node /dev/%s (%s:%s)\n" "${_part_name}" "${_part_major}" "${_part_minor}"
    mknod "/dev/${_part_name}" b "${_part_major}" "${_part_minor}"
done

# format partitions
format_partitions "${_LOOP_DEVICE}" "${MBR_PARTITION_SETUP[@]}"

# mount the partition
mount_partitions "${_LOOP_DEVICE}" "${_MOUNT_POINT}" "${MBR_PARTITION_SETUP[@]}"

###############################################################
# Build OS image - Step 2 - Prepare rootfs
###############################################################

# bootstrap rootfs
pacstrap -G -M "${_PACSTRAP_EXTRA_PARAMS[@]}" "${_MOUNT_POINT}" base "${PACSTRAP_PACKAGES[@]}"

# prepare swap file
if [ "$SWAP_SIZE" -gt 0 ]; then
    dd if=/dev/zero of="${_MOUNT_POINT}/swapfile" bs=1M count=${SWAP_SIZE}
    chmod 0600 "${_MOUNT_POINT}/swapfile"
    mkswap "${_MOUNT_POINT}/swapfile"
fi

# copy resources, do this BEFORE installing offline packages
for entry in "${INSTALL_STATIC_FILES[@]}"; do
    source_file=$(cut -d':' -f1 <<< "${entry}")
    dest_location=$(cut -d':' -f2 <<< "${entry}")
    file_mode=$(cut -d':' -f3 <<< "${entry}")

    if [ "$file_mode" = "link" ]; then
        ln -sfT "${source_file}" "${_MOUNT_POINT}/${dest_location}"
        continue
    fi

    [ -n "$file_mode" ] || file_mode=644

    install -Dm"${file_mode}" "${source_file}" "${_MOUNT_POINT}/${dest_location}"
done

# the unified cwu50 kernel ships one overlay per compute module instead of the
# single "uconsole" overlay, so config.txt has to use those names
if [ "${UCONSOLE_OVERLAY_KIND}" = "clockworkpi" ]; then
    printf "Adapting /boot/config.txt to the clockworkpi-uconsole-* overlays\n"
    sed -i \
        -e 's|^dtoverlay=uconsole,cm4,hwi2c|dtoverlay=clockworkpi-uconsole-cm4,cm4,hwi2c|' \
        -e 's|^dtoverlay=uconsole,hwi2c|dtoverlay=clockworkpi-uconsole-cm4s,hwi2c|' \
        -e 's|^dtoverlay=uconsole$|dtoverlay=clockworkpi-uconsole-cm3|' \
        "${_MOUNT_POINT}/boot/config.txt"
fi

# panel specific config.txt tweaks
# the v3 panel (TXW500242B0-FPC-00) shares its reset/ID strap with SPI0 CE0
if [ -n "${PANEL_EXTRA_CONFIG[*]}" ]; then
    printf "Adding panel config for %s to /boot/config.txt\n" "${UCONSOLE_PANEL}"
    {
        printf "\n[all]\n"
        printf "# uConsole panel: %s\n" "${UCONSOLE_PANEL}"
        for line in "${PANEL_EXTRA_CONFIG[@]}"; do
            [ -n "$line" ] || continue
            printf "%s\n" "$line"
        done
    } >> "${_MOUNT_POINT}/boot/config.txt"
fi

# install offline packages
# the kernel package is appended here, it carries the uConsole panel driver
_EXTRA_PACKAGES=()
for entry in "${INSTALL_EXTRA_PACKAGES[@]}"; do
    [ -n "$entry" ] || continue
    _EXTRA_PACKAGES+=("$entry")
done
if [ -n "${UCONSOLE_KERNEL_PKG}" ]; then
    _KERNEL_ALREADY_LISTED=0
    for entry in "${_EXTRA_PACKAGES[@]}"; do
        if [ "$entry" = "${UCONSOLE_KERNEL_PKG}" ]; then
            _KERNEL_ALREADY_LISTED=1
            break
        fi
    done
    if [ "$_KERNEL_ALREADY_LISTED" -eq 0 ]; then
        _EXTRA_PACKAGES+=("${UCONSOLE_KERNEL_PKG}")
    fi
fi

if [ 0 -lt "${#_EXTRA_PACKAGES[@]}" ]; then
    pacstrap -G -M -U "${_PACSTRAP_EXTRA_PARAMS[@]}" "${_MOUNT_POINT}" "${_EXTRA_PACKAGES[@]}"
fi

# Force the panel init sequence.
#
# On the CM3 the driver decides between the old and the new panel sequence by
# reading the panel ID (DCS 0x04) over DSI, and that read is what fails on the
# v3 panel (TXW500242B0-FPC-00): the screen lights up but shows garbage. The
# sequence is compiled into the module, so the only knob is the "panel_ver"
# module parameter that this repository's kernel package adds
# (kernel/panel-cwu50-panelver.py).
#
# Empty PANEL_DRIVER_VER = derive it from UCONSOLE_PANEL:
#   txw500242b0 (v3) -> 1 (new sequence)
#   txw500170b0 (v2) -> 0 (old sequence)
#   auto             -> leave the driver in charge (-1)
#
# No initramfs rebuild is needed: the panel driver only loads when vc4 binds,
# which happens after switch-root (8.4s vs 5.4s in the last diag.txt), so the
# real root's /etc/modprobe.d is in effect.
_PANEL_FORCE_VER="${PANEL_DRIVER_VER:-}"
if [ -z "${_PANEL_FORCE_VER}" ]; then
    case "${UCONSOLE_PANEL}" in
        txw500242b0) _PANEL_FORCE_VER=1 ;;
        txw500170b0) _PANEL_FORCE_VER=0 ;;
        *)           _PANEL_FORCE_VER="" ;;
    esac
fi

if [ -n "${_PANEL_FORCE_VER}" ]; then
    _PANEL_MODULE="${PANEL_DRIVER_MODULE:-panel-cwu50}"
    # kernel/PKGBUILD writes this marker only after it has verified that the
    # (xz compressed) module really has the parameter, so no need to
    # decompress anything here
    _PANEL_MARKER=$(compgen -G "${_MOUNT_POINT}/usr/lib/modules/*/uconsole-panelver" | head -n 1)

    # An unknown module option makes modprobe fail, which would leave the
    # device with no display at all - so only write the option when the
    # installed kernel really has the parameter.
    if [ -n "${_PANEL_MARKER}" ]; then
        printf "Forcing the panel init sequence: options %s panel_ver=%s\n" \
            "${_PANEL_MODULE}" "${_PANEL_FORCE_VER}"
        printf "# uConsole panel: %s\n# 1 = new init sequence (TXW500242B0-FPC-00), 0 = old (TXW500170B0-FPC-01)\noptions %s panel_ver=%s\n" \
            "${UCONSOLE_PANEL}" "${_PANEL_MODULE}" "${_PANEL_FORCE_VER}" \
            | install -Dm644 /dev/stdin "${_MOUNT_POINT}/etc/modprobe.d/uconsole-panel.conf"
    else
        printf "\n"
        printf "WARNING: the installed kernel has no uconsole-panelver marker, so it does\n"
        printf "         not understand the panel_ver option; not forcing the sequence.\n"
        printf "         The kernel package was built without kernel/panel-cwu50-panelver.py,\n"
        printf "         so a v3 panel will probably stay garbled.\n"
        printf "\n"
    fi
fi

# Optional extra overlay that re-adds the panel reset under its "modern" name.
#
# The clockworkpi-uconsole-cm3 overlay calls the panel reset "reset-gpio", and
# the cwu50 driver requests it as "reset" - gpiolib looks up "reset-gpios" and
# falls back to the legacy "reset-gpio", so the driver DOES get the GPIO with
# the shipped name. This overlay is therefore not needed, and it is off by
# default; it is kept as an escape hatch in case a kernel drops the fallback.
# It is compiled after the kernel package is installed so that /boot/overlays
# exists, and its config.txt line is only added when the dtbo really is there.
if [ "${PANEL_RESET_FIX:-0}" = "1" ] \
    && [ "${UCONSOLE_OVERLAY_KIND}" = "clockworkpi" ] \
    && [ "${UCONSOLE_PANEL}" = "txw500242b0" ]; then
    mkdir -p "${_MOUNT_POINT}/boot/overlays"
    if ! command -v dtc > /dev/null 2>&1; then
        printf "WARNING: dtc not found, skipping the panel reset fixup overlay\n"
    elif dtc -@ -q -I dts -O dtb \
            -o "${_MOUNT_POINT}/boot/overlays/uconsole-cm3-reset-fix.dtbo" \
            resources/uconsole-cm3-reset-fix-overlay.dts \
        && [ -s "${_MOUNT_POINT}/boot/overlays/uconsole-cm3-reset-fix.dtbo" ]; then
        printf "Installed the panel reset fixup overlay\n"
        printf "\n# re-add the panel reset line as reset-gpios (escape hatch)\ndtoverlay=uconsole-cm3-reset-fix\n" \
            >> "${_MOUNT_POINT}/boot/config.txt"
    else
        printf "WARNING: could not build the reset fixup overlay, continuing without it\n"
        rm -f "${_MOUNT_POINT}/boot/overlays/uconsole-cm3-reset-fix.dtbo"
    fi
fi

# write fstab
# remove swap related lines, then rename all loop devices to mmcblk device
genfstab -U "${_MOUNT_POINT}" \
    | sed -E '/./{H;$!d} ; x ; s:(\n)?#.*\n.*swap.*::g' \
    | sed -E "s:(/dev/sd[a-z])|(/dev/loop[0-9]+p):/dev/mmcblk0p:g" \
    > "${_MOUNT_POINT}/etc/fstab"

if [ -f "${_MOUNT_POINT}/swapfile" ]; then
    printf "# Swap\n/swapfile  none  swap  defaults  0 0\n" >> "${_MOUNT_POINT}/etc/fstab"
fi

###############################################################
# Build image - Step 3 - Bootloader config
###############################################################

# write u-boot or other bootloader config
# do this on the loop device so the image file is not truncated
# otherwise extra params for dd are required
if [ -f "${UBOOT_BINARY}" ]; then
    printf "Installing U-Boot\n"
    check_var_non_empty UBOOT_ARCH UBOOT_OFFSET BOOT_SCRIPT_TEMPLATE BOOT_ENV_TEMPLATE

    dd if="${UBOOT_BINARY}" of="${_LOOP_DEVICE}" bs=512 seek=${UBOOT_OFFSET}

    # write boot scripts
    # the boot.cmd only needs a compilation
    # the variables in bootEnv.txt need some substitutions
    cp "${BOOT_SCRIPT_TEMPLATE}" "${_MOUNT_POINT}/boot/boot.cmd"
    mkimage -C none -A "${UBOOT_ARCH}" -T script -d "${_MOUNT_POINT}/boot/boot.cmd" "${_MOUNT_POINT}/boot/boot.scr"
    # get UUID for substitution
    _MOUNT_POINT_UUID=$(findmnt -Ufnro UUID -M "${_MOUNT_POINT}")
    _sed_subst="
    s|^rootdev=.*|rootdev=UUID=${_MOUNT_POINT_UUID}|g
    "
    sed "${_sed_subst}" "${BOOT_ENV_TEMPLATE}" | install -Dm644 /dev/stdin "${_MOUNT_POINT}/boot/bootEnv.txt"
    # some fixup
        if ! grep "^rootdev" "${_MOUNT_POINT}/boot/bootEnv.txt" > /dev/null; then
        printf "rootdev=UUID=%s\n" ${_MOUNT_POINT_UUID} >> "${_MOUNT_POINT}/boot/bootEnv.txt"
    fi
fi

###############################################################
# Post actions
###############################################################

# create initial privileged user
# NOTE: _MOUNT_POINT must be absolute path
if [ -n "$NEW_PRIV_USER" ]; then
    printf "Adding new privileged user: %s\n" "$NEW_PRIV_USER"

    useradd --root "${_MOUNT_POINT}" -m "${NEW_PRIV_USER}"
    chroot "${_MOUNT_POINT}" sh -c "echo '$NEW_PRIV_USER:$NEW_PRIV_USER_PASS' | chpasswd"
    usermod --root "${_MOUNT_POINT}" -aG "wheel" "$NEW_PRIV_USER"
    for group in "${NEW_PRIV_USER_GROUPS[@]}"; do
        usermod --root "${_MOUNT_POINT}" -aG "$group" "$NEW_PRIV_USER"
    done
    # write sudoers config
    if [ ! -d "${_MOUNT_POINT}/etc/sudoers.d" ] ; then 
        mkdir -p -m750 "${_MOUNT_POINT}/etc/sudoers.d"
        chown root:root "${_MOUNT_POINT}/etc/sudoers.d"
    fi
    echo "%wheel ALL=(ALL:ALL) ALL" | install -o root -g root -Dm640 /dev/stdin "${_MOUNT_POINT}/etc/sudoers.d/allow-users-in-wheel"
fi

# boot time GPIO
# install a small systemd unit that runs
#     gpioset -c "${BOOT_GPIO_CHIP}" "${BOOT_GPIO_LINE}"="${BOOT_GPIO_VALUE}"
# once at boot and keeps the line driven. The unit runs as root, so the "sudo"
# from the manual command line is not needed inside it.
if [ "${ENABLE_BOOT_GPIO:-0}" = "1" ]; then
    check_var_non_empty BOOT_GPIO_CHIP BOOT_GPIO_LINE BOOT_GPIO_VALUE BOOT_GPIO_UNIT
    printf "Enabling boot GPIO: %s %s=%s\n" "${BOOT_GPIO_CHIP}" "${BOOT_GPIO_LINE}" "${BOOT_GPIO_VALUE}"

    sed -e "s|@GPIO_CHIP@|${BOOT_GPIO_CHIP}|g" \
        -e "s|@GPIO_LINE@|${BOOT_GPIO_LINE}|g" \
        -e "s|@GPIO_VALUE@|${BOOT_GPIO_VALUE}|g" \
        resources/uconsole-gpio-init.service.in \
        | install -Dm644 /dev/stdin "${_MOUNT_POINT}/etc/systemd/system/${BOOT_GPIO_UNIT}"

    chroot "${_MOUNT_POINT}" systemctl enable "${BOOT_GPIO_UNIT}"
fi

# keep journald logs on disk so they survive a power cycle: with a garbled panel
# the logs are the only way to see what the panel driver did
mkdir -p "${_MOUNT_POINT}/var/log/journal"

# write /boot/diag.txt on every boot (readable from a PC, no display needed)
if [ "${ENABLE_DIAG:-0}" = "1" ]; then
    printf "Enabling boot diagnostics: /boot/diag.txt\n"
    chroot "${_MOUNT_POINT}" systemctl enable uconsole-diag.service
fi

###############################################################
# cleanup 
###############################################################

# remove exit trap
trap - EXIT

# umount and unload
umount -R "${_MOUNT_POINT}"
losetup -d "${_LOOP_DEVICE}"

printf "Done! The OS image is %s\n" "$WORKING_DIR/$IMAGE_NAME"
printf "  privileged user : %s / %s\n" "${NEW_PRIV_USER}" "${NEW_PRIV_USER_PASS}"
printf "  kernel package  : %s\n" "${UCONSOLE_KERNEL_PKG}"
printf "  display panel   : %s (driver: %s, overlays: %s)\n" \
    "${UCONSOLE_PANEL}" "${UCONSOLE_PANEL_SUPPORT}" "${UCONSOLE_OVERLAY_KIND}"
if [ -n "${_PANEL_FORCE_VER}" ]; then
    printf "  panel sequence  : panel_ver=%s (%s)\n" \
        "${_PANEL_FORCE_VER}" "${UCONSOLE_PANEL}"
fi
if [ "${ENABLE_BOOT_GPIO:-0}" = "1" ]; then
    printf "  boot GPIO       : %s %s=%s (%s)\n" \
        "${BOOT_GPIO_CHIP}" "${BOOT_GPIO_LINE}" "${BOOT_GPIO_VALUE}" "${BOOT_GPIO_UNIT}"
fi

exit 0
