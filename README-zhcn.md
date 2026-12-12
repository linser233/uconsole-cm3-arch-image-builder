# 镜像脚本

这里是一组脚本，用于为 uConsole（CM3/CM4/CM4S）或任何类似设备创建 Arch Linux 镜像。

## 如何使用这些脚本

- 安装依赖。
    - 对于 Arch Linux：`pacman -Sy --needed qemu-user-static qemu-user-static-binfmt arch-install-scripts parted dosfstools e2fsprogs`
- 检查 `settings.env` 中的设置。如需修改可自行更改。
- 以 root 权限运行 `build-image.sh` 构建 OS 镜像。

## 关于默认配置

- 特权用户：`koha`，密码 `passwd`。*你会改掉它的，对吧？*
  （在 `settings.env` 中修改 `NEW_PRIV_USER` / `NEW_PRIV_USER_PASS`）
- 阅读 `settings.env` 中的 `PACSTRAP_PACKAGES`，了解包含的软件包。
- 阅读 `settings.env` 中的 `INSTALL_STATIC_FILES`，了解预加载的配置文件。

## 显示面板

uConsole 出厂时配备过两种不同的 5 英寸面板，它们在软件层面**不能**互换：

| 面板 | 说明 |
| --- | --- |
| `TXW500170B0-FPC-01` (v2) | 原始面板 |
| `TXW500242B0-FPC-00` (v3) | 较新的面板，需要不同的初始化序列 |

初始化序列位于内核模块 `panel-clockwork-cwu50` 中，该模块是 `linux-uconsole-rpi64` 软件包的一部分。使用旧驱动的内核只能驱动 v2 面板，在 v3 面板上会显示乱码——任何 `config.txt` 或 overlay 选项都无法改变这一点，因为整个序列都已编译进去。

较新的内核（例如 `ak-rex/rpi-linux` `rpi-7.1.y` 及之后版本中的统一 `cwu50` 驱动，或包含该驱动的 6.12.y 构建）可处理两种面板：它们从 DSI 读取面板 ID，并运行匹配的序列。

因此，请告诉构建脚本你使用的是哪种面板：

```sh
# settings.env
UCONSOLE_PANEL="txw500242b0"   # 或 "txw500170b0"，或 "auto" 跳过检查
UCONSOLE_KERNEL_PKG=""         # 空 = 自动选择 pkgs/ 中最新的内核
UCONSOLE_PANEL_CHECK=1         # 1 = 面板/内核不匹配时中止
```

构建脚本会据此执行以下操作：

- 它从 `pkgs/` 中选择一个内核软件包（从最新开始，优先选择能驱动 `UCONSOLE_PANEL` 的包），除非显式设置了 `UCONSOLE_KERNEL_PKG`。
- 它会检查所选软件包内的 `uconsole.dtbo`，并识别旧驱动（`clockwork,cwu50`）与统一驱动（`clockwork,cwu50-cm3`）。
- 当 v3 面板与旧驱动组合时，它会在接触磁盘之前中止，并打印该怎么做。设置 `UCONSOLE_PANEL_CHECK=0` 可仍然构建。
- 对于 v3 面板，它会将 `PANEL_EXTRA_CONFIG` 追加到 `/boot/config.txt`。v3 面板使用 GPIO 8（SPI0 CE0）作为复位/ID strap，因此需要 `dtparam=spi=off`——SPI0 不得占用该引脚。

## 构建内核（v3 面板需要）

