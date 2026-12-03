#!/bin/bash
set -uo pipefail

if [ "$EUID" -eq 0 ]; then
  echo "[-] Run this script as your normal user (not with sudo). It will prompt for sudo when needed."
  exit 1
fi

STATE_DIR="/etc/hasranbefore"
FLAG_FILE="$STATE_DIR/update-all-ranbefore"
INSTALL_PATH="/usr/local/bin/update-all"

if [ ! -f "$FLAG_FILE" ]; then
  SCRIPT_SOURCE="$(readlink -f "${BASH_SOURCE[0]}")"
  echo "[+] First run detected. Creating state file at $FLAG_FILE..."
  sudo mkdir -p "$STATE_DIR"
  echo "true" | sudo tee "$FLAG_FILE" >/dev/null

  if [ "$SCRIPT_SOURCE" != "$INSTALL_PATH" ]; then
    read -p "[?] Install this script to $INSTALL_PATH so you can run 'update-all' from anywhere? [y/N]: " install_choice
    case "$install_choice" in
      y|Y )
        sudo install -o root -g root -m 0755 "$SCRIPT_SOURCE" "$INSTALL_PATH"
        echo "[+] Installed! From now on, run: update-all"
        ;;
      * )
        echo "[+] Skipping installation to $INSTALL_PATH."
        ;;
    esac
  fi
fi

echo "[+] Updating Arch system packages (pacman -Syu)..."
sudo pacman -Syu

echo "[+] Checking for EAC updater..."
if command -v update-cachyos &>/dev/null; then
  sudo update-cachyos
elif command -v update-cachyOS &>/dev/null; then
  sudo update-cachyOS
fi

if command -v yay &>/dev/null; then
  echo "[+] Updating AUR packages (yay)..."
  yay
fi

if command -v flatpak &>/dev/null; then
  echo "[+] Updating system Flatpaks..."
  sudo flatpak upgrade -y || sudo flatpak upgrade

  echo "[+] Updating user Flatpaks..."
  flatpak upgrade -y || flatpak upgrade
fi

echo "[SUCCESS] All available updates complete."
