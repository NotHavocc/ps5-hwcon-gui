#!/usr/bin/env bash

set -euo pipefail

APP_NAME="ps5-hwcon-gui"
PREFIX="/opt/ps5-hwcon-gui"
BIN_LINK="/usr/local/bin/ps5-hwcon-gui"
DESKTOP_FILE="/usr/local/share/applications/ps5-hwcon-gui.desktop"
AUTOSTART_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/ps5-hwcon-gui.desktop"
LEGACY_UNIT="/etc/systemd/system/ps5-hwcon.service"
SETTINGS_DIR="/var/lib/ps5-hwcon"
SUDOERS_FILE="/etc/sudoers.d/$APP_NAME"
PASSWORDLESS_MARKER="$PREFIX/passwordless"
MIN_PYTHON="3.9"
REPO="NotHavocc/ps5-hwcon-gui"
REF="main"

SRC_DIR=""
SCRIPT_PATH="${BASH_SOURCE[0]:-}"
if [ -n "$SCRIPT_PATH" ] && [ -f "$(dirname -- "$SCRIPT_PATH")/pyproject.toml" ]; then
  SRC_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
fi

FORCE=0
UNINSTALL=0
PASSWORDLESS=""

usage() {
  cat <<EOF
Usage: $0 [options]

  --passwordless Open the app without asking for a password (adds a sudoers rule for
                 your user that only covers this app; kept when you rerun the installer)
  --no-passwordless
                 Remove that rule and ask for a password again
  --force       Install even if the PS5 kernel interfaces are missing
  --uninstall    Remove the app (your settings in $SETTINGS_DIR are kept)
  --ref NAME     Branch or tag to download when not run from a copy of the repo
                 (default: $REF)
  -h, --help     Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --passwordless) PASSWORDLESS=1; shift ;;
    --no-passwordless) PASSWORDLESS=0; shift ;;
    --force) FORCE=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --ref)
      [ $# -ge 2 ] || { echo "--ref needs a branch or tag name" >&2; exit 2; }
      REF="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -t 1 ]; then
  BOLD=$'\e[1m'; RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; RESET=$'\e[0m'
else
  BOLD=""; RED=""; GREEN=""; YELLOW=""; RESET=""
fi
step() { printf '%s==>%s %s\n' "$BOLD" "$RESET" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s  !%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { printf '%s  ✗ %s%s\n' "$RED" "$*" "$RESET" >&2; exit 1; }

[ "$(uname -s)" = "Linux" ] || die "This installer is for Linux (the PS5). On other systems see the README."
if [ "$(id -u)" -eq 0 ]; then
  die "Run this as your normal user, not root. It asks for sudo when it needs it."
fi
command -v sudo >/dev/null || die "sudo is required"
remove_legacy_unit() {
  [ -f "$LEGACY_UNIT" ] || return 0
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    sudo systemctl disable --now "$(basename -- "$LEGACY_UNIT")" >/dev/null 2>&1 || true
  fi
  sudo rm -f -- "$LEGACY_UNIT"
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    sudo systemctl daemon-reload
  fi
}

if [ "$UNINSTALL" -eq 1 ]; then
  step "Removing PS5 Hardware Control"
  remove_legacy_unit
  sudo rm -rf -- "$PREFIX"
  sudo rm -f -- "$BIN_LINK" "$DESKTOP_FILE" "$SUDOERS_FILE"
  rm -f -- "$AUTOSTART_FILE"
  ok "App removed (settings in $SETTINGS_DIR are kept)"
  exit 0
fi

if [ -z "$SRC_DIR" ]; then
  step "Downloading $REPO ($REF)"
  command -v curl >/dev/null || die "curl is required"
  command -v tar >/dev/null || die "tar is required"
  DOWNLOAD_DIR="$(mktemp -d)"
  trap 'rm -rf -- "$DOWNLOAD_DIR"' EXIT
  if ! curl -fsSL "https://github.com/$REPO/archive/$REF.tar.gz" \
    | tar -xzf - -C "$DOWNLOAD_DIR" --strip-components=1; then
    die "Downloading https://github.com/$REPO/archive/$REF.tar.gz failed"
  fi
  SRC_DIR="$DOWNLOAD_DIR"
  ok "Downloaded"
fi

for file in pyproject.toml ps5hwcon/__main__.py ps5hwcon/icon.png; do
  [ -f "$SRC_DIR/$file" ] || die "$file is missing from $SRC_DIR. Is this the right repository?"
done

step "Checking Python"
PYTHON="$(command -v python3 || true)"
[ -n "$PYTHON" ] || die "python3 is not installed. Install it with your package manager, then rerun this script."
if ! "$PYTHON" -c "import sys; sys.exit(sys.version_info < tuple(map(int, '$MIN_PYTHON'.split('.'))))"; then
  die "Python $MIN_PYTHON or newer is needed, found $("$PYTHON" -V 2>&1)"
fi
if ! "$PYTHON" -c "import venv, ensurepip" 2>/dev/null; then
  hint="Install the Python venv module"
  command -v apt-get >/dev/null && hint="$hint: sudo apt install python3-venv"
  command -v pacman >/dev/null && hint="$hint (it is part of the python package on Arch)"
  die "$hint, then rerun this script."
fi
ok "$("$PYTHON" -V 2>&1) at $PYTHON"

step "Checking PS5 kernel interfaces"
missing=0
find_fan_hwmon() {
  local name_file
  for name_file in /sys/class/hwmon/hwmon*/name; do
    if [ "$(cat "$name_file" 2>/dev/null)" = "ps5_fan" ]; then
      dirname "$name_file"
      return 0
    fi
  done
  return 1
}
FAN_TARGET="/sys/bus/platform/devices/ps5-fan/target_temp"
if fan_hwmon="$(find_fan_hwmon)"; then
  ok "$fan_hwmon (ps5_fan, fan curves available)"
elif [ -e "$FAN_TARGET" ]; then
  ok "$FAN_TARGET (no ps5_fan hwmon driver, so no fan curves)"
else
  warn "missing: ps5_fan hwmon device or $FAN_TARGET"
  missing=1
fi
for path in /sys/class/misc/ps5_buzzer/beep /sys/devices/system/cpu/cpufreq; do
  if [ -e "$path" ]; then ok "$path"; else warn "missing: $path"; missing=1; fi
done
GPU_DEVFREQ="/sys/class/devfreq/ps5-gpufreq"
if [ -e "$GPU_DEVFREQ" ]; then
  ok "$GPU_DEVFREQ"
else
  warn "no $GPU_DEVFREQ, so the GPU tab won't be able to change governors or clocks (optional)"
fi
led_nodes=(/sys/class/leds/ps5:*)
if [ -e "${led_nodes[0]}" ]; then ok "/sys/class/leds/ps5:*"; else warn "missing: /sys/class/leds/ps5:*"; missing=1; fi
if [ "$missing" -eq 1 ]; then
  if [ "$FORCE" -eq 1 ]; then
    warn "Continuing because of --force. Missing parts won't work until the ps5-linux-patches kernel is running."
  else
    die "Some interfaces are missing (uname -r: $(uname -r)). Boot the ps5-linux-patches kernel first, or pass --force."
  fi
fi

remove_legacy_unit

step "Copying the app to $PREFIX"
sudo mkdir -p "$PREFIX"
SRC_PARTS=(pyproject.toml README.md LICENSE ps5hwcon)
[ -d "$SRC_DIR/packaging" ] && SRC_PARTS+=(packaging)
sudo rm -rf -- "$PREFIX/src.new"
sudo mkdir -p "$PREFIX/src.new"
if ! (cd "$SRC_DIR" && tar -cf - --exclude='__pycache__' --exclude='*.egg-info' \
  "${SRC_PARTS[@]}") | sudo tar -xf - -C "$PREFIX/src.new"; then
  sudo rm -rf -- "$PREFIX/src.new"
  die "Couldn't copy the app to $PREFIX/src"
fi
sudo rm -rf -- "$PREFIX/src"
sudo mv -- "$PREFIX/src.new" "$PREFIX/src"
ok "Source copied"

step "Installing PyQt6 into a private environment (this downloads about 100 MB)"
if [ ! -x "$PREFIX/.venv/bin/python" ]; then
  sudo "$PYTHON" -m venv "$PREFIX/.venv"
fi
sudo "$PREFIX/.venv/bin/python" -m pip install --quiet --disable-pip-version-check --upgrade "$PREFIX/src"
ok "Installed into $PREFIX/.venv"

step "Checking that Qt starts"
if ! qt_error="$(sudo env QT_QPA_PLATFORM=offscreen "$PREFIX/.venv/bin/python" -c \
  "from PyQt6.QtWidgets import QApplication; QApplication([])" 2>&1)"; then
  printf '%s\n' "$qt_error" >&2
  die "Qt could not start. A system graphics library is probably missing (see the error above)."
fi
ok "Qt works"
has_xcb_cursor() { ldconfig -p 2>/dev/null | grep 'libxcb-cursor\.so\.0' >/dev/null; }
PATH="$PATH:/sbin:/usr/sbin"
if command -v ldconfig >/dev/null && ! has_xcb_cursor; then
  step "Installing libxcb-cursor (Qt needs it in X11 sessions)"
  if command -v apt-get >/dev/null; then
    sudo apt-get install -y libxcb-cursor0 || true
  elif command -v dnf >/dev/null; then
    sudo dnf install -y xcb-util-cursor || true
  elif command -v pacman >/dev/null; then
    sudo pacman -S --needed --noconfirm xcb-util-cursor || true
  fi
  if has_xcb_cursor; then
    ok "libxcb-cursor installed"
  else
    warn "libxcb-cursor is still missing. The window won't open in X11 sessions until you install it" \
      "(Debian/Ubuntu: libxcb-cursor0, Fedora/Arch: xcb-util-cursor)."
  fi
fi

step "Adding the launcher and menu entry"
sudo mkdir -p "$(dirname "$BIN_LINK")" "$(dirname "$DESKTOP_FILE")"
sudo tee "$BIN_LINK" >/dev/null <<EOF
#!/bin/sh
APP="$PREFIX/.venv/bin/$APP_NAME"
if [ "\$(id -u)" -eq 0 ]; then
  exec "\$APP" "\$@"
fi
if [ -e "$PASSWORDLESS_MARKER" ] && sudo -n -l "\$APP" "\$@" >/dev/null 2>&1; then
  export XAUTHORITY="\${XAUTHORITY:-\$HOME/.Xauthority}"
  exec sudo -n "\$APP" "\$@"
fi
if [ -t 0 ] && command -v sudo >/dev/null; then
  exec sudo -E "\$APP" "\$@"
fi
exec pkexec env DISPLAY="\$DISPLAY" WAYLAND_DISPLAY="\$WAYLAND_DISPLAY" \\
  XAUTHORITY="\${XAUTHORITY:-\$HOME/.Xauthority}" XDG_RUNTIME_DIR="\$XDG_RUNTIME_DIR" \\
  XDG_SESSION_TYPE="\$XDG_SESSION_TYPE" XDG_CURRENT_DESKTOP="\$XDG_CURRENT_DESKTOP" \\
  DBUS_SESSION_BUS_ADDRESS="\$DBUS_SESSION_BUS_ADDRESS" "\$APP" "\$@"
EOF
sudo chmod 755 "$BIN_LINK"
sudo tee "$DESKTOP_FILE" >/dev/null <<EOF
[Desktop Entry]
Type=Application
Name=PS5 Hardware Control
Comment=Fan, CPU/GPU clocks and LED control for PS5 Linux
Exec=$BIN_LINK
Icon=$PREFIX/src/ps5hwcon/icon.png
Terminal=false
Categories=System;Settings;HardwareSettings;
EOF
ok "Run it with: $BIN_LINK  (or PS5 Hardware Control in the app menu)"

if [ -z "$PASSWORDLESS" ]; then
  if [ -e "$PASSWORDLESS_MARKER" ]; then PASSWORDLESS=1; else PASSWORDLESS=0; fi
fi
if [ "$PASSWORDLESS" -eq 1 ]; then
  step "Allowing the app to open without a password"
  APP_PATH="$PREFIX/.venv/bin/$APP_NAME"
  sudoers_tmp="$(mktemp)"
  cat >"$sudoers_tmp" <<EOF
# Written by the ps5-hwcon-gui installer. Remove it with: install.sh --no-passwordless
Cmnd_Alias PS5HWCON = $APP_PATH "", $APP_PATH --tray
Defaults!PS5HWCON always_set_home, !requiretty
Defaults!PS5HWCON env_keep += "DISPLAY WAYLAND_DISPLAY XAUTHORITY XDG_RUNTIME_DIR XDG_SESSION_TYPE XDG_CURRENT_DESKTOP DBUS_SESSION_BUS_ADDRESS"
$(id -un) ALL=(root) NOPASSWD: PS5HWCON
EOF
  if ! sudo visudo -cf "$sudoers_tmp" >/dev/null; then
    rm -f -- "$sudoers_tmp"
    die "The sudoers rule failed validation, so it wasn't installed"
  fi
  sudo install -m 440 -o root -g root "$sudoers_tmp" "$SUDOERS_FILE"
  rm -f -- "$sudoers_tmp"
  sudo touch "$PASSWORDLESS_MARKER"
  ok "$(id -un) can open the app without a password ($SUDOERS_FILE)"
else
  sudo rm -f -- "$SUDOERS_FILE" "$PASSWORDLESS_MARKER"
fi

printf '\n%sDone.%s Start PS5 Hardware Control from the app menu, or run %s\n' "$BOLD" "$RESET" "$BIN_LINK"
