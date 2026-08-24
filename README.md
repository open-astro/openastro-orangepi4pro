# OpenAstro for the Orange Pi 4 Pro

<img src="https://www.openastro.net/wp-content/uploads/2026/04/OpenAstro_logo.png" alt="OpenAstro logo" width="420">

OpenAstro OS for the **Orange Pi 4 Pro** (Allwinner A733): an
[Armbian](https://www.armbian.com/)-based **Debian 13 (Trixie)** minimal CLI
image (no GUI) with a WiFi access point and everything ready for
[AlpacaBridge](https://github.com/open-astro/AlpacaBridge).

The OS **runs from the microSD card** - flash it, insert it, power on. There is
no internal-storage install step.

## Supported hardware

| Device | SoC | Kernel | Status |
|--------|-----|--------|--------|
| Orange Pi 4 Pro | Allwinner A733 (sun60iw2) | Armbian vendor 6.6 (custom, see below) | ✅ Validated |

> **ZWO EAF/EFW:** the release image ships a **custom vendor 6.6 kernel** with
> HIDRAW enabled and the upstream fix
> [`HID: usbhid: paper over wrong bNumDescriptors field`](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/commit/?id=f28beb69c51517aec7067dfb2074e7c751542384)
> backported (ZWO's HID accessories report a malformed descriptor that stock
> 6.6 rejects). A udev rule granting device access is baked in. **Validated on
> hardware:** a ZWO EAF connects out of the box and passes full ASCOM ConformU
> validation via AlpacaBridge.

## Install

### 1. Download + flash

Grab the latest `openastro-orangepi4pro.img.xz` from the
[Releases](../../releases) page and flash it to a microSD card (8 GB+) with
[Raspberry Pi Imager](https://www.raspberrypi.com/software/),
[balenaEtcher](https://etcher.balena.io/), or `dd`:

```bash
xzcat openastro-orangepi4pro.img.xz | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
```

### 2. Boot

Insert the microSD and power on. The board boots and runs entirely from the SD
card - leave it in.

## First boot defaults

| Setting | Value |
|---------|-------|
| Hostname | `openastro-xxxx` |
| Login | `astro` / `astro` - **change immediately:** `passwd` |
| WiFi AP | `OpenAstro-XXXX` (2.4 GHz, ch 6, dedicated `ap0` interface), password `12345678` |
| AP address | `172.24.1.1` (DHCP for clients) |
| Ethernet | DHCP |

`XXXX` is the last 4 hex digits of the board's WiFi MAC address (e.g.
`OpenAstro-915D`), applied automatically on first boot so multiple boards in
the same place each get a unique hotspot name. The hostname gets the same
suffix in lowercase (`openastro-915d`), so two boards on one home network never
fight over the same DHCP or mDNS name, and AlpacaBridge stamps the same 4
characters on its device names (`915D: ...` in NINA). One ID everywhere.

Reach it over ethernet (`ssh astro@openastro-xxxx.local` or `ssh astro@<ip>`)
or by joining the `OpenAstro-XXXX` WiFi. The access point starts automatically
at every boot, so even if the board can't be reached over your network you can
always join its hotspot and log in at `172.24.1.1`.

### Hotspot band: 2.4 GHz by default, 5 GHz after setting a country

The hotspot starts on the **2.4 GHz** band (channel 6) and stays there until
you set a **regulatory country**. 5 GHz channels are restricted by the
regulatory domain, and out of the box the board has none configured - so
switching the hotspot to 5 GHz before setting a country will make it
disappear for most devices. Set the country in the AlpacaBridge web portal's
**WiFi card** (Server tab), and the hotspot can then be moved to 5 GHz and
works normally.

This only applies to the board's own hotspot: connecting the board to your
home WiFi as a client works on **both 2.4 GHz and 5 GHz** regardless.

### Connect to your own network instead (optional)

All networking is managed by NetworkManager. The hotspot runs on a dedicated
virtual AP interface (`ap0`, 2.4 GHz), so **joining a WiFi network does not
drop the hotspot** - the AIC8800D80 runs AP + client concurrently (validated
on hardware: hotspot on 2.4 GHz ch6 while `wlan0` is joined to a 5 GHz
network). Put the board on your LAN with the ethernet port, with
`nmcli` (e.g. `sudo nmcli dev wifi connect <SSID> password <pass>`), or from
the AlpacaBridge web portal's **WiFi card** (Server tab), which handles
scanning, saved networks, hotspot settings, and the regulatory country.
Hotspot clients reach the internet through whatever uplink the board has
(ethernet or WiFi client).

## AlpacaBridge

[AlpacaBridge](https://github.com/open-astro/AlpacaBridge) (3.5.1+, with the
WiFi manager) is **preinstalled** from the OpenAstro apt repository, so the
board works at a dark site straight from the flash - no internet required.
When the board does have internet, it stays current with
`sudo apt update && sudo apt upgrade`.

The web portal listens on port **6800**: `http://openastro.local:6800` from
your LAN, or `http://172.24.1.1:6800` when joined to the hotspot.

## Build the image yourself

The release image is built from a stock Armbian *Orange Pi 4 Pro* image plus
the OpenAstro layer. On an **aarch64** host (an arm64 Debian/Armbian box, or
the board itself - it's a native chroot, no emulation):

```bash
# 1. grab the upstream Armbian "Orange Pi 4 Pro" (Trixie, vendor kernel) image
wget -O armbian.img.xz https://dl.armbian.com/orangepi4pro/Trixie_vendor_minimal

# 2. bake in the OpenAstro layer and repack
sudo apt install parted e2fsprogs
sudo build/build-openastro-image.sh armbian.img.xz images/openastro-orangepi4pro.img.xz
```

- [`build/build-openastro-image.sh`](build/build-openastro-image.sh) - customizes
  the Armbian image in a chroot and produces a compressed, flashable `.img.xz`.
- [`openastro/openastro-setup.sh`](openastro/openastro-setup.sh) - the OpenAstro
  layer (WiFi AP, baked-in credentials, ZWO udev rule). Idempotent; also
  runnable directly on a booted Armbian board.

### Custom kernel (ZWO support)

The release image replaces the stock kernel with one built via the
[Armbian build framework](https://github.com/armbian/build) with two config
changes (`CONFIG_HIDRAW=y`, `CONFIG_USB_HIDDEV=y`) and the backported
`bNumDescriptors` HID fix linked above as a userpatch. Build it with
`./compile.sh kernel BOARD=orangepi4pro BRANCH=vendor KERNEL_CONFIGURE=no KERNEL_BTF=no`,
then pass the resulting debs to the image build:

```bash
sudo KERNEL_DEBS=/path/to/armbian-build/output/debs \
    build/build-openastro-image.sh armbian.img.xz images/openastro-orangepi4pro.img.xz
```

## Hardware documentation

See [`hardware/orangepi4pro-a733/inventory.md`](hardware/orangepi4pro-a733/inventory.md).

## License

See [LICENSE.md](LICENSE.md).
