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
CACHYOS_KEY="F3B607488DB35A47"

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

configure_ignore_pkg() {
  # Remove old hardcoded IgnorePkg line if present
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

enable_cachyos_repo() {
  sed -i -E 's/^#+\s*\[cachyos\]/[cachyos]/; s/^#+\s*(Include\s*=\s*\/etc\/pacman\.d\/cachyos-mirrorlist)/\1/' "$PACMAN_CONF"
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

  if [ ! -f /etc/pacman.d/cachyos-mirrorlist ]; then
    echo "[+] Installing cachyos-keyring and cachyos-mirrorlist..."
    curl -fsSL "https://mirror.cachyos.org/repo/x86_64/cachyos/cachyos-keyring-20240331-1-any.pkg.tar.zst" -o /tmp/cachyos-keyring.pkg.tar.zst
    curl -fsSL "https://mirror.cachyos.org/repo/x86_64/cachyos/cachyos-mirrorlist-27-1-any.pkg.tar.zst" -o /tmp/cachyos-mirrorlist.pkg.tar.zst
    pacman -U --noconfirm /tmp/cachyos-keyring.pkg.tar.zst /tmp/cachyos-mirrorlist.pkg.tar.zst
    rm -f /tmp/cachyos-keyring.pkg.tar.zst /tmp/cachyos-mirrorlist.pkg.tar.zst
  fi

  if ! grep -q 'cachyos' "$PACMAN_CONF"; then
    echo "[+] Appending disabled [cachyos] block at the bottom of $PACMAN_CONF..."
    cat << 'CACHYEOF' >> "$PACMAN_CONF"

#[cachyos]
#Include = /etc/pacman.d/cachyos-mirrorlist
CACHYEOF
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

SCRIPT_VERSION="1.1.0"
PACMAN_CONF="/etc/pacman.conf"
CACHYOS_KEY="F3B607488DB35A47"
STATE_DIR="/etc/hasranbefore"
FIRST_RUN_FLAG="$STATE_DIR/update-cachyOS.txt"
VERSION_CONF="$STATE_DIR/version.conf"
INSTALL_PATH="/usr/local/bin/update-cachyos"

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

ensure_ignore_pkg() {
  local ignore_list=("${EAC_PKGS[@]}" cachyos-keyring cachyos-mirrorlist)
  local current_ignore
  current_ignore=$(grep -E '^IgnorePkg\s*=' "$PACMAN_CONF" | head -n1 || true)

  if [ -z "$current_ignore" ]; then
    sed -i "/^\[options\]/a IgnorePkg = ${ignore_list[*]}" "$PACMAN_CONF"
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
  fi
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

  cat << VEOF > "$VERSION_CONF"
UPDATE_CACHYOS_VERSION="$SCRIPT_VERSION"
VEOF

  local src_script
  src_script="$(readlink -f "${BASH_SOURCE[0]}")"
  if [ "$src_script" != "$INSTALL_PATH" ]; then
    read -p "[?] Script version is ${SCRIPT_VERSION} (previous: ${recorded_version:-none}). Reinstall/update to ${INSTALL_PATH} for 'sudo update-cachyos'? [y/N]: " reinstall_choice
    case "$reinstall_choice" in
      y|Y )
        install -o root -g root -m 0755 "$src_script" "$INSTALL_PATH"
        echo "[+] Installed/updated to $INSTALL_PATH. Run anytime with: sudo update-cachyos"
        ;;
      * )
        echo "[+] Skipping reinstall to $INSTALL_PATH."
        ;;
    esac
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

echo "[+] Enabling [cachyos] temporarily to update EAC packages only..."
enable_cachyos
pacman -Sy

echo "[+] Upgrading EAC packages: ${EAC_PKGS[*]}"
pacman -S --noconfirm "${EAC_PKGS[@]}"

if [ -f /boot/vmlinuz-linux-cachyos-eac ]; then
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

echo "[SUCCESS] EAC packages updated and [cachyos] is commented out again."
HELPEREOF
  chown root:root /usr/local/bin/update-cachyos
  chmod 0755 /usr/local/bin/update-cachyos
}

