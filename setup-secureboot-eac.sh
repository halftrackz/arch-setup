#!/bin/bash
# Automated Secure Boot (sbctl + UKI) + CachyOS EAC Linux v2 setup for bare-metal Arch Linux
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "[-] Please run this script with sudo or as root."
  exit 1
fi

FLAG_FILE="/etc/hasrunbefore/true.txt"
BACKUP_DIR="/etc/hasranbefore"
PACMAN_CONF="/etc/pacman.conf"
CACHYOS_MIRRORLIST="/etc/pacman.d/cachyos-mirrorlist"
CACHYOS_KEY="F3B607488DB35A47"
US_CACHYOS_SERVER='Server = https://us.cachyos.org/repo/$arch/$repo'
BOOT_WARN_KB=25600

detect_machine_id() {
  local mid=""
  if [ -r /etc/machine-id ]; then
    mid=$(tr -d '[:space:]' < /etc/machine-id)
  fi
  if [ -z "$mid" ] && command -v systemd-id128 &>/dev/null; then
    mid=$(systemd-id128 machine-id 2>/dev/null | tr -d '[:space:]' || true)
  fi
  if [ -z "$mid" ]; then
    echo "[-] Could not determine machine ID from /etc/machine-id or systemd-id128."
    exit 1
  fi
  printf '%s' "$mid"
}

MACHINE_ID="$(detect_machine_id)"
EAC_BOOT_DIR="/boot/${MACHINE_ID}"
EAC_BOOT_KERNEL_DIR="${EAC_BOOT_DIR}/linux-cachyos-eac"

EAC_IGNORE_PKGS=(
  linux-cachyos-eac
  cachyos-eac-signing-key
  systemd-boot-cachyos-signed
  cachyos-eac-grub-hook
  cachyos-settings
  cachyos-keyring
  cachyos-mirrorlist
)

for mod_pkg in linux-cachyos-eac-nvidia-open linux-cachyos-eac-nvidia-580xx linux-cachyos-eac-r8125; do
  if pacman -Qi "$mod_pkg" &>/dev/null; then
    EAC_IGNORE_PKGS+=("$mod_pkg")
  fi
done

unlock_efivars() {
  chattr -i /sys/firmware/efi/efivars/PK-* /sys/firmware/efi/efivars/KEK-* /sys/firmware/efi/efivars/db-* 2>/dev/null || true
}

free_up_boot_space() {
  local avail_kb
  avail_kb=$(df --output=avail /boot 2>/dev/null | tail -n1 | tr -d '[:space:]' || echo "0")

  if [ "${avail_kb:-0}" -lt "$BOOT_WARN_KB" ]; then
    echo "[!] Almost full on /boot (${avail_kb} KB available). Cleaning stale/duplicate boot artifacts..."
    rm -f \
      /boot/initramfs-linux-fallback.img \
      /boot/initramfs-linux-cachyos-eac-fallback.img \
      /boot/EFI/Linux/arch-linux-fallback.efi \
      /boot/EFI/Linux/cachyos-eac-fallback.efi \
      /boot/EFI/cachyos-eac/systemd-bootx64.efi.new \
      /boot/*.tmp /boot/EFI/Linux/*.tmp \
      2>/dev/null || true

    if [ -d "$EAC_BOOT_DIR" ]; then
      rm -f \
        "${EAC_BOOT_DIR}/initramfs-linux-cachyos-eac-fallback.img" \
        "${EAC_BOOT_DIR}/initramfs-linux-cachyos-eac.img" \
        "${EAC_BOOT_DIR}/linux-cachyos-eac/initramfs-linux-cachyos-eac.img" \
        2>/dev/null || true
    fi
  fi
}

dedupe_pacman_repos() {
  python3 - "$PACMAN_CONF" << 'PYEOF'
import re
import sys
from pathlib import Path

conf_path = Path(sys.argv[1])
lines = conf_path.read_text().splitlines(keepends=True)

seen_repos = set()
out_lines = []
skip_duplicate_block = False

for line in lines:
    stripped = line.strip()
    m = re.match(r"^\[([^\]]+)\]$", stripped)
    if m:
        repo_name = m.group(1)
        if repo_name != "options":
            if repo_name in seen_repos:
                skip_duplicate_block = True
                continue
            seen_repos.add(repo_name)
        skip_duplicate_block = False
        out_lines.append(line)
        continue

    if skip_duplicate_block and re.match(r"^#+\s*\[[^\]]+\]$", stripped):
        skip_duplicate_block = False
        out_lines.append(line)
        continue

    if skip_duplicate_block:
        continue

    out_lines.append(line)

conf_path.write_text("".join(out_lines))
PYEOF
}

switch_to_testing_repos() {
  if [ ! -f "${PACMAN_CONF}.pre-testing.bak" ]; then
    cp "$PACMAN_CONF" "${PACMAN_CONF}.pre-testing.bak"
  fi

  python3 - "$PACMAN_CONF" << 'PYEOF'
import re
import sys
from pathlib import Path

conf_path = Path(sys.argv[1])
text = conf_path.read_text()

for repo in ("core-testing", "extra-testing", "multilib-testing", "core", "extra", "multilib"):
    text = re.sub(
        rf"(?m)^#+\s*\[{re.escape(repo)}\]\s*\n#+\s*(Include\s*=\s*/etc/pacman\.d/mirrorlist)",
        rf"[{repo}]\n\1",
        text,
    )

