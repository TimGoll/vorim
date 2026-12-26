#!/usr/bin/env bash
# Rebuild and flash all Klipper MCUs after a Klipper update.
# Profiles (create once with: make menuconfig KCONFIG_CONFIG=<file>):
#   config.octopus  BTT Octopus (STM32F446, 32KiB bootloader, 12 MHz, USB)
#   config.ebb      EBB SB2209 USB (RP2040, no bootloader, USBSERIAL)
#   config.rpi      Raspberry Pi as secondary MCU (Linux process)
# Usage: ./update_mcus.sh            -> Klipper boards only
#        ./update_mcus.sh --carto    -> also run the Cartographer updater
set -euo pipefail

KLIPPER=~/klipper
OCTOPUS=/dev/serial/by-id/usb-Klipper_stm32f446xx_22004D001750344D30353320-if00
EBB=/dev/serial/by-id/usb-Klipper_rp2040_50445061202A941C-if00
RP2040_BOOT=2e8a:0003      # USB ID of the RP2040 in bootloader (BOOTSEL) mode

# Always start Klipper again, even if something fails along the way
trap 'echo "Starting Klipper again ..."; sudo systemctl start klipper' EXIT

build() {   # $1 = profile
  make clean KCONFIG_CONFIG="$1"
  make -j"$(nproc)" KCONFIG_CONFIG="$1"
}

rp2040_in_bootloader() { lsusb | grep -qi "$RP2040_BOOT"; }

wait_for() {   # $1 = description, $2 = test command, $3 = timeout in s
  for _ in $(seq 1 "$3"); do
    if eval "$2"; then return 0; fi
    sleep 1
  done
  echo "Timeout waiting for $1"
  return 1
}

flash_stm32() {   # $1 = profile, $2 = serial device
  echo "=== $1 -> $2 ==="
  [ -e "$2" ] || { echo "Device $2 not found"; return 1; }
  build "$1"
  make flash KCONFIG_CONFIG="$1" FLASH_DEVICE="$2"
  sleep 3
}

flash_rp2040() {   # $1 = profile, $2 = serial device
  echo "=== $1 -> $2 ==="
  build "$1"

  if [ -e "$2" ]; then
    # Normal path: Klipper reboots the RP2040 into its bootloader and flashes it.
    # Behind the EBB's USB hub the device path can change during that reboot,
    # so a failure here is not fatal - fall back to the bootloader ID below.
    if make flash KCONFIG_CONFIG="$1" FLASH_DEVICE="$2"; then
      wait_for "$2" "[ -e '$2' ]" 15
      return 0
    fi
    echo "Serial flash failed - trying the bootloader ID $RP2040_BOOT ..."
  fi

  wait_for "RP2040 bootloader" rp2040_in_bootloader 10 || {
    echo "RP2040 is neither on $2 nor in bootloader mode."
    echo "Hold BOOT, press RESET on the EBB and run the script again."
    return 1
  }
  make flash KCONFIG_CONFIG="$1" FLASH_DEVICE="$RP2040_BOOT"
  wait_for "$2" "[ -e '$2' ]" 15
}

sudo systemctl stop klipper
cd "$KLIPPER"

flash_rp2040 config.ebb "$EBB"
flash_stm32 config.octopus "$OCTOPUS"


echo "Klipper boards flashed - starting Klipper ..."
sudo systemctl start klipper

if [[ "${1:-}" == "--carto" ]]; then
  # The Cartographer updater asks Klipper (via Moonraker) for the probe type,
  # so Klipper has to be running and ready before it is started.
  echo "=== Cartographer: waiting for Klipper to be ready ==="
  klipper_ready() {
    curl -s http://localhost:7125/printer/info \
      | python3 -c 'import sys,json; sys.exit(0 if json.load(sys.stdin)["result"]["state"]=="ready" else 1)' \
      2>/dev/null
  }
  wait_for "Klipper ready" klipper_ready 60 || {
    echo "Klipper is not ready - check Mainsail, then run ./fw_update.sh manually."
    exit 1
  }
  cd ~/cartographer_firmware
  ./fw_update.sh
fi

echo "Done. Run FIRMWARE_RESTART and check the MCU versions in Mainsail."