apply_configs_and_rebuild() {
  configure_ignore_pkg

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
      ;;
    * )
      echo "[+] Skipping NVIDIA specific parameters."
      ;;
  esac

  echo "[+] Checking CachyOS EAC kernel (linux-cachyos-eac) installation..."
  read -p "[?] Do you want to install/configure the linux-cachyos-eac kernel for EAC Linux v2 / Fortnite? [y/N]: " cachy_choice
  INSTALL_CACHYOS=false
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

      echo "[+] Installing CachyOS EAC kernel, signing key, signed systemd-boot, and EAC tools..."
      pacman -S --noconfirm --needed \
        sbsigntools tpm2-tools efibootmgr \
        cachyos-eac-signing-key systemd-boot-cachyos-signed cachyos-eac-grub-hook cachyos-settings

      pacman -S --noconfirm linux-cachyos-eac
      sbctl remove-file /boot/vmlinuz-linux-cachyos-eac 2>/dev/null || true

      case "$nvidia_choice" in
        y|Y )
          echo "[+] Installing prebuilt NVIDIA open kernel module for linux-cachyos-eac (Turing+)..."
          pacman -S --noconfirm --needed linux-cachyos-eac-nvidia-open
          ;;
      esac

      disable_cachyos_repo
      trap - EXIT

      echo "[+] Installing /usr/local/bin/update-cachyos command..."
      install_update_cachyos_helper

      if command -v sbctl &>/dev/null; then
        if ! sbctl list-enrolled-keys 2>/dev/null | grep -qi "CachyOS EAC CA"; then
          echo "[+] Appending CachyOS EAC CA to Secure Boot db (keeping your existing keys)..."
          sbctl enroll-keys --append --partial db --custom --ignore-immutable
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

  echo "[+] Generating UKI bundles via mkinitcpio..."
  mkinitcpio -P

  if [ -f /boot/vmlinuz-linux-cachyos-eac ]; then
    echo "[+] Generating fallback initramfs for linux-cachyos-eac recovery entry..."
    mkinitcpio -k /boot/vmlinuz-linux-cachyos-eac -g /boot/initramfs-linux-cachyos-eac-fallback.img -S autodetect
  fi

  echo "[+] Reinstalling GRUB with shim verification bypassed and TPM support..."
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --modules="tpm" --disable-shim-lock

  if [ "$INSTALL_CACHYOS" = true ] && command -v eac-setup &>/dev/null; then
    echo "[+] Running CachyOS eac-setup to deploy verified CachyOS systemd-boot EFI binary..."
    eac-setup -y || eac-setup || true
    GRUB_BOOT_NUM=$(efibootmgr | grep -i "GRUB" | head -n1 | sed -E 's/^Boot([0-9A-Fa-f]{4}).*/\1/')
    if [ -n "$GRUB_BOOT_NUM" ]; then
      CURRENT_ORDER=$(efibootmgr | grep "^BootOrder:" | awk '{print $2}' | tr ',' '\n' | grep -v "^${GRUB_BOOT_NUM}$" | paste -sd, -)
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
chattr -i /sys/firmware/efi/efivars/PK-* 2>/dev/null || true
chattr -i /sys/firmware/efi/efivars/KEK-* 2>/dev/null || true
chattr -i /sys/firmware/efi/efivars/db-* 2>/dev/null || true

SB_STATUS=$(sbctl status | grep "Setup Mode" | awk '{print $3}')
if [ "$SB_STATUS" = "Disabled" ] || [ "$SB_STATUS" = "false" ]; then
  echo "[-] ERROR: Setup Mode is currently disabled in your motherboard's NVRAM."
  exit 1
else
  echo "[+] Setup Mode is verified as Enabled. Proceeding with key enrollment..."
fi

echo "[+] Step 4: Creating and enrolling custom Secure Boot keys..."
sbctl create-keys || true
sbctl enroll-keys --microsoft

echo "[+] Step 6: Executing config setup, UKI builds, EAC setup, and GRUB deployment..."
apply_configs_and_rebuild

echo "[+] Step 7: Signing generated Arch UKI EFI binaries and GRUB bootloaders..."
[ -f /boot/EFI/Linux/arch-linux.efi ] && sbctl sign -s /boot/EFI/Linux/arch-linux.efi
[ -f /boot/EFI/Linux/arch-linux-fallback.efi ] && sbctl sign -s /boot/EFI/Linux/arch-linux-fallback.efi
[ -f /boot/EFI/GRUB/grubx64.efi ] && sbctl sign -s /boot/EFI/GRUB/grubx64.efi
[ -f /boot/grub/x86_64-efi/core.efi ] && sbctl sign -s /boot/grub/x86_64-efi/core.efi
[ -f /boot/grub/x86_64-efi/grub.efi ] && sbctl sign -s /boot/grub/x86_64-efi/grub.efi

echo "[+] Step 8: Creating initial run flag file..."
mkdir -p "$BACKUP_DIR"
echo "true" > "$FLAG_FILE"

echo "[SUCCESS] Complete setup, key enrollment, UKI generation, EAC setup, and GRUB menu setup are complete!"