内核软件包包含面板驱动和设备树 overlay，而统一驱动只存在于较新的内核树中。`kernel/PKGBUILD` 会从 [`ak-rex/rpi-linux`](https://github.com/ak-rex/rpi-linux)（已合入 uConsole 相关内容的 RPi 下游树）构建它。

- `rpi-7.1.y` —— 推荐：已合并 cwu50 驱动（通过 DSI 读取面板 ID，支持两种面板、CM3/CM4S/CM4/CM5），以及按模块划分的 overlay `clockworkpi-uconsole-cm3/cm4/cm4s`。
- `rpi-6.12.y` —— 也有第二套初始化序列，但没有 CM3 专用路径。

CI 在原生 ARM runner 上构建它（Docker 容器中的 Arch Linux ARM rootfs，不使用交叉工具链，也不使用 qemu）：

> Actions -> **build-kernel** -> Run workflow

输入：`branch`（默认 `rpi-7.1.y`）和 `ref`（可选，commit/tag）。生成的 `linux-uconsole-rpi64-*.pkg.tar.zst` 是工作流产物；在 tag 上它还会附加到 release 中。

SD 卡镜像由**单独的** workflow 构建，因此重做镜像不会重新编译内核：

> Actions -> **build-image** -> Run workflow

它会从最近一次成功的 `build-kernel` 运行中获取内核软件包（可用 `kernel_run_id` 覆盖），在特权 `archlinux` 容器中运行 `build-image.sh`（loop 设备和 aarch64 binfmt 会在其中设置好），并上传 `*.img.zst`。每次 `build-kernel` 成功后，它也会自动运行。

本地构建（在 aarch64 Arch 机器上）：

```sh
cd kernel
UCONSOLE_KERNEL_BRANCH=rpi-7.1.y makepkg -s      # 或 UCONSOLE_KERNEL_REF=<sha>
```

然后只需将软件包放入 `pkgs/` 并构建镜像——构建脚本会挑选能驱动 `UCONSOLE_PANEL` 的最新软件包，并在内核自带这些 overlay 时自动将 `/boot/config.txt` 切换到 `clockworkpi-uconsole-*` overlay 名称。

## 启动时 GPIO
`settings.env` 还会安装一个小的 systemd unit（`resources/uconsole-gpio-init.service.in`），它在启动时以 root 身份运行

```sh
gpioset -c gpiochip0 11=1
```

一次，并保持该线路被驱动——与手动运行 `sudo gpioset -c gpiochip0 11=1` 相同，但会持久保持：

- `ENABLE_BOOT_GPIO=1` 会安装并启用 `uconsole-gpio-init.service`（`ENABLE_BOOT_GPIO=0` 则跳过）。
- `BOOT_GPIO_CHIP` / `BOOT_GPIO_LINE` / `BOOT_GPIO_VALUE` 选择线路。
- 该 unit 需要 `libgpiod`，它已包含在 `PACSTRAP_PACKAGES` 中。
- libgpiod v2 的 `gpioset` 会在运行期间保持线路，因此该 unit 会作为后台服务保持 active，而不是 one-shot；one-shot 会在退出时释放线路。

在设备上用 `systemctl status uconsole-gpio-init` 和 `gpioinfo -c gpiochip0` 检查。

## 首次启动后要做的事情

- 初始化 pacman 密钥数据库
    - `sudo pacman-key --init && sudo pacman-key --populate archlinux archlinuxarm`
- 禁用 pacman sandbox
    1. 备份原始配置 `sudo cp /etc/pacman.conf /etc/pacman.conf.bak`
    1. 禁用它 `sudo sed -i '/^\[options\]/a DisableSandbox' /etc/pacman.conf`
- 设置互联网连接
    1. 启用 NetworkManager `sudo systemctl enable --now NetworkManager`
    1. 连接 WiFi `nmcli device wifi connect [SSID] password [password]` 或使用终端 UI 配置工具 `nmtui`
- 调整 rootfs 分区大小
    - 检查当前分区布局：`lsblk`
    - 安装parted：`sudo pacman -Sy parted`
    - 扩展分区 2 以填满剩余磁盘空间：`sudo parted /dev/mmcblk0 resizepart 2 100%`
    - 重新读取分区表：`sudo partprobe /dev/mmcblk0`
    - 在线扩展 ext4 文件系统：`sudo resize2fs /dev/mmcblk0p2`
    - 验证结果：`lsblk` 和 `df -h`

## 调整控制台字体大小

- 安装 Terminus 字体包
    - `sudo pacman -S terminus-font`
- 在 TTY 中测试不同字体大小
    - `setfont ter-122b`
    - `setfont ter-124b`
    - `setfont ter-128b`
    - `setfont ter-132b`
- 理解字体命名约定
    - 后缀 `b` 表示**粗体**；使用 `n` 表示常规字重（例如 `ter-128n`、`ter-124n`）
- 持久化所选字体
    1. 打开控制台配置文件：`sudo nano /etc/vconsole.conf`
    2. 在文件末尾的 `FONT` 变量中添加所选字体，例如：
        ```conf
        FONT=ter-128b
        ```
