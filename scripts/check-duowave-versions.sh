#!/usr/bin/env bash
# The DuoWave gateway (our vendor build, salekseev/duowave) and upstream's asr-cuda must be the same release: a
# Renovate group PR can carry the asr-cuda bump before the fork has published the matching gateway tag.
# Design: docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md §4.3
#
# Usage: ./scripts/check-duowave-versions.sh [stack file]   (default: stacks/duowave.yaml)
set -euo pipefail

file=${1:-stacks/duowave.yaml}
version='[0-9]+\.[0-9]+\.[0-9]+'
digest='(@sha256:[0-9a-f]{64})?'
gateway=$(sed -nE "s#^[[:space:]]*image: ghcr\.io/salekseev/duowave-gateway:(${version})-vendor${digest}[[:space:]]*\$#\1#p" "$file")
asr=$(sed -nE "s#^[[:space:]]*image: ghcr\.io/duowaveai/duowave/asr-cuda:(${version})${digest}[[:space:]]*\$#\1#p" "$file")

if [ -z "$gateway" ] || [ -z "$asr" ]; then
  echo "::error file=${file}::expected an image ghcr.io/salekseev/duowave-gateway:<version>-vendor and an image ghcr.io/duowaveai/duowave/asr-cuda:<version>"
  exit 1
fi
if [ "$gateway" != "$asr" ]; then
  echo "::error file=${file}::the gateway is ${gateway}-vendor but asr-cuda is ${asr}: waiting for the vendor build of ${asr} (salekseev/duowave, workflow vendor)"
  exit 1
fi
echo "duowave: the gateway and asr-cuda are both ${gateway}"
