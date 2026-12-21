#!/bin/bash
set -euo pipefail
export QA_ROOT=/root/model-node-qa.epmC49RQ A=/mnt/d/code/mygit/baocode-model-plugin-preview-host
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*' PATH=/root/.cache/baocode-flutter-3.47.5/flutter/bin:$PATH BAOCODE_TEST_NODE=$QA_ROOT/host-smoke.Y5qQCIjm/node
cd /mnt/d/code/mygit/baocode-model-plugin-credential-store
unshare --mount --net --propagation private bash -ec '
ip link set dev lo up
mount --bind "$A/lib/models" lib/models
mount --bind "$A/test/models" test/models
mount --bind "$A/test/chat" test/chat
mount -t overlay overlay -o lowerdir=$QA_ROOT/isolation.dVYbUot2/usr/bin:/usr/bin /usr/bin
cmp "$QA_ROOT/isolation.dVYbUot2/usr/bin/bwrap" /usr/bin/bwrap
dart analyze lib/models/plugins/plugin_preview_host.dart test/models/plugins/plugin_preview_host_test.dart test/chat/plugin_preview_chat_test.dart
timeout 155s flutter test --no-pub test/chat/plugin_preview_chat_test.dart "$@" --reporter expanded' _ "$@" 2>&1 | python3 -I -c 'import sys;l=sys.stdin.readlines();print("".join(l[:3]+(l[-4:] if l and "All tests passed!" in l[-1] else l[3:35]+l[-6:])))'
