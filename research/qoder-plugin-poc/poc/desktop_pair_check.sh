#!/bin/bash
set -euo pipefail
# Sandbox set up by private_keyring.sh. Use an isolated snapshot of the two branches.
[[ "$KV" == /root/plugin-keyring-check.*/vault.* ]]
mkdir "$KV/plugins" "$KV/tests"
cp -r "$VAULT_WT/lib/models/plugins/." "$KV/plugins/"
cp -r "$VAULT_WT/test/models/plugins/." "$KV/tests/"
cp "$LOGIN_WT/lib/models/plugins/plugin_desktop_login.dart" "$KV/plugins/"
cp "$LOGIN_WT/test/models/plugins/plugin_desktop_login_test.dart" "$KV/tests/"
mount --bind "$KV/plugins" lib/models/plugins
mount --bind "$KV/tests" test/models/plugins
export BAOCODE_DATA_DIR="$KV/data" RUSTUP_HOME=/root/.rustup CARGO_HOME=/root/.cargo CARGO_NET_OFFLINE=true
ln -s /root/.rustup "$HOME/.rustup"
ln -s /root/.cargo "$HOME/.cargo"
dart analyze lib/models/plugins/plugin_{account_vault,desktop_login,credential_store}.dart test/models/plugins/plugin_{account_vault,desktop_login,credential_store}_test.dart
export TMPDIR=/tmp
triple=x86_64-unknown-linux-gnu
mkdir -p "$KV/iroh/build/prebuilt/$triple"
cp "$LOGIN_WT"/.dart_tool/hooks_runner/shared/bao_iroh/build/*/target/$triple/release/libbao_iroh.so "$KV/iroh/build/prebuilt/$triple/"
mount -t overlay overlay -o lowerdir=$KV/iroh:$PWD/packages/bao_iroh packages/bao_iroh
timeout 95s flutter test --no-pub test/models/plugins/plugin_{account_vault,desktop_login,credential_store,accounts,account_coordination}_test.dart "$QA_POC/native_login_test.dart" --reporter expanded 2>&1 | python3 -I -c 'import sys;l=sys.stdin.readlines();print("".join([s for s in l if "[E]" in s]+(l[-3:] if l and "All tests passed!" in l[-1] else l[:12]+l[-15:])))'
