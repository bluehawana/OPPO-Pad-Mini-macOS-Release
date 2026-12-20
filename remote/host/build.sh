#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Builds remoteos-host and its screen capture helper into this folder.
set -euo pipefail
cd "$(dirname "$0")"
swiftc -O -swift-version 5 -import-objc-header capture/CGVirtualDisplay.h capture/main.swift -o remoteos-capture 2>&1 | grep -E "error" || true
[ -x remoteos-capture ] || { echo "capture helper failed to build" >&2; exit 1; }
go build -o remoteos-host .
echo "built: $(pwd)/remoteos-host and remoteos-capture"
