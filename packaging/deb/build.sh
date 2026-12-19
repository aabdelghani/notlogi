#!/usr/bin/env bash
# Build logimx_<version>_<arch>.deb: agent + CLI in /usr/bin, udev rule, systemd user unit,
# the packaged Electron UI in /opt/logimx and a desktop entry.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VERSION="$(node -p "require('$ROOT/ui/package.json').version")"
ARCH="$(dpkg --print-architecture)"
OUT="$ROOT/dist"
PKG="$OUT/deb/logimx_${VERSION}_${ARCH}"

echo "== agent"
cmake -B "$ROOT/agent/build" -S "$ROOT/agent" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$ROOT/agent/build"

echo "== ui (unpacked)"
( cd "$ROOT/ui"
  [ -d node_modules ] || npm ci --no-audit --no-fund
  npx electron-builder --linux dir --publish never )
UNPACKED="$ROOT/ui/dist/linux-unpacked"
[ -x "$UNPACKED/logimx" ] || { echo "unpacked UI missing"; exit 1; }

# The archive must hold the sources as they are now: a file edited while electron-builder packed
# shifts every file after it (the header keeps the old size) and the app opens to a white window.
echo "== app.asar check"
CHK="$(mktemp -d)"
( cd "$ROOT/ui" && npx asar extract "$UNPACKED/resources/app.asar" "$CHK" )
BAD=0
while IFS= read -r -d '' f; do
  rel="${f#"$CHK"/}"
  case "$rel" in node_modules/*|package.json) continue ;; esac
  cmp -s "$f" "$ROOT/ui/$rel" || { echo "app.asar: $rel differs from ui/$rel"; BAD=1; }
done < <(find "$CHK" -type f -print0)
rm -rf "$CHK"
[ "$BAD" = 0 ] || { echo "app.asar does not match ui/; a file changed during packing, run the build again"; exit 1; }

echo "== tree"
rm -rf "$PKG"
mkdir -p "$PKG/DEBIAN" "$PKG/opt/logimx" "$PKG/usr/bin" "$PKG/usr/lib/udev/rules.d" "$PKG/usr/lib/modules-load.d" \
         "$PKG/usr/lib/systemd/user" "$PKG/usr/share/applications" \
         "$PKG/usr/share/icons/hicolor/256x256/apps" "$PKG/usr/share/doc/logimx"
cp -a "$UNPACKED/." "$PKG/opt/logimx/"
install -m755 "$ROOT/agent/build/logimx-agent" "$PKG/usr/bin/logimx-agent"
install -m755 "$ROOT/agent/build/logimxctl"   "$PKG/usr/bin/logimxctl"
install -m755 "$ROOT/packaging/uninstall.sh"  "$PKG/usr/bin/logimx-uninstall"
install -m644 "$ROOT/udev/60-logimx.rules"    "$PKG/usr/lib/udev/rules.d/60-logimx.rules"
install -m644 "$ROOT/udev/logimx-i2c.conf"    "$PKG/usr/lib/modules-load.d/logimx-i2c.conf"
sed 's|^ExecStart=.*|ExecStart=/usr/bin/logimx-agent|' "$ROOT/systemd/logimx.service" \
  > "$PKG/usr/lib/systemd/user/logimx.service"
install -m644 "$ROOT/ui/assets/icon.png" "$PKG/usr/share/icons/hicolor/256x256/apps/logimx.png"
install -m644 "$ROOT/LICENSE" "$PKG/usr/share/doc/logimx/copyright"
cat > "$PKG/usr/bin/logimx" <<'SH'
#!/bin/sh
exec /opt/logimx/logimx "$@"
SH
chmod 755 "$PKG/usr/bin/logimx"
cat > "$PKG/usr/share/applications/logimx.desktop" <<'DESK'
[Desktop Entry]
Type=Application
Name=NotLogi
Comment=Unofficial mouse & keyboard tools for Linux
Exec=logimx %U
Icon=logimx
Terminal=false
Categories=Settings;HardwareSettings;
Keywords=mouse;keyboard;MX;Bolt;
StartupWMClass=notlogi
StartupNotify=true
DESK

SIZE_KB="$(du -sk "$PKG" --exclude=DEBIAN | cut -f1)"
cat > "$PKG/DEBIAN/control" <<CTRL
Package: logimx
Version: $VERSION
Section: utils
Priority: optional
Architecture: $ARCH
Installed-Size: $SIZE_KB
Maintainer: aabdelghani <73991067+aabdelghani@users.noreply.github.com>
Homepage: https://github.com/aabdelghani/notlogi
Depends: libc6, libstdc++6, procps, libx11-6, libgtk-3-0, libnotify4, libnss3, libxss1, libxtst6, xdg-utils, libatspi2.0-0, libuuid1, libsecret-1-0, libgbm1, libasound2 | libasound2t64, udev
Recommends: xdotool, pulseaudio-utils, libfuse2 | libfuse2t64, ddcutil
Description: NotLogi, unofficial mouse and keyboard tools for Linux
 Button and key assignments, gestures, thumb wheel actions, SmartShift, DPI,
 smart backlighting, Easy-Switch and per-application profiles for the
 MX Master 3S and MX Keys S on Linux. A background agent talks HID++ to the
 devices; a desktop app configures it.
CTRL
cat > "$PKG/DEBIAN/postinst" <<'POST'
#!/bin/sh
set -e
chmod 4755 /opt/logimx/chrome-sandbox 2>/dev/null || true
# what installs made from a checkout, or the app's Install rule button, left outside home: the
# package has its own copies, and a second one only shadows the first
rm -f /etc/udev/rules.d/60-logimx.rules /usr/local/bin/logimx-agent /usr/local/bin/logimxctl /usr/local/lib/systemd/user/logimx.service 2>/dev/null || true
if command -v udevadm >/dev/null 2>&1; then
  udevadm control --reload || true
  # "change" is what logind sends at login to refresh the uaccess ACL (systemd 258+).
  # The hidraw rule matches every action except remove, so this applies it to a receiver
  # that is already plugged in.
  udevadm trigger --subsystem-match=hidraw --action=change || true
  udevadm trigger --subsystem-match=misc --action=change || true
fi
# monitor brightness: load the I2C device nodes now (kept loaded at boot by modules-load.d)
modprobe i2c_dev 2>/dev/null || true
command -v udevadm >/dev/null 2>&1 && udevadm trigger --subsystem-match=i2c-dev --action=change || true
if command -v systemctl >/dev/null 2>&1; then
  systemctl --global enable logimx.service >/dev/null 2>&1 || true
fi
# The version just replaced would keep running: its agent holding the devices and its virtual mouse
# (a click it holds stays held), its window on files that are no longer there. For every user with
# a session the window is closed, the agent is stopped, the copies a checkout install put in the
# home are removed (they shadow the package's agent and unit), the packaged service is started in
# its place and the window opened again as it was (hidden in the tray when it was started so).
STARTED=no
REOPENED=no
for rt in /run/user/*; do
  uid="${rt#/run/user/}"; [ -d "$rt/systemd" ] || continue
  user="$(id -nu "$uid" 2>/dev/null)" || continue
  home="$(getent passwd "$uid" | cut -d: -f6)"
  rm -f "$home/.local/bin/logimx-agent" "$home/.local/bin/logimxctl" "$home/.config/systemd/user/logimx.service" 2>/dev/null || true
  asuser() {
    if [ "$(id -u)" = "$uid" ]; then env XDG_RUNTIME_DIR="$rt" DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus" "$@"
    else runuser -u "$user" -- env XDG_RUNTIME_DIR="$rt" DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus" "$@"; fi
  }
  sysu() { asuser systemctl --user "$@"; }
  # the app's main processes (helpers carry --type=) and how they were started
  reopen=""
  for pid in $(pgrep -u "$uid" -f '^/opt/logimx/logimx' 2>/dev/null); do
    args="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | tail -n +2)"
    case "$args" in *--type=*) continue ;; esac
    reopen=open
    printf '%s\n' "$args" | grep -qx -- --hidden && reopen=hidden
  done
  if [ -n "$reopen" ]; then
    pkill -u "$uid" -f '^/opt/logimx/logimx' 2>/dev/null || true
    i=0; while [ $i -lt 20 ] && pgrep -u "$uid" -f '^/opt/logimx/logimx' >/dev/null 2>&1; do sleep 0.25; i=$((i+1)); done
    pkill -9 -u "$uid" -f '^/opt/logimx/logimx' 2>/dev/null || true
  fi
  sysu daemon-reload >/dev/null 2>&1 || true
  sysu stop logimx.service >/dev/null 2>&1 || true
  if pgrep -u "$uid" -x logimx-agent >/dev/null 2>&1; then
    pkill -u "$uid" -x logimx-agent 2>/dev/null || true
    i=0; while [ $i -lt 20 ] && pgrep -u "$uid" -x logimx-agent >/dev/null 2>&1; do sleep 0.25; i=$((i+1)); done
    pkill -9 -u "$uid" -x logimx-agent 2>/dev/null || true
  fi
  sysu start logimx.service >/dev/null 2>&1 && STARTED=yes || true
  if [ -n "$reopen" ]; then
    hidden=""; [ "$reopen" = hidden ] && hidden="--hidden"
    # under the user's own service manager, which knows the display; this script's session does not
    asuser systemd-run --user --collect --quiet --unit "notlogi-$(date +%s)" /opt/logimx/logimx $hidden >/dev/null 2>&1 && REOPENED=yes || true
  fi
done
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q /usr/share/applications || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
if [ "$STARTED" = yes ] && [ "$REOPENED" = yes ]; then echo "NotLogi installed; the agent is running and NotLogi was opened again."
elif [ "$STARTED" = yes ]; then echo "NotLogi installed; the agent is running."
else echo "NotLogi installed. Start the agent for this session with:  systemctl --user enable --now logimx"; fi
exit 0
POST
cat > "$PKG/DEBIAN/prerm" <<'PRERM'
#!/bin/sh
set -e
if [ "$1" = remove ] && command -v systemctl >/dev/null 2>&1; then
  systemctl --global disable logimx.service >/dev/null 2>&1 || true
fi
exit 0
PRERM
cat > "$PKG/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
# purge: the rule the app's Install rule button may have placed before the package was installed
[ "$1" = purge ] && rm -f /etc/udev/rules.d/60-logimx.rules 2>/dev/null || true
command -v udevadm >/dev/null 2>&1 && udevadm control --reload || true
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q /usr/share/applications || true
exit 0
POSTRM
chmod 755 "$PKG/DEBIAN/postinst" "$PKG/DEBIAN/prerm" "$PKG/DEBIAN/postrm"

echo "== dpkg-deb"
mkdir -p "$OUT"
DEB="$OUT/logimx_${VERSION}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "$PKG" "$DEB" >/dev/null
rm -rf "$OUT/deb"
echo "built $DEB ($(du -h "$DEB" | cut -f1))"
