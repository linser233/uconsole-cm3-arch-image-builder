> Chinese README 中文: [README-zhcn.md](./README-zhcn.md)
# Image scripts

Here is a set of scripts to create a archlinux image for uConsole(CM3/CM4/CM4S) or whatever.

## How to use the scripts

- Install requirements.
    - For ArchLinux: `pacman -Sy --needed qemu-user-static qemu-user-static-binfmt arch-install-scripts parted dosfstools e2fsprogs`
- Review the settings in `settings.env`. Make changes if you want.
- Build the OS image by running `build-image.sh` with root privilege.

## About the default configuration

- Privileged user: `koha`, password `passwd`. *You'll change it right?*
  (change `NEW_PRIV_USER` / `NEW_PRIV_USER_PASS` in `settings.env`)
- Read `PACSTRAP_PACKAGES` in `settings.env` to learn included packages.
- Read `INSTALL_STATIC_FILES` in `settings.env` to learn preloaded config files.

## Display panel

The uConsole was shipped with two different 5" panels and they are **not**
interchangeable from the software side:

| panel                     | notes                                     |
| ------------------------- | ----------------------------------------- |
| `TXW500170B0-FPC-01` (v2) | the original panel                        |
| `TXW500242B0-FPC-00` (v3) | newer panel, needs a different init sequence |

The init sequence lives in the kernel module `panel-clockwork-cwu50`, which is
part of the `linux-uconsole-rpi64` package. A kernel with the old driver can
only drive the v2 panel and shows garbled output on a v3 panel - no
`config.txt` or overlay option can change that, because the whole sequence is
compiled in.

Newer kernels (for example the unified `cwu50` driver in
`ak-rex/rpi-linux` `rpi-7.1.y` and later, or a 6.12.y build that includes it)
handle both panels: they read the panel ID from the DSI and run the matching
sequence.

So tell the builder which panel you have:

```sh
# settings.env
UCONSOLE_PANEL="txw500242b0"   # or "txw500170b0", or "auto" to skip the check
UCONSOLE_KERNEL_PKG=""         # empty = auto pick the newest kernel in pkgs/
UCONSOLE_PANEL_CHECK=1         # 1 = abort on a panel/kernel mismatch
```

What the builder does with that:

- It picks a kernel package from `pkgs/` (newest first, preferring one that can
  drive `UCONSOLE_PANEL`) unless `UCONSOLE_KERNEL_PKG` is set explicitly.
- It inspects the `uconsole.dtbo` inside the chosen package and recognises a
  legacy driver (`clockwork,cwu50`) versus the unified one
  (`clockwork,cwu50-cm3`).
- It aborts before touching the disk when a v3 panel is combined with a legacy
  driver, and prints what to do. Set `UCONSOLE_PANEL_CHECK=0` to build anyway.
- It appends `PANEL_EXTRA_CONFIG` to `/boot/config.txt` for the v3 panel. The
  v3 panel uses GPIO 8 (SPI0 CE0) as reset/ID strap, hence
  `dtparam=spi=off` - SPI0 must not claim that pin.

## Building the kernel (needed for the v3 panel)

The kernel package carries the panel driver and the device tree overlays, and
the unified driver only exists in newer trees. `kernel/PKGBUILD` builds it from
[`ak-rex/rpi-linux`](https://github.com/ak-rex/rpi-linux) (the RPi downstream
tree with the uConsole bits merged in).

- `rpi-7.1.y` - recommended: merged cwu50 driver (panel ID read over DSI, both
  panels, CM3/CM4S/CM4/CM5) plus the per module overlays
  `clockworkpi-uconsole-cm3/cm4/cm4s`.
- `rpi-6.12.y` - has the second init sequence too, but no CM3 specific path.

CI builds it on a native ARM runner (Arch Linux ARM rootfs in a docker
container, no cross toolchain, no qemu):

> Actions -> **build-kernel** -> Run workflow

