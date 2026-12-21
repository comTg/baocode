#!/bin/bash
set -euo pipefail
export QA_ROOT=/root/model-node-qa.epmC49RQ A=/mnt/d/code/mygit/baocode-model-plugin-preview-session B=/mnt/d/code/mygit/baocode-model-plugin-agent-approval
export POC=/mnt/d/code/mygit/baocode-qoder-plugin-poc/poc
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*' PATH=/root/.cache/baocode-flutter-3.47.5/flutter/bin:$PATH BAOCODE_TEST_NODE=$QA_ROOT/host-smoke.Y5qQCIjm/node
cd /mnt/d/code/mygit/baocode-model-plugin-credential-store
unshare --mount --net --propagation private bash -ec '
ip link set dev lo up
mount --bind "$A/lib" lib
mount --bind "$A/test" test
mount --bind "$B/test/chat" test/chat
mount -t overlay overlay -o lowerdir=$QA_ROOT/isolation.dVYbUot2/usr/bin:/usr/bin /usr/bin
cmp "$QA_ROOT/isolation.dVYbUot2/usr/bin/bwrap" /usr/bin/bwrap
dart analyze lib/models/plugins/plugin_preview{,_session}.dart test/models/plugins/plugin_preview_session_test.dart test/chat/plugin_preview_approval_test.dart
timeout 160s flutter test --no-pub "$POC/account_to_agent_test.dart" "$@" --reporter expanded' _ "$@" 2>&1 | python3 -I -c 'import sys;l=sys.stdin.readlines();print("".join([s for s in l if "No issues" in s or "[E]" in s]+(l[-4:] if l and "All tests passed!" in l[-1] else [s for s in l if not s.startswith("00:")][-42:])))'
