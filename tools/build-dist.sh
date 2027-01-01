#!/usr/bin/env bash
# Release-build TeslaKey-<device>.prg for every product in manifest.xml into
# dist/, and write dist/SHA256SUMS.txt. dist/ is only replaced if all of them
# build.
#
# Usage: [JOBS=n] tools/build-dist.sh [signing_key.der]
#   signing_key.der: default certs/developer_key.der
#   JOBS: builds at the same time, default one per CPU (~0.25 GB memory each)
# Needs monkeyc on PATH (see tools/ciq-setup.sh).
set -euo pipefail
export key=${1:-certs/developer_key.der}
devices=$(grep -o '<iq:product id="[^"]*"' manifest.xml | cut -d'"' -f2)
# monkeyc writes debug/mir/gen side files next to the output; build in a
# scratch dir and copy only the .prg into dist/.
export out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
build() {
  mkdir -p "$out/$1"
  monkeyc -f monkey.jungle -o "$out/$1/TeslaKey-$1.prg" -y "$key" -d "$1" -r > "$out/$1/log" 2>&1 || true
  # Warnings are worth seeing even if it built.
  sed "/^Picked up _*JAVA_[A-Z_]*OPTIONS/d;/^BUILD SUCCESSFUL/d;s/^/$1: /" "$out/$1/log"
  [ -s "$out/$1/TeslaKey-$1.prg" ] || { echo "build failed for $1" >&2; return 1; }
  echo "== $1"
}
export -f build
printf '%s\n' $devices | xargs -P "${JOBS:-$(nproc)}" -I{} bash -c 'build {}'
rm -rf dist
mkdir -p dist
cp "$out"/*/TeslaKey-*.prg dist/
(cd dist && sha256sum TeslaKey-*.prg > SHA256SUMS.txt)
echo "Built $(echo $devices | wc -w) devices into dist/"
