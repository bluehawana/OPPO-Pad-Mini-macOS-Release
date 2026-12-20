#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Prepares a home Mac to be reached from a tablet over Tailscale. Every step
# says what it will change and asks first. Run doctor.sh before and after.
#
# Usage: bash remote/scripts/setup-host.sh [--hostname NAME]
#   --hostname NAME   tailnet name for this Mac's Rex server (default: rex-<computer name>)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL="com.remoteos.rex-tailnet"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
KEEPER="$HOME/Library/Application Support/remoteos/rex-tailnet-keeper.sh"

NODE_NAME=""
while [ $# -gt 0 ]; do
    case "$1" in
        --hostname) NODE_NAME="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
if [ -z "$NODE_NAME" ]; then
    NODE_NAME="rex-$(scutil --get LocalHostName 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-' | sed -e 's/--*/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-40)"
fi

ask() { printf '\n%s [y/N] ' "$1"; read -r a </dev/tty; [ "$a" = "y" ] || [ "$a" = "Y" ]; }

REX="$(command -v rex || true)"
[ -n "$REX" ] || REX="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
[ -x "$REX" ] || { echo "Rex is not installed; install Rex.app first." >&2; exit 1; }

rex_ts_state() { "$REX" server status 2>/dev/null | awk -F': ' '/^tailscale/{print $2}'; }

echo "Step 1 of 4: serve Rex over your tailnet"
echo "  Rex joins the tailnet as its own device named '$NODE_NAME'. Only the tailnet"
echo "  account that owns that device may connect. Nothing is opened to the internet."
case "$(rex_ts_state)" in
    ""|disabled*)
        if ask "Turn it on now?"; then
            "$REX" server tailscale on --hostname "$NODE_NAME" || true
            echo "  If this is the first time, sign the device in with the link below:"
            "$REX" server tailscale login || true
            echo "  Open the link, approve the device, then press Return."
            read -r _ </dev/tty
        fi ;;
    *) echo "  already on: $(rex_ts_state)" ;;
esac
case "$(rex_ts_state)" in
    ""|disabled*) echo "  Rex is still not on the tailnet; later steps that need it are skipped." ;;
    *)
        echo "  Scan this with the Rex app on the tablet (same tailnet) to add this Mac:"
        "$REX" server tailscale pair || echo "  (address not ready yet; run: rex server tailscale pair)" ;;
esac

echo
echo "Step 2 of 4: keep it on after restarts"
echo "  'rex server tailscale on' lasts only until the Rex server stops, and"
echo "  'rex server install' does not support macOS yet. This adds a login item"
echo "  ($PLIST) that turns it back on at login and every 5 minutes."
if [ -f "$PLIST" ]; then
    echo "  already installed"
elif ask "Install the login item?"; then
    mkdir -p "$(dirname "$KEEPER")" "$(dirname "$PLIST")"
    cat >"$KEEPER" <<EOF
#!/bin/bash
# Written by remote/scripts/setup-host.sh. To remove it:
# launchctl bootout gui/\$(id -u)/$LABEL && rm "$PLIST" "$KEEPER"
REX="$REX"
[ -x "\$REX" ] || exit 0
case "\$("\$REX" server status 2>/dev/null | awk -F': ' '/^tailscale/{print \$2}')" in
    ""|disabled*) "\$REX" server tailscale on --hostname "$NODE_NAME" ;;
esac
EOF
    chmod 755 "$KEEPER"
    cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>$KEEPER</string></array>
    <key>RunAtLoad</key><true/>
    <key>StartInterval</key><integer>300</integer>
    <key>StandardOutPath</key><string>/tmp/$LABEL.log</string>
    <key>StandardErrorPath</key><string>/tmp/$LABEL.log</string>
</dict>
</plist>
EOF
    launchctl bootstrap "gui/$(id -u)" "$PLIST"
    echo "  installed"
fi

echo
echo "Step 3 of 4: stay awake on power"
AC_SLEEP="$(pmset -g custom 2>/dev/null | awk '/AC Power:/{f=1;next} /Battery Power:/{f=0} f&&$1=="sleep"{print $2}')"
if [ "$AC_SLEEP" = "0" ]; then
    echo "  already set: the Mac does not sleep on power"
else
    echo "  The Mac sleeps after ${AC_SLEEP:-?} min on power, and a sleeping Mac cannot be reached."
    echo "  This runs: sudo pmset -c sleep 0 && sudo pmset -c tcpkeepalive 1"
    echo "  (the display still turns off by itself; battery behaviour is unchanged)"
    if ask "Change it? You will be asked for your password."; then
        sudo pmset -c sleep 0 && sudo pmset -c tcpkeepalive 1 && echo "  done"
    fi
fi
if pmset -g batt 2>/dev/null | grep -q InternalBattery; then
    echo "  Laptop: keep the lid open, or closed with power and an external display."
fi

echo
echo "Step 4 of 4: desktop sharing"
echo "  Turn on Screen Sharing (fallback desktop) and Remote Login (rescue shell),"
echo "  each limited to your own account. They are reachable only from your home"
echo "  network and the tailnet, as long as the router forwards no ports to this Mac."
if ask "Open the Sharing settings now?"; then
    /usr/bin/open "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
fi

echo
echo "Finished. Result of the readiness check:"
bash "$HERE/doctor.sh" || true
