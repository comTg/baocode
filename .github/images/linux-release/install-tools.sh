#!/usr/bin/env bash
set -euo pipefail

extra=()
case "$1" in
  standard) ;;
  channel) extra=(libwebkit2gtk-4.1-dev libstdc++-12-dev) ;;
  *) echo "Unknown Linux release edition: $1" >&2; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive
sed -i 's#http://\(archive\|security\)\.ubuntu\.com#http://azure.archive.ubuntu.com#' /etc/apt/sources.list
apt_log=$(mktemp)
trap 'rm -f "$apt_log"' EXIT
for attempt in 1 2 3 4 5; do
  if apt-get -o Acquire::Retries=5 update 2>&1 | tee "$apt_log" &&
    ! grep -q '^[WE]: Failed to fetch' "$apt_log"; then
    break
  fi
  if [ "$attempt" = 5 ]; then exit 1; fi
  sleep 15
done

# The package launch test also needs the runtime dependencies from the .deb.
apt-get -o Acquire::Retries=5 install -y build-essential ca-certificates curl git jq unzip \
  xz-utils zip file clang cmake ninja-build pkg-config libgtk-3-dev \
  libx11-dev libxext-dev libxdamage-dev libxfixes-dev libxtst-dev libxrandr-dev \
  liblzma-dev python3 procps xvfb xauth dbus-x11 zstd \
  libgtk-3-0 libblkid1 liblzma5 libegl1 libgles2 "${extra[@]}"
