#!/bin/bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "[-] Please run this command with sudo or as root."
  exit 1
fi

FORCE_REINSTALL=false
SYNC_SYSTEMD=false
for arg in "$@"; do
  case "$arg" in
    --force|-f)
      FORCE_REINSTALL=true
      ;;
    -systemd|--systemd)
      SYNC_SYSTEMD=true
      ;;
    *)
      echo "[-] Unknown option: $arg"
      echo "Usage: sudo update-cachyos [--force|-f] [-systemd|--systemd]"
      exit 1
      ;;
  esac
done

SCRIPT_VERSION="1.3.4"
PACMAN_CONF="/etc/pacman.conf"
CACHYOS_KEY="F3B607488DB35A47"
STATE_DIR="/etc/hasranbefore"
FIRST_RUN_FLAG="$STATE_DIR/update-cachyOS.txt"
VERSION_CONF="$STATE_DIR/version.conf"
INSTALL_PATH="/usr/local/bin/update-cachyos"
BOOT_WARN_KB=25600

MACHINE_ID=""
if [ -r /etc/machine-id ]; then
  MACHINE_ID=$(tr -d '[:space:]' < /etc/machine-id)
fi
if [ -z "$MACHINE_ID" ] && command -v systemd-id128 &>/dev/null; then
  MACHINE_ID=$(systemd-id128 machine-id 2>/dev/null | tr -d '[:space:]' || true)
fi

EAC_PKGS=(
  linux-cachyos-eac
  cachyos-eac-signing-key
  systemd-boot-cachyos-signed
  cachyos-eac-grub-hook
  cachyos-settings
)

for mod_pkg in linux-cachyos-eac-nvidia-open linux-cachyos-eac-nvidia-580xx linux-cachyos-eac-r8125; do
  if pacman -Qi "$mod_pkg" &>/dev/null; then
    EAC_PKGS+=("$mod_pkg")
  fi
done

