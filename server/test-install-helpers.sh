#!/usr/bin/env bash
# Offline check of install.sh's address test (runs on Linux or macOS):
#   bash server/test-install-helpers.sh   -> "INSTALL HELPERS OK"
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# Pull the function out of install.sh so the real code is what gets tested.
eval "$(sed -n '/^is_tailscale_ip() {/,/^}/p' "$HERE/install.sh")"
fail=0
check() { # expected(0|1) address
  local want="$1" addr="$2" got=0
  is_tailscale_ip "$addr" || got=1
  [ "$got" = "$want" ] || { echo "FAIL: $addr expected=$want got=$got"; fail=1; }
}
check 0 100.64.0.1; check 0 100.100.50.7; check 0 100.127.255.254
check 1 100.63.255.255; check 1 100.128.0.1; check 1 100.64.0.256
check 1 100.64.example.com; check 1 100.64.0.1.evil.net; check 1 100.64.0; check 1 ""
check 1 192.168.1.5; check 1 10.0.0.1; check 1 "100.64.0.1 "
[ "$fail" = 0 ] && echo "INSTALL HELPERS OK"
exit "$fail"
