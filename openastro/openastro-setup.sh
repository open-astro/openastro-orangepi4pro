#!/bin/bash
# OpenAstro layer for the Orange Pi 4 Pro (Allwinner A733 / sun60iw2).
#
# This turns a stock Armbian "Orange Pi 4 Pro" image (Debian 13 Trixie minimal
# CLI, vendor 6.6 kernel) into the OpenAstro OS: a WiFi access point
# (OpenAstro / 12345678), baked-in credentials (astro/astro, no first-boot
# wizard), and the plumbing AlpacaBridge expects. The OS runs from the microSD
# card - there is no eMMC/SPI install step. On first boot the SSID gains a
# per-board suffix from the wlan0 MAC (e.g. OpenAstro-915D) so multiple
# boards don't collide.
#
# AlpacaBridge is preinstalled from the OpenAstro apt repository
# (apt.openastro.net) and stays current with apt upgrade.
#
# WiFi/BT is an AIC8800D80 combo chip (vendor driver in the Armbian image; BT
# is UART HCI). The AP is a NetworkManager keyfile connection (mode=ap,
# ipv4.method=shared) on a dedicated virtual AP interface (ap0): the driver
# advertises (and hardware-validated 2026-08-13 delivers) concurrent AP+STA -
# 1 managed + 1 AP, up to 3 channels - so the hotspot stays up on 2.4 GHz ch6
# while wlan0 is free to join the user's network on either band (the ASIAIR
# uap0 pattern). 2.4 GHz is the AP default for range and to keep the mixed-
# band concurrency case the tested one; AP_BAND=a AP_CHANNEL=36 for 5 GHz
# (also validated standalone 2026-08-09, see AlpacaBridge
# docs/opi4pro-image-notes.md). The AP autoconnects at boot so the board is
# always reachable via its own hotspot.
#
# Idempotent: safe to re-run. Runs as root, either in the image-build chroot
# (build/build-openastro-image.sh) or post-flash on a booted board.

set -euo pipefail

# --- Config (override via env) ---
AP_SSID="${AP_SSID:-OpenAstro}"
AP_PASSPHRASE="${AP_PASSPHRASE:-12345678}"
AP_IP="${AP_IP:-172.24.1.1}"                # pinned (not NM's 10.42.0.1 default) so docs can give a fixed bridge IP
AP_BAND="${AP_BAND:-bg}"                    # 2.4 GHz: range + validated concurrent with a 5 GHz client; "a"/36 = 5 GHz
AP_CHANNEL="${AP_CHANNEL:-6}"
AP_COUNTRY="${AP_COUNTRY:-US}"

log() { echo "[openastro] $*"; }
[ "$(id -u)" -eq 0 ] || { echo "Must run as root." >&2; exit 1; }

# ============================================================
# Packages
# ============================================================
log "Installing packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# dnsmasq-base and wpasupplicant must be explicit: NM's shared/AP mode needs
# both, but they are only Recommends of network-manager and Armbian minimal
# disables recommends. Without dnsmasq the AP flaps forever with "could not
# start dnsmasq"; without wpa_supplicant NM leaves every wifi device
# "unavailable" and the AP never activates at all (wpasupplicant currently
# rides in with the Armbian base image, but that is not a contract - the
# rk3568 image shipped broken wifi from exactly this assumption).
# nftables is equally load-bearing: NM's shared mode builds its NAT/masquerade
# with it (or iptables), and Armbian minimal ships NEITHER - without one of
# them hotspot clients get DHCP+DNS but silently no internet.
apt-get install -y -qq \
    network-manager wpasupplicant polkitd dnsmasq-base nftables iw wireless-regdb \
    ca-certificates curl gnupg \
    >/dev/null

# ============================================================
# Networking (NetworkManager manages everything - fleet standard)
# ============================================================
# NM owns all interfaces, matching the Raspberry Pi image: ethernet (end0)
# gets NM's default DHCP, wlan0 runs the AP. The AP is an NM keyfile
# connection with mode=ap and ipv4.method=shared - NM's internal dnsmasq
# serves DHCP/DNS and sets up NAT to whatever uplink exists, replacing the
# old hostapd + dnsmasq + iptables stack. AlpacaBridge's WiFi manager drives
# this same NM setup over D-Bus (polkitd authorizes it; the polkit rule
# ships in the AlpacaBridge .deb).
log "Configuring networking (NetworkManager)..."

