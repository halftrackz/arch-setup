# Arch Linux Post-Install Setup Script

A root-level bash script that automates common post-installation tasks on a fresh Arch Linux system.

## What it does

- **Enables multilib** — Safely adds or uncomments the multilib repository in `pacman.conf` for 32-bit package support
- **Creates a user** — Sets up a new user with wheel group membership and passwordless sudo
- **Installs KDE Plasma** — Full Plasma desktop with a curated set of apps including Steam, Discord, and KDE Connect
- **Installs Flatpak** — Adds Flatpak with the Flathub repository pre-configured and ready to use after reboot
- **Configures PipeWire** — Installs and enables PipeWire, PulseAudio compatibility, JACK, and WirePlumber via linger
- **GPU drivers** — Prompts for NVIDIA or AMD, with hybrid laptop detection for NVIDIA (installs `nvidia-prime`), Nouveau blacklisting, and Wayland DRM modeset configuration
- **Installs yay** — Builds the AUR helper from source correctly as a non-root user
- **Installs browsers** — Chromium via pacman, Brave via AUR
- **Bluetooth** — Installs and enables bluez
- **Reboot prompt** — Asks before rebooting rather than forcing it
## Usage
for password less sudo:
```bash
chmod +x arch-setup.sh
```
then
```bash
sudo ./arch-setup.sh
```
OR for password sudo
```bash
sudo chmod +x arch-setup-pswd.sh
```
then
```bash
sudo ./arch-setup-pswd.sh
```
## Firewall

An independent script (`setup_firewall.sh`) configures and installs `firewalld` for the `home` zone with the following:

- **Services:** `dhcpv6-client`, `ipp`, `mdns`, `samba-client`, `ssh`
- **Optional — ALVR:** 9942, 9944, 9945 (TCP & UDP)
- **Optional — Steam dedicated servers:** TCP 27014–27050, UDP 27000–27100


```bash
sudo bash setup_firewall.sh
```

> Does not require firewalld to be installed manually, but does require you to be on your home network for proper configuration.

## Nightly Updater

This script schedules a nightly update on arch based distros at 4:30 AM local time, via system MD. You can change it by modifying the script your self, or just using AI if you are not comfortable with it. I will add actual instructions later.

## Secure Boot & Setup EAC

Configures Secure Boot with custom `sbctl` keys + Unified Kernel Images (UKIs) for your stock Arch `linux` kernel alongside a verified **CachyOS EAC Linux v2** (`linux-cachyos-eac`) boot setup—without letting the `[cachyos]` repository replace your regular Arch packages.

### What it does
- **Enrolls custom Secure Boot keys** — Creates and enrolls your own keys via `sbctl` (with Microsoft keys included) and appends the **CachyOS EAC CA** certificate to UEFI `db`
- **Signs stock Arch UKIs & GRUB** — Builds `/boot/EFI/Linux/arch-linux.efi` and `arch-linux-fallback.efi` and signs them plus GRUB EFI binaries with your `sbctl` key while leaving CachyOS-signed EAC files untouched
- **Installs CachyOS EAC components** — Installs `linux-cachyos-eac`, `cachyos-eac-signing-key`, `systemd-boot-cachyos-signed`, `cachyos-eac-grub-hook`, `cachyos-settings`, and `linux-cachyos-eac-nvidia-open` (if NVIDIA is selected)
- **Keeps `[cachyos]` isolated** — Leaves `#[cachyos]` commented out in `/etc/pacman.conf` so normal `sudo pacman -Syu` runs only pull from Arch's `core`, `extra`, and `multilib` repos
- **Installs `update-cachyos` helper** — Installs `/usr/local/bin/update-cachyos` so you can update only EAC-related packages anytime with `sudo update-cachyos`
- **Configures GRUB menu (`/etc/grub.d/05_custom`)** — Sets up clean top-level entries for **Arch Linux** and **Arch Linux (CachyOS EAC)**, plus standard and recovery entries for both kernels under **Advanced options for Arch Linux**

### Usage
1. Put your motherboard UEFI into **Secure Boot Setup Mode** (clear/reset Secure Boot keys in BIOS), boot into Arch, and run:
```bash
chmod +x setup-eac-linux.sh
sudo ./setup-eac-linux.sh
```
2. On subsequent runs (detected via `/etc/hasrunbefore/true.txt`), the script offers a quick-update mode to rebuild UKIs, GRUB, and EAC configs without re-enrolling keys.
3. To update only the CachyOS EAC kernel and EAC tools later (without touching stock Arch packages):
```bash
sudo update-cachyos
```

### Booting into CachyOS EAC (Avoiding the PCR7 Database Key Warning)
If you chainload CachyOS EAC through GRUB, UEFI measures GRUB's `sbctl` key into TPM PCR7 alongside the CachyOS EAC CA (`[WARN] Boot was also verified by Database Key` in `sudo eac-status`). To boot straight into CachyOS EAC's signed `systemd-boot` without GRUB in the measurement chain:
- **From cold boot / turning on your PC:** Hit `Delete` (or your motherboard's boot menu key, e.g., `F8` on ASUS) during POST and select the CachyOS `systemd-boot` entry directly from UEFI.
- **From inside your running Linux distro:** In your desktop environment (for example, opening the KDE search menu and searching for **Reboot into Easy AntiCheat**), trigger the EAC reboot entry—or set UEFI `BootNext` to the CachyOS EAC entry ID from `efibootmgr -v` and reboot:
```bash
sudo efibootmgr --bootnext <ID> && sudo reboot
```
- Once booted, verify all checks pass with:
```bash
sudo eac-status
```

> **Note:** Booting `Arch Linux, with Linux linux-cachyos-eac (recovery mode)` from GRUB uses the fallback initramfs for troubleshooting only and will not pass EAC Linux v2 boot verification.

## Grub Script

Another place holder, but short explanation of what the script does, if you are on systemmd, it switches you to grub, if you are on grub it asks if you want OS-Prober and EFIBOOTNEXT entries

## Notes
- Must be run as root on a fresh Arch install with GRUB as the bootloader — `arch-setup.sh` only
- `setup_firewall.sh` can be run independently on any existing Arch install
- NVIDIA support targets the stock `linux` kernel via `nvidia-open`
- If you use `linux-lts` or `linux-zen`, swap `nvidia-open` for `nvidia-open-dkms`
