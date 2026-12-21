#!/bin/bash
set -euo pipefail
export QA_ROOT=/root/model-node-qa.epmC49RQ POC=/mnt/d/code/mygit/baocode-qoder-plugin-poc/poc IT=/mnt/d/code/mygit/baocode-model-plugin-auth-integration
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*' PATH=/root/.cache/baocode-flutter-3.47.5/flutter/bin:/root/.cargo/bin:$PATH BAOCODE_TEST_NODE=$QA_ROOT/host-smoke.Y5qQCIjm/node
cd /mnt/d/code/mygit/baocode-model-plugin-credential-store
export data=$(mktemp -d "$QA_ROOT/auth-pair.XXXXXXXX")
printf 'QA %s\n' "$data"
triple=x86_64-unknown-linux-gnu
mkdir -p "$data/iroh/build/prebuilt/$triple"
cp /mnt/d/code/mygit/baocode-model-plugin-vault-check/.dart_tool/hooks_runner/shared/bao_iroh/build/*/target/$triple/release/libbao_iroh.so "$data/iroh/build/prebuilt/$triple/"
unshare --net --mount --propagation private bash -ec '
  ip link set dev lo up
  mount --bind "$IT/lib" lib
  mount --bind "$IT/test" test
  mount -t overlay overlay -o lowerdir=$data/iroh:$PWD/packages/bao_iroh packages/bao_iroh
  timeout 130s flutter test --no-pub "$@" --reporter expanded' _ "$@" >"$data/result.log" 2>&1 || status=$?
python3 -I - "$data/result.log" <<'PY'
import sys
l=open(sys.argv[1]).readlines();print(''.join(l[-4:] if l and 'All tests passed!' in l[-1] else [s for s in l if not s.startswith('00:') or '[E]' in s][:40]+l[-5:]))
PY
exit ${status:-0}