# Retire the old NM/networkd split (earlier layers unmanaged end0).
rm -f /etc/NetworkManager/conf.d/10-openastro-unmanaged.conf
# Armbian drives ethernet through netplan's networkd renderer; hand the whole
# stack to NM instead and stop networkd so the two don't fight over end0.
if [ -d /etc/netplan ]; then
    rm -f /etc/netplan/*.yaml
    cat > /etc/netplan/10-openastro.yaml <<EOF
network:
  version: 2
  renderer: NetworkManager
EOF
    chmod 600 /etc/netplan/10-openastro.yaml
fi
systemctl disable systemd-networkd.service systemd-networkd.socket >/dev/null 2>&1 || true

# Dedicated AP interface: the hotspot lives on ap0 so wlan0 stays free for
# client mode - joining a network from the AlpacaBridge WiFi card no longer
# drops the hotspot. ap0 must exist before NM starts; a oneshot creates it
# from phy0 each boot (virtual interfaces don't persist). Its MAC is wlan0's
# with the locally-administered bit set, so the two interfaces never collide.
cat > /usr/local/sbin/openastro-ap-iface <<'EOF'
#!/bin/bash
set -euo pipefail
for _ in $(seq 1 60); do
    [ -d /sys/class/ieee80211/phy0 ] && break
    sleep 1
done
[ -d /sys/class/ieee80211/phy0 ] || exit 0
ip link show ap0 >/dev/null 2>&1 && exit 0
iw phy phy0 interface add ap0 type __ap
if [ -r /sys/class/net/wlan0/address ]; then
    mac=$(cat /sys/class/net/wlan0/address)
    first=$(( (0x${mac%%:*} | 0x02) & 0xfe ))
    ip link set ap0 address "$(printf '%02x' "$first")${mac#??}" || true
fi
EOF
chmod 755 /usr/local/sbin/openastro-ap-iface

cat > /etc/systemd/system/openastro-ap-iface.service <<'EOF'
[Unit]
Description=OpenAstro: create dedicated AP interface (ap0)
Before=NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/openastro-ap-iface

[Install]
WantedBy=multi-user.target
EOF
mkdir -p /etc/systemd/system/NetworkManager.service.d
cat > /etc/systemd/system/NetworkManager.service.d/openastro-ap-iface.conf <<'EOF'
[Unit]
After=openastro-ap-iface.service
Wants=openastro-ap-iface.service
EOF
systemctl enable openastro-ap-iface.service >/dev/null 2>&1

# autoconnect keeps the hotspot up from boot: the board is always reachable
# at ${AP_IP} via its own AP even when the user can't log in over their LAN.
AP_UUID=$(cat /proc/sys/kernel/random/uuid)
mkdir -p /etc/NetworkManager/system-connections
cat > /etc/NetworkManager/system-connections/OpenAstro-AP.nmconnection <<EOF
[connection]
id=OpenAstro-AP
uuid=${AP_UUID}
type=wifi
interface-name=ap0
autoconnect=true
# Below default (0): saved client networks are tried first; the hotspot is
# the fallback when none of them connects.
autoconnect-priority=-10
# Retry forever: with the default (4 attempts) a slow first boot - vendor WiFi
# firmware or dnsmasq not ready yet - permanently blocks the AP until reboot.
autoconnect-retries=0

[wifi]
mode=ap
ssid=${AP_SSID}
band=${AP_BAND}
channel=${AP_CHANNEL}

[wifi-security]
key-mgmt=wpa-psk
psk=${AP_PASSPHRASE}

[ipv4]
method=shared
addresses=${AP_IP}/24

[ipv6]
method=disabled
EOF
chmod 600 /etc/NetworkManager/system-connections/OpenAstro-AP.nmconnection

# Keyfile was just (re)written with the generic SSID - let the suffixer run
# again on next boot.
rm -f /var/lib/openastro/ssid-set

# Per-board SSID and hostname: suffix both with the last 4 hex digits of the
# wlan0 MAC (the A733 exposes no serial number - no device-tree serial-number,
# no cpuinfo Serial, no efuse nvmem - but the AIC8800 MAC is burned in and
# stable). Runs once on first boot, before NM, so multiple boards at a star
# party don't collide on the same SSID, and two boards on one home LAN don't
# fight over the same DHCP/mDNS name (openastro.local flipping between IPs).
# The same 4 hex are what AlpacaBridge stamps on DeviceName/UniqueID, so SSID
# OpenAstro-915D = host openastro-915d = "915D: ..." devices in NINA. The
# hostname is only suffixed when it is still the image default; a custom
# OPENASTRO_HOSTNAME is left alone.
cat > /usr/local/sbin/openastro-ssid <<'EOF'
#!/bin/bash
set -euo pipefail
for _ in $(seq 1 60); do
    [ -r /sys/class/net/wlan0/address ] && break
    sleep 1
done
mac=$(tr -d ':' < /sys/class/net/wlan0/address)
suffix=$(echo "${mac: -4}" | tr 'a-f' 'A-F')
[ ${#suffix} -eq 4 ] || exit 0   # no/odd MAC: keep the generic SSID/hostname
sed -i "s/^ssid=\(.*\)/ssid=\1-${suffix}/" \
    /etc/NetworkManager/system-connections/OpenAstro-AP.nmconnection
if [ "$(cat /etc/hostname)" = "openastro" ]; then
    host="openastro-$(echo "$suffix" | tr 'A-F' 'a-f')"
    echo "$host" > /etc/hostname
    sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t${host}/" /etc/hosts
    hostname "$host"
fi
EOF
chmod 755 /usr/local/sbin/openastro-ssid

cat > /etc/systemd/system/openastro-ssid.service <<'EOF'
[Unit]
Description=OpenAstro: per-board AP SSID and hostname from wlan0 MAC
Before=NetworkManager.service
ConditionPathExists=!/var/lib/openastro/ssid-set

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/openastro-ssid
ExecStartPost=/bin/mkdir -p /var/lib/openastro
ExecStartPost=/bin/touch /var/lib/openastro/ssid-set

[Install]
WantedBy=multi-user.target
EOF
mkdir -p /etc/systemd/system/NetworkManager.service.d
cat > /etc/systemd/system/NetworkManager.service.d/openastro-ssid.conf <<'EOF'
[Unit]
After=openastro-ssid.service
Wants=openastro-ssid.service
EOF
systemctl enable openastro-ssid.service >/dev/null 2>&1

# Pin the CPU governor to performance (AlpacaBridge issue #220): the default
# ondemand/interactive governor pays a ~100 ms clock-ramp on the first request
# burst, which showed up as single-member FAST timing blips in ConformU runs
# (even on I/O-free getters). Pinning performance produced 0 timing violations
# over five consecutive runs. An astro appliance is on mains power - latency
# beats the marginal idle savings.
cat > /usr/local/sbin/openastro-cpufreq <<'EOF'
#!/bin/sh
for g in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
    [ -w "$g" ] && echo performance > "$g" 2>/dev/null
done
exit 0
EOF
chmod 755 /usr/local/sbin/openastro-cpufreq

cat > /etc/systemd/system/openastro-cpufreq.service <<'EOF'
[Unit]
Description=OpenAstro: pin CPU governor to performance
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/openastro-cpufreq

[Install]
WantedBy=multi-user.target
EOF
systemctl enable openastro-cpufreq.service >/dev/null 2>&1


# Regdom for the 5 GHz AP (hostapd used to set this via country_code; the NM
# path needs it set globally).
iw reg set "${AP_COUNTRY}" 2>/dev/null || true
cat > /etc/modprobe.d/openastro-regdom.conf <<EOF
options cfg80211 ieee80211_regdom=${AP_COUNTRY}
EOF

# Retire the pre-NM hostapd/dnsmasq/iptables stack (no-ops on a fresh image;
# cleans up boards that ran the old layer).
systemctl disable --now hostapd dnsmasq openastro-ap-up.service >/dev/null 2>&1 || true
rm -f /etc/hostapd/hostapd.conf /etc/default/hostapd \
      /etc/dnsmasq.d/openastro-ap.conf /etc/openastro-nat.rules \
      /etc/sysctl.d/99-openastro-ap.conf \
      /etc/systemd/system/openastro-ap-up.service \
      /etc/NetworkManager/conf.d/10-openastro-wlan0-unmanaged.conf
systemctl daemon-reload >/dev/null 2>&1 || true

# WiFi behavior for an always-on hotspot: no powersave (an AP that naps
# drops clients serving a mount all night) and no scan MAC randomization
# (keeps the radio identity stable/predictable).
cat > /etc/NetworkManager/conf.d/20-openastro-wifi.conf <<'EOF'
[connection]
wifi.powersave=2

[device]
wifi.scan-rand-mac-address=no
EOF

systemctl enable NetworkManager >/dev/null 2>&1

log "WiFi AP configured (SSID: ${AP_SSID}, band ${AP_BAND} ch${AP_CHANNEL}, ${AP_IP})."

# ============================================================
# First-boot reliability
# ============================================================
# The image build strips SSH host keys (unique per device). Regenerate them
# deterministically before sshd starts - otherwise ssh.service fails on first
# boot ("Connection refused" until a reboot), racing Armbian's first-run.
cat > /etc/systemd/system/openastro-sshkeys.service <<'EOF'
[Unit]
Description=OpenAstro: generate SSH host keys on first boot
Before=ssh.service
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
EOF
mkdir -p /etc/systemd/system/ssh.service.d
cat > /etc/systemd/system/ssh.service.d/openastro-after-keys.conf <<'EOF'
[Unit]
After=openastro-sshkeys.service
Wants=openastro-sshkeys.service
EOF
systemctl enable openastro-sshkeys.service >/dev/null 2>&1

# Persistent journal, so first-boot failures survive a power cycle and can
# actually be debugged (volatile journal cost us the evidence once).
install -d -m 2755 -g systemd-journal /var/log/journal

# ============================================================
# Astro-device permissions (present from first boot, so device
# access never depends on install order of AlpacaBridge)
# ============================================================
# ZWO EAF/EFW/CAA are USB HID devices; without this, /dev/hidraw* is
# root-only until AlpacaBridge's own udev rules land AND the device is
# replugged. Shipping the rule in the image removes that ordering trap.
cat > /etc/udev/rules.d/70-openastro-zwo-hid.rules <<'EOF'
# ZWO HID accessories (EAF focuser, EFW/EFWmini filter wheels, CAA rotator)
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="03c3", GROUP="users", MODE="0666"
KERNEL=="hiddev*", ATTRS{idVendor}=="03c3", GROUP="users", MODE="0666"
EOF

# ============================================================
# System identity (turnkey - no Armbian first-boot wizard)
# ============================================================
log "Setting system identity..."
OA_HOSTNAME="${OPENASTRO_HOSTNAME:-openastro}"
OA_USER="${OPENASTRO_USER:-astro}"
OA_PASS="${OPENASTRO_PASS:-astro}"
echo "$OA_HOSTNAME" > /etc/hostname
if grep -q '^127.0.1.1' /etc/hosts; then sed -i "s/^127.0.1.1.*/127.0.1.1\t$OA_HOSTNAME/" /etc/hosts
else echo -e "127.0.1.1\t$OA_HOSTNAME" >> /etc/hosts; fi
id "$OA_USER" >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo,dialout,plugdev,audio,video "$OA_USER"
echo "${OA_USER}:${OA_PASS}" | chpasswd
# Disable Armbian's interactive first-login wizard (credentials are baked in).
systemctl disable armbian-firstlogin.service 2>/dev/null || true
rm -f /root/.not_logged_in_yet 2>/dev/null || true

# ============================================================
# AlpacaBridge (preinstalled - the whole point of the appliance;
# a dark site has no internet to apt install from)
# ============================================================
# On by default since AlpacaBridge 3.4.0 shipped the WiFi manager (3.5.0
# is current on apt.openastro.net; the latest version is always installed)
# (hardware-validated on this board). Set INSTALL_ALPACABRIDGE=no to skip.
INSTALL_ALPACABRIDGE="${INSTALL_ALPACABRIDGE:-yes}"
if [ "$INSTALL_ALPACABRIDGE" = yes ]; then
log "Installing AlpacaBridge from apt.openastro.net..."
curl -fsSL https://apt.openastro.net/repo/openastro-archive-keyring.gpg \
    | gpg --dearmor --yes -o /usr/share/keyrings/openastro-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/openastro-archive-keyring.gpg] https://apt.openastro.net trixie main" \
    > /etc/apt/sources.list.d/openastro.list
apt-get update -qq
apt-get install -y -qq alpacabridge >/dev/null
fi

log "OpenAstro OS layer complete (WiFi AP + identity + AlpacaBridge)."