Inputs: `branch` (default `rpi-7.1.y`) and `ref` (optional commit/tag). The
resulting `linux-uconsole-rpi64-*.pkg.tar.zst` is a workflow artifact; on a tag
it is also attached to the release.

The SD card image is built by a **separate** workflow, so redoing an image does
not recompile the kernel:

> Actions -> **build-image** -> Run workflow

It picks up the kernel package from the latest successful `build-kernel` run
(override with `kernel_run_id`), runs `build-image.sh` in a privileged
`archlinux` container (loop devices + aarch64 binfmt are set up there) and
uploads `*.img.zst`. It also runs automatically after every successful
`build-kernel`.

Local build (on an aarch64 Arch machine):

```sh
cd kernel
UCONSOLE_KERNEL_BRANCH=rpi-7.1.y makepkg -s      # or UCONSOLE_KERNEL_REF=<sha>
```

Then just drop the package into `pkgs/` and build the image - the builder picks
the newest package that can drive `UCONSOLE_PANEL` and switches `/boot/config.txt`
to the `clockworkpi-uconsole-*` overlay names automatically when the kernel
ships them.

## Boot time GPIO
`settings.env` also installs a small systemd unit
(`resources/uconsole-gpio-init.service.in`) that runs

```sh
gpioset -c gpiochip0 11=1
```

once at boot, as root, and keeps the line driven - the same as running
`sudo gpioset -c gpiochip0 11=1` by hand, but persistent:

- `ENABLE_BOOT_GPIO=1` installs and enables `uconsole-gpio-init.service`
  (`ENABLE_BOOT_GPIO=0` skips it).
- `BOOT_GPIO_CHIP` / `BOOT_GPIO_LINE` / `BOOT_GPIO_VALUE` select the line.
- The unit needs `libgpiod`, which is already in `PACSTRAP_PACKAGES`.
- `gpioset` from libgpiod v2 holds the line while it runs, so the unit stays
  active in the background instead of being a one-shot; a one-shot would
  release the line on exit.

Check it on the device with `systemctl status uconsole-gpio-init` and
`gpioinfo -c gpiochip0`.

## Things to do after first boot

- Initialize pacman key database
    - `sudo pacman-key --init && sudo pacman-key --populate archlinux archlinuxarm`
- Disable pacman sandbox
    1. Backup Original config `sudo cp /etc/pacman.conf /etc/pacman.conf.bak`
    1. Disable it `sudo sed -i '/^\[options\]/a DisableSandbox' /etc/pacman.conf`
- Setup the internet connection
    1. Enable NetworkManager `sudo systemd enable --now NetworkManager`
    1. Connect to WiFi `nmcli device wifi connect [SSID] password [password]` or use the terminal ui config tool `nmtui`
- Resize the rootfs partition
    - Check current partition layout: `lsblk`
    - Install parted: `sudo pacman -Sy parted`
    - Expand partition 2 to fill remaining disk space: `sudo parted /dev/mmcblk0 resizepart 2 100%`
    - Re-read partition table: `sudo partprobe /dev/mmcblk0`
    - Grow the ext4 filesystem online: `sudo resize2fs /dev/mmcblk0p2`
    - Verify the result: `lsblk` and `df -h`


## Adjust the console font size

- Install the Terminus font package
    - `sudo pacman -S terminus-font`
- Test different font sizes in a TTY
    - `setfont ter-122b`
    - `setfont ter-124b`
    - `setfont ter-128b`
    - `setfont ter-132b`
- Understand the font naming convention
    - The suffix `b` means **Bold**; use `n` for regular weight (e.g. `ter-128n`, `ter-124n`)
- Persist the chosen font
    1. Open the console configuration file: `sudo nano /etc/vconsole.conf`
    2. Add the selected font to the `FONT` variable at the end of the file, for example:
        ```conf
        FONT=ter-128b
        ```