free_up_boot_space() {
  local avail_kb
  avail_kb=$(df --output=avail /boot 2>/dev/null | tail -n1 | tr -d '[:space:]' || echo "0")

  if [ "${avail_kb:-0}" -lt "$BOOT_WARN_KB" ]; then
    echo "[!] Low /boot space (${avail_kb} KB free). Removing fallback/duplicate boot artifacts..."
    rm -f \
      /boot/initramfs-linux-fallback.img \
      /boot/initramfs-linux-cachyos-eac-fallback.img \
      /boot/EFI/Linux/arch-linux-fallback.efi \
      /boot/EFI/Linux/cachyos-eac-fallback.efi \
      /boot/EFI/cachyos-eac/systemd-bootx64.efi.new \
      /boot/*.tmp /boot/EFI/Linux/*.tmp \
      2>/dev/null || true

    if [ -n "$MACHINE_ID" ] && [ -d "/boot/${MACHINE_ID}/linux-cachyos-eac" ]; then
      rm -f "/boot/${MACHINE_ID}/linux-cachyos-eac/initramfs-linux-cachyos-eac.img" 2>/dev/null || true
    fi
  fi
}

ensure_ignore_pkg() {
  local ignore_list=("${EAC_PKGS[@]}" cachyos-keyring cachyos-mirrorlist)
  local current_ignore
  current_ignore=$(grep -E '^IgnorePkg\s*=' "$PACMAN_CONF" | head -n1 || true)

  if [ -z "$current_ignore" ]; then
    sed -i "/^\[options\]/a IgnorePkg = ${ignore_list[*]}" "$PACMAN_CONF"
    echo "[+] Added IgnorePkg rule for CachyOS EAC packages in $PACMAN_CONF."
    return
  fi

  local updated_line="$current_ignore"
  for pkg in "${ignore_list[@]}"; do
    if ! grep -qw "$pkg" <<< "$updated_line"; then
      updated_line="${updated_line} ${pkg}"
    fi
  done

  if [ "$updated_line" != "$current_ignore" ]; then
    sed -i "s|^${current_ignore}|${updated_line}|" "$PACMAN_CONF"
    echo "[+] Updated IgnorePkg rule with missing CachyOS EAC packages in $PACMAN_CONF."
  fi
}

write_version_conf() {
  mkdir -p "$STATE_DIR"
  cat << VEOF > "$VERSION_CONF"
UPDATE_CACHYOS_VERSION="$SCRIPT_VERSION"
VEOF
}

check_self_update() {
  mkdir -p "$STATE_DIR"
  local recorded_version=""
  if [ -f "$VERSION_CONF" ]; then
    recorded_version=$(grep -E '^UPDATE_CACHYOS_VERSION=' "$VERSION_CONF" | cut -d'=' -f2- | tr -d '"' || true)
  fi

  if [ "$recorded_version" = "$SCRIPT_VERSION" ]; then
    return 0
  fi

  local src_script
  src_script="$(readlink -f "${BASH_SOURCE[0]}")"
  if [ "$src_script" != "$INSTALL_PATH" ]; then
    read -p "[?] Script version is ${SCRIPT_VERSION} (installed: ${recorded_version:-none}). Update ${INSTALL_PATH} for 'sudo update-cachyos'? [y/N]: " reinstall_choice
    case "$reinstall_choice" in
      y|Y )
        install -o root -g root -m 0755 "$src_script" "$INSTALL_PATH"
        write_version_conf
        echo "[+] Updated $INSTALL_PATH to v${SCRIPT_VERSION}."
        ;;
      * )
        echo "[+] Skipping update to $INSTALL_PATH (version.conf left at ${recorded_version:-none})."
        ;;
    esac
  else
    write_version_conf
  fi
}

if [ ! -f "$FIRST_RUN_FLAG" ]; then
  mkdir -p "$STATE_DIR"
  echo "true" > "$FIRST_RUN_FLAG"
  SCRIPT_SOURCE="$(readlink -f "${BASH_SOURCE[0]}")"
  if [ "$SCRIPT_SOURCE" != "$INSTALL_PATH" ]; then
    read -p "[?] First run detected. Install this script so you can run 'sudo update-cachyos' from anywhere? [y/N]: " install_choice
    case "$install_choice" in
      y|Y )
        install -o root -g root -m 0755 "$SCRIPT_SOURCE" "$INSTALL_PATH"
        write_version_conf
        echo "[+] Installed! From now on, run: sudo update-cachyos"
        ;;
      * )
        echo "[+] Skipping installation to $INSTALL_PATH."
        ;;
    esac
  fi
fi

check_self_update
ensure_ignore_pkg

enable_cachyos() {
  sed -i -E 's/^#+\s*\[cachyos\]/[cachyos]/; s/^#+\s*(Include\s*=\s*\/etc\/pacman\.d\/cachyos-mirrorlist)/\1/' "$PACMAN_CONF"
}

disable_cachyos() {
  sed -i -E 's/^\[cachyos\]/#[cachyos]/; s/^(Include\s*=\s*\/etc\/pacman\.d\/cachyos-mirrorlist)/#\1/' "$PACMAN_CONF"
}

trap disable_cachyos EXIT

if ! pacman-key --list-keys "$CACHYOS_KEY" &>/dev/null; then
  pacman-key --recv-keys "$CACHYOS_KEY" --keyserver keyserver.ubuntu.com
  pacman-key --lsign-key "$CACHYOS_KEY"
fi

if ! grep -q 'cachyos' "$PACMAN_CONF"; then
  cat << 'EOF' >> "$PACMAN_CONF"

#[cachyos]
#Include = /etc/pacman.d/cachyos-mirrorlist
EOF
fi

if [ "$SYNC_SYSTEMD" = true ]; then
  free_up_boot_space
  if pacman -Qi systemd-boot-cachyos-signed &>/dev/null; then
    echo "[+] -systemd specified: removing systemd-boot-cachyos-signed..."
    pacman -R --noconfirm systemd-boot-cachyos-signed || pacman -Rdd --noconfirm systemd-boot-cachyos-signed
  fi

  echo "[+] Disabling [cachyos] before running full system update..."
  disable_cachyos

  echo "[+] Running pacman -Syu --noconfirm..."
  pacman -Syu --noconfirm

  free_up_boot_space
  echo "[+] Re-enabling [cachyos] to reinstall systemd-boot-cachyos-signed..."
  enable_cachyos
  pacman -Sy
  pacman -S --noconfirm systemd-boot-cachyos-signed

  if command -v sbctl &>/dev/null; then
    sbctl remove-file /boot/EFI/cachyos-eac/systemd-bootx64.efi 2>/dev/null || true
    sbctl remove-file /boot/EFI/systemd/systemd-bootx64.efi 2>/dev/null || true
  fi

  echo "[+] Disabling [cachyos] in $PACMAN_CONF..."
  disable_cachyos
  trap - EXIT
  echo "[SUCCESS] Updated system and reinstalled systemd-boot-cachyos-signed; [cachyos] is commented out again."
  exit 0
fi

echo "[+] Enabling [cachyos] temporarily to check for EAC and [cachyos] package updates..."
enable_cachyos
pacman -Sy

is_in_eac_pkgs() {
  local needle="$1"
  for item in "${EAC_PKGS[@]}"; do
    if [ "$item" = "$needle" ]; then
      return 0
    fi
  done
  return 1
}

EXTRA_CACHY_UPDATES=()
mapfile -t PENDING_ALL < <(pacman -Qu 2>/dev/null | awk '{print $1}' || true)
for pkg in "${PENDING_ALL[@]}"; do
  [ -z "$pkg" ] && continue
  if is_in_eac_pkgs "$pkg"; then
    continue
  fi
  repo=$(pacman -Si "$pkg" 2>/dev/null | awk -F': ' '/^Repository/{print $2; exit}' | tr -d '[:space:]' || true)
  if [ "$repo" = "cachyos" ]; then
    EXTRA_CACHY_UPDATES+=("$pkg")
  fi
done

if [ "$FORCE_REINSTALL" = true ]; then
  TARGET_PKGS=("${EAC_PKGS[@]}" "${EXTRA_CACHY_UPDATES[@]}")
  echo "[+] --force specified: reinstalling EAC packages (+ any pending [cachyos] updates): ${TARGET_PKGS[*]}"
else
  mapfile -t TARGET_PKGS < <(pacman -Qu "${EAC_PKGS[@]}" 2>/dev/null | awk '{print $1}' || true)
  TARGET_PKGS+=("${EXTRA_CACHY_UPDATES[@]}")

  if [ "${#TARGET_PKGS[@]}" -eq 0 ]; then
    echo "[+] All CachyOS EAC and [cachyos] packages are already up to date. Nothing to upgrade."
    disable_cachyos
    trap - EXIT
    echo "[SUCCESS] Checked updates and [cachyos] is commented out again."
    exit 0
  fi
  echo "[+] Upgrading available updates from [cachyos]: ${TARGET_PKGS[*]}"
fi

free_up_boot_space
pacman -S --noconfirm "${TARGET_PKGS[@]}"

if [[ " ${TARGET_PKGS[*]} " == *" linux-cachyos-eac "* ]] && [ -f /boot/vmlinuz-linux-cachyos-eac ]; then
  free_up_boot_space
  mkinitcpio -k /boot/vmlinuz-linux-cachyos-eac -g /boot/initramfs-linux-cachyos-eac-fallback.img -S autodetect
fi

if command -v sbctl &>/dev/null; then
  sbctl remove-file /boot/vmlinuz-linux-cachyos-eac 2>/dev/null || true
  sbctl remove-file /boot/EFI/cachyos-eac/systemd-bootx64.efi 2>/dev/null || true
  sbctl remove-file /boot/EFI/systemd/systemd-bootx64.efi 2>/dev/null || true
fi

echo "[+] Disabling [cachyos] in $PACMAN_CONF..."
disable_cachyos
trap - EXIT

echo "[SUCCESS] EAC and [cachyos] packages updated, and [cachyos] is commented out again."
