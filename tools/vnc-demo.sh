#!/bin/bash
# Runs the SDL demo build on a virtual 800x480 X display and serves it to a
# browser with noVNC, for previewing the installer where no SDL window can
# open (WSL without WSLg, a headless box): open
# http://localhost:6080/vnc.html?autoconnect=1&resize=scale
#
# Needs Xvfb, x11vnc, websockify and noVNC (Fedora: xorg-x11-server-Xvfb
# x11vnc python3-websockify novnc xdpyinfo; Debian: xvfb x11vnc websockify
# novnc x11-utils). Builds `make sdl` first if needed. The demo's OC_DEMO_*
# variables pass through, for example OC_DEMO_256=1 for a 256 MB printer.
# Ctrl+C stops everything.
#   VNC_DISPLAY  virtual display number (default 98)
#   VNC_PORT     browser port (default 6080)
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DISPLAY_NUM=${VNC_DISPLAY:-98}
WEB_PORT=${VNC_PORT:-6080}
RFB_PORT=$((5900 + DISPLAY_NUM))
NOVNC=
for dir in /usr/share/novnc /usr/share/webapps/novnc /usr/local/share/novnc; do
    [ -f "$dir/vnc.html" ] && NOVNC=$dir && break
done
[ -n "$NOVNC" ] || { echo "noVNC not found (install novnc)" >&2; exit 1; }
for tool in Xvfb x11vnc websockify xdpyinfo; do
    command -v "$tool" > /dev/null || { echo "$tool not found" >&2; exit 1; }
done

cd "$ROOT"
[ -x build/sdl/opencreator-installer ] || make sdl

pids=
cleanup() { [ -z "$pids" ] || kill $pids 2> /dev/null || true; }
trap cleanup EXIT INT TERM

Xvfb ":$DISPLAY_NUM" -screen 0 800x480x24 -nolisten tcp > /tmp/oc-vnc-xvfb.log 2>&1 &
pids="$pids $!"
for _ in $(seq 1 40); do
    xdpyinfo -display ":$DISPLAY_NUM" > /dev/null 2>&1 && break
    sleep 0.25
done
xdpyinfo -display ":$DISPLAY_NUM" > /dev/null 2>&1 || { echo "Xvfb did not start" >&2; exit 1; }

# Software rendering: no GPU on a virtual display.
DISPLAY=":$DISPLAY_NUM" SDL_VIDEODRIVER=x11 SDL_RENDER_DRIVER=software \
    ./build/sdl/opencreator-installer > /tmp/oc-vnc-app.log 2>&1 &
pids="$pids $!"

# x11vnc refuses to start inside a Wayland session unless told it's X11.
env -u WAYLAND_DISPLAY XDG_SESSION_TYPE=x11 \
    x11vnc -display ":$DISPLAY_NUM" -rfbport "$RFB_PORT" -forever -shared -nopw -quiet \
    > /tmp/oc-vnc-x11vnc.log 2>&1 &
pids="$pids $!"

echo "Installer demo: http://localhost:$WEB_PORT/vnc.html?autoconnect=1&resize=scale"
websockify --web "$NOVNC" "$WEB_PORT" "localhost:$RFB_PORT"