conf_path.write_text(text)
PYEOF
  dedupe_pacman_repos
  echo "[+] Enabled testing repos alongside core, extra, and multilib in $PACMAN_CONF."
}

prefer_us_cachyos_mirror() {
  if [ ! -f "$CACHYOS_MIRRORLIST" ]; then
    return 0
  fi

  if [ ! -f "${CACHYOS_MIRRORLIST}.bak" ]; then
    cp "$CACHYOS_MIRRORLIST" "${CACHYOS_MIRRORLIST}.bak"
  fi

  sed -i 's|^Server = https://cdn77\.cachyos\.org|#Server = https://cdn77.cachyos.org|' "$CACHYOS_MIRRORLIST"
  if ! grep -qxF "$US_CACHYOS_SERVER" "$CACHYOS_MIRRORLIST"; then
    sed -i "1i ${US_CACHYOS_SERVER}" "$CACHYOS_MIRRORLIST"
  fi
}

configure_ignore_pkg() {
  sed -i '/^IgnorePkg = llvm llvm-libs clang clang-libs lld compiler-rt pahole$/d' "$PACMAN_CONF"

  local current_ignore
  current_ignore=$(grep -E '^IgnorePkg\s*=' "$PACMAN_CONF" | head -n1 || true)

  if [ -z "$current_ignore" ]; then
    local pkg_list="${EAC_IGNORE_PKGS[*]}"
    sed -i "/^\[options\]/a IgnorePkg = ${pkg_list}" "$PACMAN_CONF"
    echo "[+] Added IgnorePkg rule for CachyOS EAC packages in $PACMAN_CONF."
    return
  fi

  local updated_line="$current_ignore"
  for pkg in "${EAC_IGNORE_PKGS[@]}"; do
    if ! grep -qw "$pkg" <<< "$updated_line"; then
      updated_line="${updated_line} ${pkg}"
    fi
  done

  if [ "$updated_line" != "$current_ignore" ]; then
    sed -i "s|^${current_ignore}|${updated_line}|" "$PACMAN_CONF"
    echo "[+] Updated IgnorePkg rule with missing CachyOS EAC packages in $PACMAN_CONF."
  else
    echo "[+] CachyOS EAC packages are already present in IgnorePkg."
  fi
}

