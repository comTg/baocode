#!/bin/bash
set -euo pipefail
[[ "$DBUS_SESSION_BUS_ADDRESS" == unix:* && "$HOME" == "$KV/home" && "$KV" == /root/plugin-keyring-check.*/vault.* ]]
# Run a private keyring without disk persistence beyond this test's directory.
export GNOME_KEYRING_CONTROL="$KV/control"
gnome-keyring-daemon --foreground --components=secrets --control-directory="$KV/control" --unlock < <(printf 'fixture-temp-only') >"$KV/keyring-log" 2>&1 &
keeper=$!
trap 'kill "$keeper" 2>/dev/null || :; wait "$keeper" 2>/dev/null || :' EXIT
for ((i=0; i<100; i++)); do
  if [ -S "$KV/control/control" ]; then break; fi
  if ! kill -0 "$keeper"; then exit 1; fi
  python3 -I -c 'import time;time.sleep(.025)'
done
[[ -S "$KV/control/control" ]]
kill -0 "$keeper"
printf 'fixture-test' | timeout 8s secret-tool store --label=fixture test-key local-qa
[[ $(timeout 8s secret-tool lookup test-key local-qa) == fixture-test ]]
timeout 8s secret-tool clear test-key local-qa
printf 'Isolated Secret Service write/read/delete passed\n'
if (($#)); then "$@"; fi
