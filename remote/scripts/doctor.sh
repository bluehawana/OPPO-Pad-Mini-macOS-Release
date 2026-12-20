#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Read-only readiness check for a home Mac that a tablet will reach over Tailscale.
# Changes nothing. Run it on the Mac mini / MacBook Pro that stays at home.
#
# Usage: bash remote/scripts/doctor.sh

set -u

PASS=0; WARN=0; FAIL=0
ok()   { printf '  \033[32mOK\033[0m    %s\n' "$1"; PASS=$((PASS+1)); }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; [ -n "${2:-}" ] && printf '        fix: %s\n' "$2"; WARN=$((WARN+1)); }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; [ -n "${2:-}" ] && printf '        fix: %s\n' "$2"; FAIL=$((FAIL+1)); }
section() { printf '\n%s\n' "$1"; }

port_open() { nc -z -G 1 127.0.0.1 "$1" >/dev/null 2>&1; }

find_rex() {
    if command -v rex >/dev/null 2>&1; then command -v rex; return; fi
    local p="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
    [ -x "$p" ] && echo "$p"
}

find_tailscale() {
    if command -v tailscale >/dev/null 2>&1; then command -v tailscale; return; fi
    local p="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    [ -x "$p" ] && echo "$p"
}

section "Machine"
MODEL="$(sysctl -n hw.model 2>/dev/null)"
echo "  $(sw_vers -productName) $(sw_vers -productVersion), $MODEL, $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
IS_LAPTOP=0
if pmset -g batt 2>/dev/null | grep -q InternalBattery; then IS_LAPTOP=1; fi

section "Tailscale (the private network between tablet and Mac)"
TS="$(find_tailscale)"
if [ -z "$TS" ]; then
    fail "Tailscale is not installed" "install it from the Mac App Store or 'brew install --cask tailscale'"
else
    STATE="$("$TS" status --json 2>/dev/null | /usr/bin/python3 -I -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("down||0"); raise SystemExit
s=d.get("Self") or {}
peers=[p for p in (d.get("Peer") or {}).values() if p.get("OS") in ("iOS","android")]
print("%s|%s|%d" % (d.get("BackendState","down"), (s.get("DNSName") or "").rstrip("."), len(peers)))' 2>/dev/null)"
    BACKEND="${STATE%%|*}"; REST="${STATE#*|}"; DNS="${REST%%|*}"; TABLETS="${REST##*|}"
    if [ "$BACKEND" = "Running" ]; then
        ok "Tailscale is connected as ${DNS:-this Mac}"
        if [ "${TABLETS:-0}" -gt 0 ] 2>/dev/null; then
            ok "$TABLETS iOS/Android device(s) are in the same tailnet"
        else
            warn "No iPad or Android device is in this tailnet yet" "install Tailscale on the tablet and sign in with the same account"
        fi
    else
        fail "Tailscale is installed but not connected (state: ${BACKEND:-stopped})" "open Tailscale.app and connect, then turn on 'Launch at login'"
    fi
fi

section "Rex (terminal sessions that keep running at home)"
REX="$(find_rex)"
if [ -z "$REX" ]; then
    fail "Rex is not installed" "install Rex.app from Superlogical"
else
    RS="$("$REX" --autostart=false server status 2>/dev/null)"
    if [ -z "$RS" ]; then
        fail "The Rex server is not running" "rex server start"
    else
        ok "Rex server is running ($(echo "$RS" | awk -F': ' '/^version/{print $2}'))"
        TSLINE="$(echo "$RS" | awk -F': ' '/^tailscale/{print $2}')"
        case "$TSLINE" in
            ""|disabled*) fail "Rex is not served over the tailnet, so the tablet cannot reach it" "rex server tailscale on   (then: rex server tailscale pair)" ;;
            *"needs login"*) fail "Rex's tailnet device is waiting for sign-in" "open the link from: rex server tailscale login" ;;
            starting*) warn "Rex's tailnet device is still starting" "run this check again in a few seconds" ;;
            *) ok "Rex is served over the tailnet ($TSLINE)" ;;
        esac
        SESS="$(echo "$RS" | awk -F': ' '/^sessions/{print $2}')"
        echo "        sessions alive: ${SESS:-0}"
    fi
fi

section "Full desktop (screen sharing, for apps that are not a terminal)"
YOSEI="$(ls -d /Applications/*[Yy]osei* "$HOME"/Applications/*[Yy]osei* 2>/dev/null | head -1)"
if [ -n "$YOSEI" ]; then
    if pgrep -if yosei >/dev/null 2>&1; then ok "Yosei host is installed and running ($YOSEI)"
    else warn "Yosei host is installed but not running ($YOSEI)" "open it and enable launch at login"; fi
else
    warn "No Yosei host app found on this Mac" "install Yosei for Mac from https://yosei.app/get"
fi
if port_open 5900; then ok "macOS Screen Sharing is on (fallback path, port 5900)"
else warn "macOS Screen Sharing is off (useful as a fallback)" "System Settings > General > Sharing > Screen Sharing"; fi
if port_open 22; then ok "Remote Login (SSH) is on (rescue path)"
else warn "Remote Login (SSH) is off, so there is no rescue path if the desktop app hangs" "System Settings > General > Sharing > Remote Login"; fi

section "Staying reachable"
AC_SLEEP="$(pmset -g custom 2>/dev/null | awk '/AC Power:/{f=1;next} /Battery Power:/{f=0} f&&$1=="sleep"{print $2}')"
[ -z "$AC_SLEEP" ] && AC_SLEEP="$(pmset -g 2>/dev/null | awk '$1=="sleep"{print $2}')"
if [ "$AC_SLEEP" = "0" ]; then ok "The Mac never sleeps on power"
else fail "The Mac sleeps after ${AC_SLEEP:-?} min on power; a sleeping Mac drops off the tailnet" "sudo pmset -c sleep 0"; fi
if [ "$(pmset -g 2>/dev/null | awk '$1=="tcpkeepalive"{print $2}')" = "1" ]; then ok "TCP keepalive is on"; else warn "TCP keepalive is off" "sudo pmset -a tcpkeepalive 1"; fi
if [ "$IS_LAPTOP" -eq 1 ]; then
    warn "This is a laptop: closing the lid sleeps it unless an external display and power are attached" "leave the lid open, or use the Mac mini as the always-on host"
else
    if [ "$(pmset -g 2>/dev/null | awk '$1=="autorestart"{print $2}')" = "1" ]; then ok "Restarts by itself after a power cut"
    else warn "Will not restart by itself after a power cut" "sudo pmset -a autorestart 1"; fi
    DISPLAYS="$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c 'Resolution:')"
    if [ "${DISPLAYS:-0}" -eq 0 ]; then warn "No display attached: macOS renders a low-resolution fallback screen" "use the remote app's virtual display, or an HDMI dummy plug"; fi
fi
if fdesetup status 2>/dev/null | grep -q "FileVault is On"; then
    warn "FileVault is on: after a reboot the Mac waits at the unlock screen before Tailscale, Rex and Yosei start" "after a restart someone must unlock it once (SSH pre-boot unlock works on macOS 26+ with Remote Login on and a wired network)"
fi

printf '\nResult: %d ok, %d warnings, %d failures\n' "$PASS" "$WARN" "$FAIL"
[ "$FAIL" -eq 0 ]