ensure_cachyos_repo_present() {
  if ! grep -qE '^\s*#*\s*\[cachyos\]\s*$' "$PACMAN_CONF"; then
    cat << 'CACHYEOF' >> "$PACMAN_CONF"

[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist
CACHYEOF
  fi
}

enable_cachyos_repo() {
  prefer_us_cachyos_mirror
  ensure_cachyos_repo_present
  sed -i -E 's/^#+\s*\[cachyos\]/[cachyos]/; s/^#+\s*(Include\s*=\s*\/etc\/pacman\.d\/cachyos-mirrorlist)/\1/' "$PACMAN_CONF"
  dedupe_pacman_repos
  grep -qE '^\[cachyos\]\s*$' "$PACMAN_CONF"
  pacman -Sy
}

disable_cachyos_repo() {
  sed -i -E 's/^\[cachyos\]/#[cachyos]/; s/^(Include\s*=\s*\/etc\/pacman\.d\/cachyos-mirrorlist)/#\1/' "$PACMAN_CONF"
}

prepare_cachyos_repo_entry() {
  if ! pacman-key --list-keys "$CACHYOS_KEY" &>/dev/null; then
    echo "[+] Importing and locally signing CachyOS repository key ($CACHYOS_KEY)..."
    pacman-key --recv-keys "$CACHYOS_KEY" --keyserver keyserver.ubuntu.com
    pacman-key --lsign-key "$CACHYOS_KEY"
  fi

  if [ ! -f "$CACHYOS_MIRRORLIST" ]; then
    echo "[+] Installing cachyos-keyring and cachyos-mirrorlist..."
    curl -fsSL "https://us.cachyos.org/repo/x86_64/cachyos/cachyos-keyring-20240331-1-any.pkg.tar.zst" -o /tmp/cachyos-keyring.pkg.tar.zst
    curl -fsSL "https://us.cachyos.org/repo/x86_64/cachyos/cachyos-mirrorlist-27-1-any.pkg.tar.zst" -o /tmp/cachyos-mirrorlist.pkg.tar.zst
    pacman -U --noconfirm /tmp/cachyos-keyring.pkg.tar.zst /tmp/cachyos-mirrorlist.pkg.tar.zst
    rm -f /tmp/cachyos-keyring.pkg.tar.zst /tmp/cachyos-mirrorlist.pkg.tar.zst
  fi

  prefer_us_cachyos_mirror
  ensure_cachyos_repo_present
  dedupe_pacman_repos
}

sync_eac_machine_boot_files() {
  free_up_boot_space
  if [ -f "$EAC_BOOT_KERNEL_DIR" ] && [ ! -d "$EAC_BOOT_KERNEL_DIR" ]; then
    rm -f "$EAC_BOOT_KERNEL_DIR"
  fi
  if [ -d "$EAC_BOOT_KERNEL_DIR" ] && [ -f /boot/initramfs-linux-cachyos-eac.img ]; then
    cp -f /boot/initramfs-linux-cachyos-eac.img "${EAC_BOOT_KERNEL_DIR}/initramfs-linux-cachyos-eac.img" || true
  fi
}

install_update_cachyos_helper() {
  cat << 'HELPEREOF' > /usr/local/bin/update-cachyos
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
HELPEREOF
  chown root:root /usr/local/bin/update-cachyos
  chmod 0755 /usr/local/bin/update-cachyos
  mkdir -p /etc/hasranbefore
  cat << 'VEOF' > /etc/hasranbefore/version.conf
UPDATE_CACHYOS_VERSION="1.3.4"
VEOF
}

echo "[+] Detected machine ID: $MACHINE_ID (EAC boot dir: $EAC_BOOT_DIR)"

# Step 0: Enable testing repos alongside core, extra, and multilib and upgrade system packages BEFORE anything else
echo "[+] Step 0: Enabling Arch testing repositories and updating all packages before setup..."
disable_cachyos_repo
switch_to_testing_repos
configure_ignore_pkg
pacman -Syu --noconfirm

apply_configs_and_rebuild() {
  configure_ignore_pkg
  free_up_boot_space

  echo "[+] Ensuring os-prober is installed..."
  pacman -S --noconfirm --needed os-prober

  if [ ! -f /etc/kernel/cmdline ]; then
    echo "[!] /etc/kernel/cmdline does not exist."
    read -p "[?] Do you want to copy /proc/cmdline to /etc/kernel/cmdline just in case so pacman/mkinitcpio doesn't hit errors? [y/N]: " cmdline_choice
    case "$cmdline_choice" in
      y|Y )
        mkdir -p /etc/kernel
        sed -E 's/(^| )BOOT_IMAGE=[^ ]+//g; s/^ //; s/ $//' /proc/cmdline > /etc/kernel/cmdline
        echo "[+] Wrote /etc/kernel/cmdline from /proc/cmdline (stripped BOOT_IMAGE= if present)."
        ;;
      * )
        echo "[+] Skipping /etc/kernel/cmdline creation."
        ;;
    esac
  fi

  echo "[+] Checking NVIDIA GPU and proprietary driver configuration..."
  read -p "[?] Do you have an NVIDIA GPU with proprietary drivers installed? [y/N]: " nvidia_choice
  EXTRA_PARAMS=""
  case "$nvidia_choice" in
    y|Y )
      echo "[+] Configuring parameters for NVIDIA (nvidia-drm.modeset=1)..."
      EXTRA_PARAMS=" nvidia-drm.modeset=1"
      pacman -S --noconfirm --needed nvidia-open
      ;;
    * )
      echo "[+] Skipping NVIDIA specific parameters."
      ;;
  esac

  echo "[+] Checking CachyOS EAC kernel (linux-cachyos-eac) installation..."
  read -p "[?] Do you want to install/configure the linux-cachyos-eac kernel for EAC Linux v2 / Fortnite? [y/N]: " cachy_choice
  INSTALL_CACHYOS=false
  CACHYOS_REPO_HELD_OPEN=false
  case "$cachy_choice" in
    y|Y )
      INSTALL_CACHYOS=true
      prepare_cachyos_repo_entry

      rm -f /etc/mkinitcpio.d/linux-cachyos-eac.preset
      rm -f /boot/EFI/Linux/cachyos-eac.efi /boot/EFI/Linux/cachyos-eac-fallback.efi
      sbctl remove-bundle /boot/EFI/Linux/cachyos-eac.efi 2>/dev/null || true
      sbctl remove-bundle /boot/EFI/Linux/cachyos-eac-fallback.efi 2>/dev/null || true
      sbctl remove-file /boot/EFI/Linux/cachyos-eac.efi 2>/dev/null || true
      sbctl remove-file /boot/EFI/Linux/cachyos-eac-fallback.efi 2>/dev/null || true
      sbctl remove-file /boot/vmlinuz-linux-cachyos-eac 2>/dev/null || true

      if pacman -Qi linux-cachyos-eac-headers &>/dev/null; then
        echo "[+] Removing linux-cachyos-eac-headers (DKMS modules are blocked under EAC lockdown)..."
        pacman -Rns --noconfirm linux-cachyos-eac-headers
      fi

      trap disable_cachyos_repo EXIT
      enable_cachyos_repo
      CACHYOS_REPO_HELD_OPEN=true

      echo "[+] Installing CachyOS EAC kernel, signing key, signed systemd-boot, and EAC tools..."
      pacman -S --noconfirm --needed \
        sbsigntools tpm2-tools efibootmgr os-prober \
        cachyos-eac-signing-key systemd-boot-cachyos-signed cachyos-eac-grub-hook cachyos-settings

      pacman -S --noconfirm linux-cachyos-eac
      sbctl remove-file /boot/vmlinuz-linux-cachyos-eac 2>/dev/null || true

      case "$nvidia_choice" in
        y|Y )
          echo "[+] Installing prebuilt NVIDIA open kernel module for linux-cachyos-eac (Turing+)..."
          pacman -S --noconfirm --needed linux-cachyos-eac-nvidia-open
          ;;
      esac

      echo "[+] Installing /usr/local/bin/update-cachyos command..."
      install_update_cachyos_helper

      if command -v sbctl &>/dev/null; then
        unlock_efivars
        if [ ! -f /var/lib/sbctl/keys/db/db.key ]; then
          echo "[+] Generating sbctl keys before enrolling CachyOS EAC CA..."
          sbctl create-keys
        fi
        if ! sbctl list-enrolled-keys 2>/dev/null | grep -qi "CachyOS EAC CA"; then
          echo "[+] Appending CachyOS EAC CA to Secure Boot db (keeping your existing keys)..."
          sbctl enroll-keys --append --partial db --custom --ignore-immutable || true
        else
          echo "[+] CachyOS EAC CA is already enrolled in Secure Boot db. Skipping."
        fi
      fi
      ;;
    * )
      echo "[+] Skipping linux-cachyos-eac installation."
      ;;
  esac

  CURRENT_CMDLINE=$(grep "^GRUB_CMDLINE_LINUX_DEFAULT=" /etc/default/grub 2>/dev/null | cut -d'"' -f2 || true)
  if [[ "$CURRENT_CMDLINE" != *"nvidia-drm.modeset=1"* ]] && [ -n "$EXTRA_PARAMS" ]; then
    NEW_CMDLINE="${CURRENT_CMDLINE}${EXTRA_PARAMS}"
    sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"${NEW_CMDLINE}\"|" /etc/default/grub
  fi

  sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=5/' /etc/default/grub 2>/dev/null || echo "GRUB_TIMEOUT=5" >> /etc/default/grub
  sed -i 's/^#\?GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub 2>/dev/null || echo "GRUB_DISABLE_OS_PROBER=false" >> /etc/default/grub

  mkdir -p "$BACKUP_DIR"

  if [ -f /etc/grub.d/10_linux ]; then
    echo "[+] Moving /etc/grub.d/10_linux to $BACKUP_DIR/10_linux.bak..."
    mv /etc/grub.d/10_linux "$BACKUP_DIR/10_linux.bak"
  elif [ -f "$BACKUP_DIR/10_linux.bak" ]; then
    echo "[+] $BACKUP_DIR/10_linux.bak already exists. Skipping move."
  fi

  echo "[+] Overwriting /etc/mkinitcpio.d/linux.preset with correct UKI paths..."
  mkdir -p /boot/EFI/Linux
  cat << 'PRESETEOF' > /etc/mkinitcpio.d/linux.preset
