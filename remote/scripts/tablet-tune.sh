#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Makes the home Mac's desktop easier to hit with a finger when it is shown on a
# small tablet. Adapted from tools/tablet/opd-smallscreen-tune.sh. User-level
# settings only; the previous values are saved and "reset" puts them back.
#
# Usage:
#   tablet-tune.sh status
#   tablet-tune.sh apply [--stage-manager] [--hide-dock]
#   tablet-tune.sh reset

set -euo pipefail

STATE_DIR="$HOME/Library/Application Support/remoteos"
STATE="$STATE_DIR/tablet-tune.saved"

# domain|key|type|tuned value
SETTINGS=(
    "-g|NSTableViewDefaultSizeMode|int|3"
    "com.apple.dock|tilesize|int|56"
    "com.apple.dock|magnification|bool|false"
    "-g|AppleShowScrollBars|string|Always"
    "com.apple.AppleMultitouchTrackpad|Clicking|bool|true"
    "com.apple.driver.AppleBluetoothMultitouch.trackpad|Clicking|bool|true"
)
OPT_STAGE="com.apple.WindowManager|GloballyEnabled|bool|true"
OPT_DOCK="com.apple.dock|autohide|bool|true"

read_one() { defaults read "$1" "$2" 2>/dev/null || echo "(default)"; }

show_status() {
    echo "Tablet tuning on $(scutil --get ComputerName 2>/dev/null || hostname)"
    for s in "${SETTINGS[@]}" "$OPT_STAGE" "$OPT_DOCK"; do
        IFS='|' read -r d k _ v <<<"$s"
        printf '  %-52s %-10s (tuned: %s)\n' "$d $k" "$(read_one "$d" "$k")" "$v"
    done
    if [ -f "$STATE" ]; then echo "  saved originals: $STATE"; else echo "  not applied (no saved originals)"; fi
}

save_one() {
    local d="$1" k="$2" t cur
    if cur="$(defaults read "$d" "$k" 2>/dev/null)"; then
        t="$(defaults read-type "$d" "$k" 2>/dev/null | awk '{print $NF}')"
        case "$t" in boolean) t=bool; [ "$cur" = "1" ] && cur=true || cur=false ;; integer) t=int ;; float) t=float ;; *) t=string ;; esac
        printf '%s|%s|%s|%s\n' "$d" "$k" "$t" "$cur" >>"$STATE"
    else
        printf '%s|%s|unset|\n' "$d" "$k" >>"$STATE"
    fi
}

apply_profile() {
    local list=("${SETTINGS[@]}")
    while [ $# -gt 0 ]; do
        case "$1" in
            --stage-manager) list+=("$OPT_STAGE") ;;
            --hide-dock) list+=("$OPT_DOCK") ;;
            *) echo "unknown option: $1" >&2; exit 2 ;;
        esac
        shift
    done
    mkdir -p "$STATE_DIR"
    # Keep the first saved originals, so applying twice does not lose them.
    local first=0
    [ -f "$STATE" ] || { : >"$STATE"; first=1; }
    for s in "${list[@]}"; do
        IFS='|' read -r d k t v <<<"$s"
        if [ "$first" -eq 1 ] || ! grep -q "^$d|$k|" "$STATE"; then save_one "$d" "$k"; fi
        defaults write "$d" "$k" "-$t" "$v"
    done
    killall Dock 2>/dev/null || true
    echo "Applied. Sidebar and scroll bar changes show in apps opened from now on."
    echo "Undo with: $0 reset"
}

reset_profile() {
    if [ ! -f "$STATE" ]; then echo "Nothing to reset: the profile was not applied from this account."; return; fi
    while IFS='|' read -r d k t v; do
        [ -n "$d" ] || continue
        if [ "$t" = "unset" ]; then defaults delete "$d" "$k" 2>/dev/null || true
        else defaults write "$d" "$k" "-$t" "$v"; fi
    done <"$STATE"
    rm -f "$STATE"
    killall Dock 2>/dev/null || true
    echo "Reset to the values saved before the profile was applied."
}

case "${1:-status}" in
    status) show_status ;;
    apply)  shift; apply_profile "$@" ;;
    reset)  reset_profile ;;
    *)      echo "Usage: $0 {status|apply [--stage-manager] [--hide-dock]|reset}" >&2; exit 2 ;;
esac
