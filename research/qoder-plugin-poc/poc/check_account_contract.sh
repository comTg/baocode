#!/bin/bash
# WSL x64 QA only. Pass the vetted bwrap, trusted Node and installed QA packages/qoder directory.
set -euo pipefail
bwrap=${1:?}; node=${2:?}; packages=${3:?}
script=$(realpath "$(dirname "$0")/account_contract.mjs")
cd /
check() {
  [[ -f "$1" && ! -L "$1" && "$1" == /* ]]
  [[ $(sha256sum -- "$1") == "$2  $1" ]]
}
check "$bwrap" e318903862396f96de3df57264e0158682b952fd3fb53ac23d876413e7b30f71
check "$node" 33a44002e9325102d5c6b62ded489d780fa5de598991538bc3c83187718ce48f
cmd=("$bwrap" --unshare-all --unshare-user --unshare-net --die-with-parent --new-session --cap-drop ALL --clearenv --dev /dev --tmpfs /work --chdir /work --ro-bind "$node" /runtime/node --ro-bind "$script" /host/host.mjs)
for lib in /lib64/ld-linux-x86-64.so.2 /lib/x86_64-linux-gnu/{libdl.so.2,libstdc++.so.6,libm.so.6,libgcc_s.so.1,libpthread.so.0,libc.so.6}; do
  cmd+=(--ro-bind "$lib" "$lib")
done
for v in 0.2.108 0.2.109; do
  pkg="$packages/$v"
  check "$pkg/opencode.mjs" 56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd
  if [[ $v == 0.2.108 ]]; then
    check "$pkg/package.json" a000a320dcc6e44514590f2e4864685fc7f177989935c2f6b02cdd3d33bb3fc7
    check "$pkg/index.mjs" 07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed
  else
    check "$pkg/package.json" a7080678f5c9089c9f16a9a1800deea859aa54a9dc4d8402b236a4fcbad1ac9b
    check "$pkg/index.mjs" 759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164
  fi
  mounts=()
  for f in package.json opencode.mjs index.mjs; do mounts+=(--ro-bind "$pkg/$f" "/plugin/$f"); done
  for sample in 'qoder job' 'qoder-cn job' 'qoder-cn device'; do
    read -r site scenario <<< "$sample"
    timeout 12s env -i "${cmd[@]}" "${mounts[@]}" /runtime/node --permission --allow-fs-read=/host --allow-fs-read=/plugin /host/host.mjs /plugin "$v" "$site" "$scenario"
  done
done