# mkinitcpio preset file for the 'linux' package

ALL_config="/etc/mkinitcpio.conf"
ALL_kver="/boot/vmlinuz-linux"

PRESETS=('default' 'fallback')

default_uki="/boot/EFI/Linux/arch-linux.efi"
fallback_uki="/boot/EFI/Linux/arch-linux-fallback.efi"
fallback_options="-S autodetect"
PRESETEOF

  sbctl remove-bundle /boot/EFI/Linux/arch-linux.efi 2>/dev/null || true
  sbctl remove-bundle /boot/EFI/Linux/arch-linux-fallback.efi 2>/dev/null || true
  echo "[+] Removed sbctl bundles for Arch default and fallback UKIs (if present)."

  free_up_boot_space
  echo "[+] Generating UKI bundles via mkinitcpio..."
  mkinitcpio -P

  free_up_boot_space
  if [ -f /boot/vmlinuz-linux-cachyos-eac ]; then
    echo "[+] Generating fallback initramfs for linux-cachyos-eac recovery entry..."
    mkinitcpio -k /boot/vmlinuz-linux-cachyos-eac -g /boot/initramfs-linux-cachyos-eac-fallback.img -S autodetect || true
  fi

  sync_eac_machine_boot_files

  echo "[+] Reinstalling GRUB with shim verification bypassed and TPM support..."
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --modules="tpm" --disable-shim-lock

  if [ "$INSTALL_CACHYOS" = true ] && command -v eac-setup &>/dev/null; then
    echo "[+] Ensuring cachyos-eac-signing-key is present before eac-setup..."
    pacman -S --noconfirm --needed cachyos-eac-signing-key || true
    echo "[+] Clearing immutable attributes on efivars right before eac-setup..."
    unlock_efivars
    echo "[+] Running CachyOS eac-setup..."
    [ -d /boot/loader ] || bootctl install --esp-path=/boot --no-variables >/dev/null 2>&1 || true
    eac-setup -y || eac-setup || true
    sync_eac_machine_boot_files
    GRUB_BOOT_NUM=$(efibootmgr | grep -i "GRUB" | head -n1 | sed -E 's/^Boot([0-9A-Fa-f]{4}).*/\1/' || true)
    if [ -n "$GRUB_BOOT_NUM" ]; then
      CURRENT_ORDER=$(efibootmgr | grep "^BootOrder:" | awk '{print $2}' | tr ',' '\n' | grep -v "^${GRUB_BOOT_NUM}$" | paste -sd, - || true)
      if [ -n "$CURRENT_ORDER" ]; then
        efibootmgr -o "${GRUB_BOOT_NUM},${CURRENT_ORDER}" >/dev/null 2>&1 || true
      else
        efibootmgr -o "${GRUB_BOOT_NUM}" >/dev/null 2>&1 || true
      fi
    fi
    sbctl remove-file /boot/vmlinuz-linux-cachyos-eac 2>/dev/null || true
    sbctl remove-file /boot/EFI/systemd/systemd-bootx64.efi 2>/dev/null || true
    sbctl remove-file /boot/EFI/cachyos-eac/systemd-bootx64.efi 2>/dev/null || true
  fi

  if [ "$CACHYOS_REPO_HELD_OPEN" = true ]; then
    disable_cachyos_repo
    trap - EXIT
    CACHYOS_REPO_HELD_OPEN=false
  fi

  rm -f /etc/grub.d/40_custom /etc/grub.d/41_custom /etc/grub.d/05_custom_uki /etc/grub.d/*.bak

  CACHY_MAIN_ENTRY=""
  CACHY_ADVANCED_ENTRIES=""
  if [ -f /boot/vmlinuz-linux-cachyos-eac ]; then
    CACHY_ROOT_ARGS=$(cat /etc/kernel/cmdline 2>/dev/null || sed -E 's/(^| )BOOT_IMAGE=[^ ]+//g; s/^ //; s/ $//' /proc/cmdline)

    SDBOOT_EFI=""
    for candidate in /EFI/cachyos-eac/systemd-bootx64.efi /EFI/systemd/systemd-bootx64.efi; do
      if [ -f "/boot${candidate}" ]; then
        SDBOOT_EFI="$candidate"
        break
      fi
    done

    if [ -n "$SDBOOT_EFI" ]; then
      CACHY_MAIN_ENTRY="
menuentry 'Arch Linux (CachyOS EAC)' --class arch --class gnu-linux --class gnu --class os {
    insmod efi_gop
    echo \"Loading CachyOS EAC Verified Boot Manager ...\"
    chainloader ${SDBOOT_EFI}
}"
    else
      CACHY_MAIN_ENTRY="
menuentry 'Arch Linux (CachyOS EAC)' --class arch --class gnu-linux --class gnu --class os {
    insmod efi_gop
    echo \"Loading Linux, linux-cachyos-eac ...\"
    linux /vmlinuz-linux-cachyos-eac ${CACHY_ROOT_ARGS}
    echo \"Loading initial ramdisk ...\"
    initrd /initramfs-linux-cachyos-eac.img
}"
    fi

    CACHY_ADVANCED_ENTRIES="
    menuentry 'Arch Linux, with Linux linux-cachyos-eac' --class arch --class gnu-linux --class gnu --class os {
        insmod efi_gop
        echo \"Loading Linux, linux-cachyos-eac ...\"
        linux /vmlinuz-linux-cachyos-eac ${CACHY_ROOT_ARGS}
        echo \"Loading initial ramdisk ...\"
        initrd /initramfs-linux-cachyos-eac.img
    }
    menuentry 'Arch Linux, with Linux linux-cachyos-eac (recovery mode)' --class arch --class gnu-linux --class gnu --class os {
        insmod efi_gop
        echo \"Loading Recovery CachyOS EAC Kernel!\"
        linux /vmlinuz-linux-cachyos-eac ${CACHY_ROOT_ARGS}
        echo \"Loading initial ramdisk ...\"
        initrd /initramfs-linux-cachyos-eac-fallback.img
    }"
  fi

  echo "[+] Creating clean top-priority custom GRUB script in /etc/grub.d/05_custom..."
  cat << OUTEREOF > /etc/grub.d/05_custom
#!/bin/sh
cat << 'EOF'
menuentry 'Arch Linux' --class arch --class gnu-linux --class gnu --class os {
    insmod efi_gop
    echo "Loading Linux, linux ..."
    echo "Loading initial ramdisk ..."
    chainloader /EFI/Linux/arch-linux.efi
}
${CACHY_MAIN_ENTRY}

submenu 'Advanced options for Arch Linux' {
    menuentry 'Arch Linux, with Linux linux' --class arch --class gnu-linux --class gnu --class os {
        insmod efi_gop
        echo "Loading Linux, linux ..."
        echo "Loading initial ramdisk ..."
        chainloader /EFI/Linux/arch-linux.efi
    }
    menuentry 'Arch Linux, with Linux linux (recovery mode)' --class arch --class gnu-linux --class gnu --class os {
        insmod efi_gop
        echo "Loading Recovery Arch Kernel!"
        echo "Loading initial ramdisk ..."
        chainloader /EFI/Linux/arch-linux-fallback.efi
    }
${CACHY_ADVANCED_ENTRIES}
}
EOF
OUTEREOF
  chmod 0755 /etc/grub.d/05_custom

  echo "[+] Updating main GRUB configuration..."
  grub-mkconfig -o /boot/grub/grub.cfg

  echo "[+] Ensuring all tracked custom EFI binaries are signed (leaving CachyOS EAC binaries untouched)..."
  sbctl sign-all

  HOOK_FILE="/etc/pacman.d/hooks/sbctl.hook"
  if [ -f "$HOOK_FILE" ]; then
    read -r -d '' OLD_HOOK_V1 << 'HOOKV1EOF' || true
[Trigger]
Operation = Upgrade
Type = Package
Target = linux
Target = grub
Target = mkinitcpio

[Action]
Description = Automatically rebuilding UKIs and signing EFI binaries for Secure Boot...
When = PostTransaction
Exec = /bin/sh -c 'mkinitcpio -P && sbctl sign-all && grub-mkconfig -o /boot/grub/grub.cfg'
HOOKV1EOF

    read -r -d '' OLD_HOOK_V2 << 'HOOKV2EOF' || true
[Trigger]
Operation = Upgrade
Type = Package
Target = linux
Target = grub
Target = mkinitcpio

[Action]
Description = Automatically rebuilding UKIs and signing EFI binaries for Secure Boot...
When = PostTransaction
Exec = /bin/sh -c 'if sbctl bundle list 2>/dev/null | grep -q "/boot/EFI/Linux/arch-linux.efi"; then sbctl remove-bundle /boot/EFI/Linux/arch-linux.efi; fi && mkinitcpio -P && sbctl sign-all && grub-mkconfig -o /boot/grub/grub.cfg'
HOOKV2EOF

    CURRENT_HOOK="$(cat "$HOOK_FILE")"
    if [ "$CURRENT_HOOK" = "$OLD_HOOK_V1" ] || [ "$CURRENT_HOOK" = "$OLD_HOOK_V2" ]; then
      echo "[+] Removing obsolete $HOOK_FILE..."
      rm -f "$HOOK_FILE"
    fi
  fi
}

if [ -f "$FLAG_FILE" ]; then
  echo "[+] Previous run flag detected at $FLAG_FILE."
  read -p "[?] Do you only want to update/fix GRUB, UKIs, and EAC setup without re-enrolling keys? [y/N]: " choice
  case "$choice" in
    y|Y )
      echo "[+] Running quick update..."
      apply_configs_and_rebuild
      echo "[SUCCESS] Quick update completed! Select 'Arch Linux (CachyOS EAC)' in GRUB to boot straight into the verified EAC chain."
      exit 0
      ;;
    * )
      echo "[+] Proceeding with full installation routine..."
      ;;
  esac
fi

echo "[+] Step 1: Checking and installing sbctl if missing..."
if ! pacman -Qi sbctl &>/dev/null; then
  echo "[+] sbctl is not installed. Installing via pacman..."
  pacman -S --noconfirm sbctl
else
  echo "[+] sbctl is already installed."
fi

echo "[+] Step 2: Unlocking EFI variables (clearing immutable flags if present)..."
unlock_efivars

SB_STATUS=$(sbctl status 2>/dev/null | grep -i "Setup Mode" | awk '{print $NF}' || true)
if [ "$SB_STATUS" = "Enabled" ]; then
  if [ ! -f /var/lib/sbctl/keys/db/db.key ]; then
    echo "[+] Generating sbctl keys before enrolling..."
    sbctl create-keys
  fi
  echo "[+] Setup Mode is enabled. Enrolling Secure Boot keys via sbctl..."
  sbctl enroll-keys --microsoft
else
  echo "[!] Setup Mode is not enabled (status: ${SB_STATUS:-unknown}). Skipping initial key enrollment."
fi

apply_configs_and_rebuild

mkdir -p "$(dirname "$FLAG_FILE")"
echo "true" > "$FLAG_FILE"
echo "[SUCCESS] Full Secure Boot + CachyOS EAC setup completed."
