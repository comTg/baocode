#!/bin/bash
set -euo pipefail
[[ "$KV" == /root/plugin-keyring-check.*/vault.* ]]
export IT=/mnt/d/code/mygit/baocode-model-plugin-auth-integration QA_ROOT=/root/model-node-qa.epmC49RQ
export BAOCODE_DATA_DIR="$KV/data" BAOCODE_TEST_NODE=$QA_ROOT/host-smoke.Y5qQCIjm/node TMPDIR=/tmp
mount --bind "$IT/lib" lib
mount --bind "$IT/test" test
triple=x86_64-unknown-linux-gnu
mkdir -p "$KV/iroh/build/prebuilt/$triple"
cp "$VAULT_WT"/.dart_tool/hooks_runner/shared/bao_iroh/build/*/target/$triple/release/libbao_iroh.so "$KV/iroh/build/prebuilt/$triple/"
mount -t overlay overlay -o lowerdir=$KV/iroh:$PWD/packages/bao_iroh packages/bao_iroh
dart analyze lib/models/plugins/plugin_{desktop_login,accounts,account_vault,credential_store,offline_channel,preview_session}.dart test/models/plugins/plugin_{desktop_login,pat_record,account_vault,offline_channel,offline_adapter,preview_session}_test.dart
timeout 160s flutter test --no-pub test/models/plugins/plugin_{account_vault,desktop_login,credential_store,accounts,account_coordination,pat_record,offline_adapter,offline_channel,preview_session}_test.dart "$QA_POC/dual_native_login_test.dart" "$QA_POC/account_to_agent_test.dart" "$QA_POC/adapter_qa_test.dart" --reporter expanded >"$KV/test.log" 2>&1 || status=$?
python3 -I - "$KV/test.log" <<'PY'
import sys
l=open(sys.argv[1]).readlines();print(''.join([s for s in l if '[E]' in s]+(l[-4:] if l and 'All tests passed!' in l[-1] else [s for s in l if not s.startswith('00:')][:30]+l[-4:])))
PY
exit ${status:-0}
