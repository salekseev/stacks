#!/usr/bin/env bash
# Smoke test for ghcr.io/salekseev/gigaam-cortiq: the real model on this machine's CPU, with no network, checking
# what DuoWave and Hermes rely on (docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md §4).
# ru.wav ("Алиса, включи музыку.", 4 s, 16 kHz) and en.wav ("Turn on the music.", 1.5 s, 22.05 kHz) are
# synthesized with espeak-ng. Needs docker and jq.
# Usage: stacks/gigaam/test/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
here=$(cd "$(dirname "$0")" && pwd)
name="gigaam-smoke-$$"
api=http://127.0.0.1:8770/v1

cleanup() {
  local rc=$?
  if (( rc != 0 )); then docker logs "$name" 2>&1 | tail -n 20 >&2 || true; fi
  docker rm -f "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
ctr() { docker exec "$name" "$@"; }
transcribe() {  # <file in the container> [more curl arguments]; prints the body, the server's error JSON included
  local file=$1
  shift
  ctr curl -sS --fail-with-body --max-time 120 -F "file=@$file" -F model=gigaam-v4-rnnt "$@" "$api/audio/transcriptions"
}

docker run -d --pull=never --name "$name" --network none --ulimit memlock=-1:-1 \
  -e CMF_GPU=0 -e CMF_MLOCK=1 -v "$here:/test:ro" "$image" >/dev/null

# 1. Ready, and one model, named for the file.
ctr curl -fs --retry 60 --retry-delay 1 --retry-all-errors http://127.0.0.1:8770/healthz \
  | jq -e '.status == "ok"' >/dev/null || fail "healthz"
models=$(ctr curl -fsS --max-time 10 "$api/models" | jq -c '[.data[].id]') || fail "/v1/models"
[[ $models == '["gigaam-v4-rnnt"]' ]] || fail "/v1/models lists $models"
echo "ready: $models"

# 2. Russian exactly, asked the way DuoWave asks (json, its language); English roughly (v4 hears this
#    "Turn on the music." as "Turn the music.").
out=$(transcribe /test/ru.wav -F response_format=json -F language=ru) || fail "ru.wav: $out"
ru=$(jq -r .text <<<"$out")
[[ $ru == 'Алиса, включи музыку.' ]] || fail "ru.wav: '$ru'"
out=$(transcribe /test/en.wav) || fail "en.wav: $out"
en=$(jq -r .text <<<"$out")
grep -qi music <<<"$en" || fail "en.wav: '$en'"
echo "ru: $ru | en: $en"

# 3. OGG/Opus, as Hermes sends voice notes (it sets no language).
ctr ffmpeg -loglevel error -y -i /test/ru.wav -c:a libopus -b:a 24k /tmp/ru.ogg || fail "ffmpeg: ru.ogg"
out=$(transcribe /tmp/ru.ogg) || fail "ru.ogg: $out"
ogg=$(jq -r .text <<<"$out")
[[ $ogg == "$ru" ]] || fail "ru.ogg: '$ogg'"
echo "ogg: $ogg"

# 4. Word timings, as DuoWave asks for them and keeps them (a non-empty word, numbers, end >= start).
out=$(transcribe /test/ru.wav -F response_format=verbose_json -F 'timestamp_granularities[]=word' -F language=ru) \
  || fail "verbose_json: $out"
jq -e '(.words | length) > 0 and all(.words[]; (.word | type) == "string" and .word != ""
  and (.start | type) == "number" and (.end | type) == "number" and .end >= .start)' <<<"$out" >/dev/null \
  || fail "verbose_json words: $out"

# 5. 62 s (ru.wav five times, 10.5 s of silence between): over 30 s, so cut by voice activity. All five copies are
#    heard, and the last word is the last copy's, whose speech ends about 2.1 s before the file does.
ctr ffmpeg -loglevel error -y -i /test/ru.wav -f lavfi -t 10.5 -i anullsrc=r=16000:cl=mono \
  -filter_complex '[0:a]asplit=5[r1][r2][r3][r4][r5];[1:a]asplit=4[s1][s2][s3][s4];[r1][s1][r2][s2][r3][s3][r4][s4][r5]concat=n=9:v=0:a=1' \
  -ar 16000 -ac 1 -c:a pcm_s16le /tmp/long.wav || fail "ffmpeg: long.wav"
long=$(transcribe /tmp/long.wav -F response_format=verbose_json -F 'timestamp_granularities[]=word') \
  || fail "long.wav: $long"
jq -r '"long: \(.duration) s, \(.segments | length) segments, \(.words | length) words, last word ends at \(.words[-1].end) s"' <<<"$long"
jq -e '(.segments | length) > 1 and ([.text | scan("музык")] | length) == 5 and (.duration - .words[-1].end) < 4' \
  <<<"$long" >/dev/null || fail "long: cutting: $(jq -r .text <<<"$long")"

# 6. The model is locked in memory.
logs=$(docker logs "$name" 2>&1)
[[ $logs != *'mlock refused'* ]] || fail "mlock refused"
locked=$(ctr grep VmLck /proc/1/status | awk '{print $2}') || fail "VmLck unreadable"
(( locked > 200000 )) || fail "VmLck ${locked} kB"
echo "locked: ${locked} kB"

echo "smoke test passed: $image"
