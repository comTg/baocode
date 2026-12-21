#!/bin/bash
# Temporary private DBus session and temporary home only. No installed files.
set -euo pipefail
export KROOT=/root/plugin-keyring-check.JColq6lC
export KV=$(mktemp -d "$KROOT/vault.XXXXXXXX")
mkdir -m 700 "$KV/home" "$KV/runtime" "$KV/control" "$KV/temp" "$KV/data"
export QA_HOME=$KV/home QA_RUNTIME=$KV/runtime
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
export PATH=/root/.cache/baocode-flutter-3.47.5/flutter/bin:/root/.cargo/bin:/usr/bin:/usr/sbin:/bin
export QA_POC=/mnt/d/code/mygit/baocode-qoder-plugin-poc/poc
export VAULT_WT=/mnt/d/code/mygit/baocode-model-plugin-vault-check
export LOGIN_WT=/mnt/d/code/mygit/baocode-model-plugin-desktop-login
cd /mnt/d/code/mygit/baocode-model-plugin-credential-store
unset DBUS_SESSION_BUS_ADDRESS DBUS_STARTER_ADDRESS DBUS_STARTER_BUS_TYPE GNOME_KEYRING_CONTROL SSH_AUTH_SOCK DISPLAY WAYLAND_DISPLAY XAUTHORITY
unshare --net --mount --propagation private bash -ec '
  ip link set dev lo up
  mount -t overlay overlay -o lowerdir=$KROOT/libsecret-tools-files/usr/bin:$KROOT/gnome-keyring-files/usr/bin:/usr/bin /usr/bin
  libs=/usr/lib/x86_64-linux-gnu
  mount -t overlay overlay -o lowerdir=$KROOT/libsecret-1-0-files$libs:$KROOT/libgck-1-0-files$libs:$KROOT/libgcr-base-3-1-files$libs:$libs $libs
  export XDG_RUNTIME_DIR="$QA_RUNTIME" TMPDIR="$KV/temp" PUB_CACHE=/root/.pub-cache HOME="$QA_HOME" XDG_DATA_HOME="$QA_HOME/.local/share" XDG_CONFIG_HOME="$QA_HOME/.config" XDG_CACHE_HOME="$QA_HOME/.cache"
  exec dbus-run-session -- bash "$QA_POC/keyring_inner.sh" "$@"
' _ "$@"
