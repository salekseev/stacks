# GigaAM v4 on the CPU with cortiq — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Serve GigaAM v4 to DuoWave and Hermes from silverstone's CPU with cortiq instead of PyTorch on the RTX A400,
keeping the URL `http://gigaam-server:8770/v1`, and give the card's 604 MiB back.

**Architecture:** A new image, `ghcr.io/salekseev/gigaam-cortiq:<cortiq version>`, holds cortiq's prebuilt release
binary and GigaAM v4 packed from Sber's checkpoint at a pinned commit. CI builds it and runs a smoke test with the real
model on the runner's CPU. PR A publishes the image; a measurement on silverstone gates PR B, which points
`stacks/gigaam.yaml` at it. Portainer redeploys the stack on merge; the clients change nothing.

**Tech Stack:** Docker (multi-stage, `ubuntu:26.04`), cortiq 0.9.21 (`infosave2007/cmf`), GitHub Actions
(`docker/build-push-action`), Renovate (regex custom manager, `github-release-attachments`), bash + jq + curl + ffmpeg for tests.

**Spec:** `docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md`. Section numbers (§) below refer to it.

---

## Conventions for whoever executes this

- **Worktree:** `~/src/github.com/salekseev/stacks-gigaam-cpu`. PR A's branch is `feat/gigaam-cortiq-image` (Task 1
  renames the current `docs/gigaam-cpu-cortiq`, which holds the spec and this plan). PR B gets its own branch from
  `origin/master` after PR A is merged (Task 9).
- **silverstone:** `ssh -o ConnectTimeout=8 silverstone.local '…'`, Docker only as `sudo -n docker …`. The remote login
  shell is **zsh**: an unquoted `$var` is *not* split into words there. Scripts meant for word splitting run under
  `sh` explicitly (`sh /tmp/…/gate.sh`).
- **Scratch** (never committed): `/tmp/claude-scripts/cmf/`. It already holds `bench.sh` and the trial's results
  (`results/out-ours/texts.tsv` are the GPU server's transcripts of the 14 short clips). silverstone's
  `/tmp/gigaam-check/` holds the clips (`ru.wav`, `en.wav`, `long2.wav`, `live-cuts/`) and `bench.sh`.
- **Secrets:** never print secret files, `.env` contents or tokens.
- **`[USER]` steps** need the user: merging a PR, making a package public, speaking to the speaker, sending a Hermes
  voice note, deleting the GPU server's data. Stop and ask; do not work around them.
- **Commits** end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`; PR bodies end with
  `🤖 Generated with [Claude Code](https://claude.com/claude-code)`. Link every PR created or pushed
  (`link_pull_request`). Wait for checks with `watch_pull_request`, never sleep loops or `gh --watch`; unwatch before
  handing back.

## File map

| File | Change | Responsibility |
|---|---|---|
| `stacks/gigaam/Dockerfile` | create (PR A) | Fetch and check the cortiq binary; fetch, check and pack Sber's checkpoint; the runtime image |
| `stacks/gigaam/test/smoke.sh` | create (PR A) | Run an image on the CPU, no network; assert what DuoWave and Hermes rely on (§4) |
| `stacks/gigaam/test/ru.wav`, `en.wav` | create (PR A) | The synthesized test clips (from silverstone's `/tmp/gigaam-check/`) |
| `.github/workflows/gigaam-image.yml` | create (PR A), modify (PR B) | Build and smoke-test every run; push from master after the test; from PR B, fail unless the stack runs the tag |
| `.github/workflows/ci.yml` | modify (PR A) | Call the gigaam workflow when its paths change |
| `renovate.json` | modify (PR A, PR B) | Track `infosave2007/cmf` releases; age rule; turn off tag lookups of our own image |
| `stacks/gigaam.yaml` | modify (PR B) | Run the new image on the CPU |
| `stacks/duowave.yaml`, `stacks/hermes.yaml` | modify (PR B, comments only) | Say recognition is on the CPU, with timings |
| `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md` | modify (PR B) | "Superseded" line; pointer to the new alternatives |

---

## Part A — the image (PR A)

### Task 1: Branch and test clips

**Files:**
- Create: `stacks/gigaam/test/ru.wav`, `stacks/gigaam/test/en.wav`

- [ ] **Step 1: Rename the branch**

```bash
cd ~/src/github.com/salekseev/stacks-gigaam-cpu
git branch -m docs/gigaam-cpu-cortiq feat/gigaam-cortiq-image
git log --oneline origin/master..HEAD
```
Expected: the spec commit (`docs(gigaam): design for GigaAM v4 on the CPU with cortiq`) and the plan commit.

- [ ] **Step 2: Copy the clips from silverstone and check them**

```bash
mkdir -p stacks/gigaam/test
scp -q -o ConnectTimeout=8 silverstone.local:/tmp/gigaam-check/ru.wav silverstone.local:/tmp/gigaam-check/en.wav stacks/gigaam/test/
python3 -c "
import wave
for f in ('ru', 'en'):
    w = wave.open(f'stacks/gigaam/test/{f}.wav'); print(f, w.getframerate(), w.getnchannels(), round(w.getnframes() / w.getframerate(), 2))"
```
Expected: `ru 16000 1 4.0` and `en 22050 1 1.48`.

### Task 2: The smoke test (written first)

**Files:**
- Create: `stacks/gigaam/test/smoke.sh`

- [ ] **Step 1: Write the test**

```bash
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
```

- [ ] **Step 2: Run it before the image exists, to see it fail**

```bash
chmod +x stacks/gigaam/test/smoke.sh
stacks/gigaam/test/smoke.sh gigaam-cortiq:test; echo "exit $?"
```
Expected: `Unable to find image 'gigaam-cortiq:test' locally` and a pull error, then `exit 125` (or another non-zero).

- [ ] **Step 3: Commit**

```bash
git add stacks/gigaam/test
git commit -q -F - <<'EOF'
test(gigaam): smoke test for a CPU GigaAM v4 image

Runs the image with no network and checks what DuoWave and Hermes rely
on: /v1/models, exact Russian text, OGG input, word timings, cutting of
audio over 30 s, and that the model is locked in memory.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 3: The Dockerfile

**Files:**
- Create: `stacks/gigaam/Dockerfile`

- [ ] **Step 1: Write it**

```dockerfile
# GigaAM v4 speech recognition on the CPU: cortiq (infosave2007/cmf, Apache-2.0) serving GigaAM v4 RNN-T (Sber, MIT)
# behind an OpenAI-compatible POST /v1/audio/transcriptions on port 8770.
# Design: docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md §3
#
# The binary is upstream's prebuilt Linux release, pinned by its SHA-256: release assets can be replaced, and so can
# the .sha256 published beside them. CORTIQ_VERSION is the release tag (v…); Renovate updates it and CORTIQ_SHA256
# together, and the image is tagged with the version without the v. The model is packed here from Sber's own
# checkpoint (ai-sage/GigaAM-v4) at a pinned commit, 8-bit (q8_2f); cortiq 0.9.21 packs it into exactly the file its
# author publishes (sha256 caf9653d…). A new GIGAAM_HF_COMMIT needs the six sums below updated. The base is Ubuntu
# 26.04 because upstream builds on GitHub's ubuntu-latest and the binary needs its glibc.
#
# Built by .github/workflows/gigaam-image.yml as ghcr.io/salekseev/gigaam-cortiq:<CORTIQ_VERSION without the v>.

ARG CORTIQ_VERSION=v0.9.21
ARG CORTIQ_SHA256=332e46c6d634ac325b50d1982fbe485ed119f292d8fc70e0c0d1999a1b2d6187

FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
# Sber's checkpoint before the binary, so a cortiq bump keeps this ~490 MB layer cached.
ARG GIGAAM_HF_COMMIT=180301a192bb45bc2b2ca122e0d4aab24ffe7a96
WORKDIR /build/hf
RUN set -eu; \
    printf '%s\n' \
      '05bc09964ee47e29c1e926ef01d70978e3d686d102f1ca0324067bead88682ca  config.json' \
      '2c38690c38edbd9dfc2190f1a2dacdcfbea2a692078457fc145a6034c031840a  model.safetensors' \
      'fd8dfeba717992416d7f76689977c4ae9e9cc99737c1853ed625355b9f2bf692  vad.safetensors' \
      'a2668614c2e0f8385115b6676c10c4cc02eb105bec4b4982582c56838c4b1141  vad_config.json' \
      'f547bcb38e071694ef1ddb25d9d40c86b4ab88cd0b16ab9fd52f27dd52c48e39  e2e_tokenizer.model' \
      'dcbe2598d1b374065091832970593a06065d498a43fbb1787de73e180d0556bc  raw_tokenizer.model' \
      > SHA256SUMS; \
    for f in $(awk '{print $2}' SHA256SUMS); do \
      curl -fsSLo "$f" "https://huggingface.co/ai-sage/GigaAM-v4/resolve/${GIGAAM_HF_COMMIT}/$f"; \
    done; \
    sha256sum -c SHA256SUMS
ARG CORTIQ_VERSION
ARG CORTIQ_SHA256
WORKDIR /build
RUN set -eu; \
    curl -fsSLO "https://github.com/infosave2007/cmf/releases/download/${CORTIQ_VERSION}/cortiq-x86_64-unknown-linux-gnu.tar.gz"; \
    echo "${CORTIQ_SHA256}  cortiq-x86_64-unknown-linux-gnu.tar.gz" | sha256sum -c -; \
    tar --no-same-owner -xzf cortiq-x86_64-unknown-linux-gnu.tar.gz cortiq; \
    ./cortiq --version
RUN /build/cortiq convert --model /build/hf --output /build/gigaam-v4-rnnt.cmf --quant q8_2f \
 && sha256sum /build/gigaam-v4-rnnt.cmf

FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ffmpeg \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --no-create-home --uid 10001 cortiq
COPY --from=build /build/cortiq /usr/local/bin/cortiq
COPY --from=build /build/gigaam-v4-rnnt.cmf /models/gigaam-v4-rnnt.cmf
ARG CORTIQ_VERSION
LABEL org.opencontainers.image.title="gigaam-cortiq" \
      org.opencontainers.image.description="GigaAM v4 speech recognition on the CPU with cortiq, behind an OpenAI-compatible /v1/audio/transcriptions" \
      org.opencontainers.image.source="https://github.com/salekseev/stacks" \
      org.opencontainers.image.version="${CORTIQ_VERSION}"
USER cortiq
EXPOSE 8770
ENTRYPOINT ["cortiq", "serve", "/models/gigaam-v4-rnnt.cmf", "--host", "0.0.0.0", "--port", "8770"]
```

- [ ] **Step 2: Build it**

```bash
docker build --progress=plain -t gigaam-cortiq:test stacks/gigaam 2>&1 | tee /tmp/claude-scripts/cmf/pra-build.log | grep -E 'OK$|cortiq 0|gigaam-v4-rnnt.cmf|ERROR'
docker image ls gigaam-cortiq:test --format '{{.Size}}'
```
Expected: six `: OK` lines for Sber's files, then `cortiq-x86_64-unknown-linux-gnu.tar.gz: OK`, `cortiq 0.9.21`, and
`caf9653d0010e17a3d37cc6436765c741762d0049894712a2dce2c87a1d9d4f2  /build/gigaam-v4-rnnt.cmf`. The image is about
885 MB (measured 2026-11-29).

- [ ] **Step 3: Run the smoke test to see it pass**

```bash
stacks/gigaam/test/smoke.sh gigaam-cortiq:test | tee /tmp/claude-scripts/cmf/pra-smoke.txt
```
Expected, in order: `ready: ["gigaam-v4-rnnt"]`; `ru: Алиса, включи музыку. | en: Turn the music.`;
`ogg: Алиса, включи музыку.`; `long: 62 s, N segments, …, last word ends at about 60 s` with N ≥ 2; `locked: 25xxxx kB`;
`smoke test passed: gigaam-cortiq:test`.

If `/v1/models` lists another id, cortiq does not take it from the file name after all: stop and report (the spec's
§3 assumption is wrong). If any check fails, the script prints FAIL with the server's answer and the container's last log lines: report them and stop.

- [ ] **Step 4: Commit**

```bash
git add stacks/gigaam/Dockerfile
git commit -q -F - <<'EOF'
feat(gigaam): image of GigaAM v4 on cortiq for the CPU

cortiq's prebuilt 0.9.21 release, pinned by its SHA-256,
and GigaAM v4 RNN-T packed in the build from Sber's ai-sage/GigaAM-v4 at
a pinned commit (8-bit, the punctuated head). The packed file is the one
cortiq's author publishes, byte for byte.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 4: The workflow and CI wiring

**Files:**
- Create: `.github/workflows/gigaam-image.yml`
- Modify: `.github/workflows/ci.yml`

- [ ] **Step 1: Write the workflow**

```yaml
# Builds ghcr.io/salekseev/gigaam-cortiq from stacks/gigaam/Dockerfile: cortiq's
# prebuilt release binary plus GigaAM v4 packed from Sber's checkpoint
# (docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md §3-4).
#
# Tag contract: the cortiq version without its v, read from ARG CORTIQ_VERSION
# (the release tag) in the Dockerfile — derived, never hand-written. Renovate
# bumps that ARG and CORTIQ_SHA256 (customManagers in renovate.json).
#
# Every run builds the image and runs stacks/gigaam/test/smoke.sh with the real
# model on the runner's CPU. Only master pushes, and only after the test: pull
# requests may merge without being up to date, so master's tree can be a
# combination no pull request ran.
name: gigaam image

on:
  push:
    branches: [master]
    # stacks/gigaam.yaml alone has nothing to build; its pull requests still
    # run this through ci.yml.
    paths:
      - stacks/gigaam/**
      - .github/workflows/gigaam-image.yml
  # Pull requests run this through .github/workflows/ci.yml, which decides
  # from the changed paths whether to call it.
  workflow_call:
  workflow_dispatch:

concurrency:
  group: gigaam-image-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

permissions:
  contents: read
  packages: write

jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

      - uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1

      - name: Image coordinates (tag = cortiq version)
        id: meta
        run: |
          version=$(sed -nE 's#^ARG CORTIQ_VERSION=v([0-9][0-9.]*)$#\1#p' stacks/gigaam/Dockerfile)
          test -n "$version"
          echo "tag=${version}" >> "$GITHUB_OUTPUT"
          echo "image=ghcr.io/${{ github.repository_owner }}/gigaam-cortiq" >> "$GITHUB_OUTPUT"

      - uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
        with:
          context: stacks/gigaam
          platforms: linux/amd64
          load: true
          tags: ${{ steps.meta.outputs.image }}:${{ steps.meta.outputs.tag }}
          cache-from: type=gha,scope=gigaam
          # A pull request's cache is visible only to that pull request.
          cache-to: ${{ github.ref == 'refs/heads/master' && 'type=gha,scope=gigaam,mode=max' || '' }}

      # The real model on this runner's CPU, with no network: what DuoWave and
      # Hermes rely on (§4).
      - name: Smoke test
        run: stacks/gigaam/test/smoke.sh "${{ steps.meta.outputs.image }}:${{ steps.meta.outputs.tag }}"

      - name: Login to GHCR
        if: github.ref == 'refs/heads/master'
        uses: docker/login-action@8aa5831fb8d48d8f76594c7ddde61ae58019f550 # v4.8.0
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Push the tested image
        if: github.ref == 'refs/heads/master'
        run: docker push "${{ steps.meta.outputs.image }}:${{ steps.meta.outputs.tag }}"
```

- [ ] **Step 2: Wire it into `ci.yml`**

Four edits to `.github/workflows/ci.yml`:

(a) In `changes.outputs`, after `hermes-gateway: ${{ steps.paths.outputs.hermes-gateway }}`, add:
```yaml
      gigaam: ${{ steps.paths.outputs.gigaam }}
```
(b) After the `touched hermes-sandbox …` line, add:
```bash
          touched gigaam '^(stacks/gigaam/|stacks/gigaam\.yaml$|\.github/workflows/(gigaam-image|ci)\.yml$)'
```
(c) After the `hermes-gateway:` job (before `ci:`), add:
```yaml
  gigaam:
    needs: changes
    if: needs.changes.outputs.gigaam == 'true'
    permissions:
      contents: read
      packages: write
    uses: ./.github/workflows/gigaam-image.yml

```
(d) Change `needs: [changes, nod, codex-lb, hermes-sandbox, hermes-gateway]` to
`needs: [changes, nod, codex-lb, hermes-sandbox, hermes-gateway, gigaam]`.

- [ ] **Step 3: Lint both**

```bash
docker run --rm -v "$PWD:/repo" --workdir /repo rhysd/actionlint:latest -color .github/workflows/gigaam-image.yml .github/workflows/ci.yml
grep -c gigaam .github/workflows/ci.yml
```
Expected: no actionlint output (exit 0); `6` (the output, the `touched` line, the job's name, `if` and `uses`, and
`ci.needs`).

- [ ] **Step 4: Commit**

```bash
git add .github/workflows/gigaam-image.yml .github/workflows/ci.yml
git commit -q -F - <<'EOF'
ci(gigaam): build the cortiq image and smoke-test it on pull requests

Tagged with the cortiq version from the Dockerfile. Every run builds and
smoke-tests the image on the runner's CPU; only master pushes, after the
test.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 5: Renovate, the Dockerfile half

**Files:**
- Modify: `renovate.json`

- [ ] **Step 1: The custom manager**

Replace, at the end of `customManagers` (the nod manager's last line and the array's end):
```json
      "extractVersionTemplate": "^nod-v(?<version>.+)$"
    }
  ],
  "packageRules": [
```
with:
```json
      "extractVersionTemplate": "^nod-v(?<version>.+)$"
    },
    {
      "customType": "regex",
      "description": "the gigaam image is cortiq's release binary (stacks/gigaam/Dockerfile), pinned by version and SHA-256 (release assets can be replaced) and tagged with the version; the two ARGs there (and, from the switch to the image, its tag in stacks/gigaam.yaml) move in one PR (docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md §5.3)",
      "managerFilePatterns": ["/^stacks/gigaam/Dockerfile$/"],
      "matchStrings": ["ARG CORTIQ_VERSION=(?<currentValue>v[0-9][0-9.]*)\\nARG CORTIQ_SHA256=(?<currentDigest>[0-9a-f]{64})"],
      "depNameTemplate": "infosave2007/cmf",
      "datasourceTemplate": "github-release-attachments"
    }
  ],
  "packageRules": [
```

- [ ] **Step 2: The age rule**

Replace the end of the last package rule and the array (the GigaAM server rule's tail):
```json
      "matchPackageNames": ["ghcr.io/salekseev/gigaam-server"],
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    }
  ],
```
with:
```json
      "matchPackageNames": ["ghcr.io/salekseev/gigaam-server"],
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
    {
      "description": "cortiq (infosave2007/cmf) releases every day or two from one maintainer: take a release only once it is a week old; the smoke test in .github/workflows/gigaam-image.yml gates each bump (docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md §5.3). Only plain vX.Y.Z release tags.",
      "matchDepNames": ["infosave2007/cmf"],
      "allowedVersions": "/^v\\d+\\.\\d+\\.\\d+$/",
      "minimumReleaseAge": "7 days",
      "prBodyNotes": ["Renovate read the new CORTIQ_SHA256 from upstream's .sha256, which can be replaced: check it against GitHub's own digest of the asset, `gh api repos/infosave2007/cmf/releases/tags/{{{newValue}}} --jq '.assets[] | select(.name == \"cortiq-x86_64-unknown-linux-gnu.tar.gz\").digest'`."]
    }
  ],
```

- [ ] **Step 3: Validate**

```bash
jq -e '.customManagers[-1].depNameTemplate == "infosave2007/cmf" and .customManagers[-1].datasourceTemplate == "github-release-attachments" and .packageRules[-1].minimumReleaseAge == "7 days"' renovate.json
npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -2
RENOVATE_GITHUB_COM_TOKEN="$(gh auth token)" LOG_LEVEL=debug npx --yes --package renovate -- renovate --platform=local --dry-run=lookup 2>&1 \
  | tee /tmp/claude-scripts/cmf/renovate-lookup.log | grep -E -A15 'infosave2007/cmf|lookupUpdates error' | head -60
```
Expected: `true`; the validator ends with `Config validated successfully`; the lookup log shows the infosave2007/cmf dependency in stacks/gigaam/Dockerfile with currentValue v0.9.21 and its currentDigest, and no "lookupUpdates error" for it (an update is proposed only for a release at least 7 days old).

- [ ] **Step 4: Commit**

```bash
git add renovate.json
git commit -q -F - <<'EOF'
chore(renovate): track cortiq releases for the gigaam image

Bumps ARG CORTIQ_VERSION and its CORTIQ_SHA256 from infosave2007/cmf's
releases once a release is a week old.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 6: PR A

- [ ] **Step 1: Push and open it**

```bash
git push -q -u origin feat/gigaam-cortiq-image
cat > /tmp/claude-scripts/cmf/pr-a.md <<'EOF'
First of two PRs moving the shared speech recognizer (`gigaam-server`) from PyTorch on the RTX A400 to [cortiq](https://github.com/infosave2007/cmf) on silverstone's CPU, to give the card's 604 MiB back for a Hindsight decision model. This one only builds the image; `stacks/gigaam.yaml` is unchanged until PR B, after a measurement on silverstone.

Design: `docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md`. Plan: `docs/superpowers/plans/2026-11-29-gigaam-cpu-cortiq.md`.

**The image** `ghcr.io/salekseev/gigaam-cortiq:0.9.21` (`stacks/gigaam/Dockerfile`):
- cortiq's prebuilt 0.9.21 Linux release, pinned by its SHA-256 (release assets can be replaced, and their published `.sha256` with them);
- GigaAM v4 RNN-T packed in the build from Sber's `ai-sage/GigaAM-v4` at commit `180301a1`, every file checked against a pinned sum. The packed 8-bit file is byte for byte the one cortiq's author publishes (`caf9653d…`);
- ffmpeg for Hermes's OGG voice notes; non-root; `cortiq serve` on 0.0.0.0:8770. 885 MB, against 4.5 GB for the GPU image.

**CI** (`gigaam-image.yml`, called from `ci.yml`): pull requests build and run `stacks/gigaam/test/smoke.sh` with the real model on the runner's CPU and no network: `/v1/models` lists `gigaam-v4-rnnt`, exact Russian text, OGG input, word timings, cutting of a 62 s file, and the model locked in memory. Master runs the same test and pushes only after it passes (pull requests may merge without being up to date).

**Renovate** tracks `infosave2007/cmf` releases for `ARG CORTIQ_VERSION` and its `CORTIQ_SHA256`, taking a release once it is a week old.

Measured on silverstone (2026-11-29, same clips): a 4 s command 0.20–0.25 s on the CPU against 0.14–0.17 s on the GPU; a 124 s note 3.7–4.4 s against 2.6–2.8 s; 432 MiB of RAM and no card memory, against 604 MiB on the card and 1.58 GiB of RAM; the same transcripts on all 14 short clips.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
EOF
gh pr create --head feat/gigaam-cortiq-image --base master \
  --title "feat(gigaam): build GigaAM v4 on cortiq for the CPU (image only)" --body-file /tmp/claude-scripts/cmf/pr-a.md
```
Then `link_pull_request` with the URL, and `watch_pull_request` on it.

- [ ] **Step 2: CI passes**

When the watch reports, read the `gigaam / build` job's smoke-test step. Expected: the same lines as Task 3, Step 3,
ending `smoke test passed: ghcr.io/salekseev/gigaam-cortiq:0.9.21`, and `ci` green. If the smoke test fails on the
runner but passed locally, read its log (`ci_logs`), fix, push, and watch again. Touching `ci.yml` makes `changes` call every image workflow (nod, codex-lb, both hermes images, gigaam), so an unrelated image's build can turn `ci` red; read which job failed before changing anything here. Until PR B, a pull request that touches only `stacks/gigaam.yaml` (a `gigaam-server` bump) also runs the cortiq build and smoke test.

- [ ] **Step 3 `[USER]`: Merge PR A**

Ask the user to merge. Unwatch the PR after it is merged.

### Task 7: The published image

- [ ] **Step 1: The master build pushed it**

```bash
gh run list --workflow gigaam-image.yml --branch master --limit 1 --json databaseId,status,conclusion --jq '.[0]'
```
Expected: `"conclusion":"success"`. If it is still running, start `gh run watch <databaseId> --exit-status` as a
background command and wait for it with `t3_background_wait` (no foreground sleep loops), then run this again.

- [ ] **Step 2: Can silverstone pull it without credentials?**

```bash
t=$(curl -fsS "https://ghcr.io/token?scope=repository:salekseev/gigaam-cortiq:pull" | jq -r .token)
curl -s -o /dev/null -w 'anonymous tags/list: %{http_code}\n' -H "Authorization: Bearer $t" https://ghcr.io/v2/salekseev/gigaam-cortiq/tags/list
```
Expected: `200`. If `401` or `403`, do Step 3; otherwise skip it.

- [ ] **Step 3 `[USER]`: Make the package public (only if Step 2 was not 200)**

Ask the user to open https://github.com/users/salekseev/packages/container/gigaam-cortiq/settings, choose **Danger
Zone → Change visibility → Public**, and confirm with the package name. Then repeat Step 2.

---

## Part B — the measurement gate (§7)

### Task 8: Measure the published image on silverstone

**Files (scratch):**
- Create: `/tmp/claude-scripts/cmf/gate.sh`, `/tmp/claude-scripts/cmf/gate_eval.py`

- [ ] **Step 1: The gate script**

`/tmp/claude-scripts/cmf/gate.sh`:
```sh
#!/bin/sh
# Spec §7's measurement gate: bench.sh against the image on the CPU with CMF_THREADS unset (all 12 threads), 6 and
# 4, the three in turn and then again. Usage on silverstone: sh /tmp/gigaam-check/gate.sh <image>
set -eu
img=$1
out=/tmp/gigaam-gate
rm -rf "$out"
for round in 1 2; do
  for t in all 6 4; do
    dir="$out/r$round/$t"
    mkdir -p "$dir"
    chmod 777 "$dir"
    if [ "$t" = all ]; then threads=""; else threads="-e CMF_THREADS=$t"; fi
    # $threads is split on purpose: nothing, or one -e option.
    sudo -n docker run -d --name gigaam-gate --network none --ulimit memlock=-1:-1 -e CMF_GPU=0 -e CMF_MLOCK=1 $threads \
      -v /tmp/gigaam-check:/w:ro -v "$dir:/out" "$img" >/dev/null
    sudo -n docker exec gigaam-gate curl -fsS -o /dev/null --retry 60 --retry-delay 1 --retry-connrefused \
      --retry-all-errors http://127.0.0.1:8770/healthz
    echo "threads=$t load=$(cut -d' ' -f1 /proc/loadavg)" > "$dir/bench.txt"
    sudo -n docker exec gigaam-gate sh /w/bench.sh http://127.0.0.1:8770/v1/audio/transcriptions /out >> "$dir/bench.txt"
    pid=$(sudo -n docker inspect -f '{{.State.Pid}}' gigaam-gate)
    grep -E 'VmHWM|VmLck' "/proc/$pid/status" >> "$dir/bench.txt"
    echo "mlock refused lines: $(sudo -n docker logs gigaam-gate 2>&1 | grep -c 'mlock refused' || true)" >> "$dir/bench.txt"
    sudo -n docker rm -f gigaam-gate >/dev/null
  done
done
echo "gate done: $out"
```

- [ ] **Step 2: The evaluation**

`/tmp/claude-scripts/cmf/gate_eval.py`:
```python
"""Spec §7's gate over the copied /tmp/gigaam-gate: limits per setting, the thread choice, transcripts vs the GPU's.

Usage: python3 gate_eval.py <gate dir> <GPU texts.tsv>
"""
import json
import pathlib
import re
import statistics
import sys

root, gpu_tsv = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])


def texts(path):
    rows = (line.rstrip("\n").split("\t", 1) for line in open(path, encoding="utf-8"))
    return {name: json.loads(body)["text"] for name, body in rows}


gpu = texts(gpu_tsv)
threads = {"all": 12, "6": 6, "4": 4}
results = {}
for t in threads:
    runs, longs, hwm, refused, same = [], [], [], 0, True
    for d in sorted(root.glob(f"r*/{t}")):
        bench = (d / "bench.txt").read_text()
        runs += [float(x) for x in re.search(r"ru\.wav x10: (.*)", bench).group(1).split()]
        longs += [float(x) for x in re.findall(r"long2 run \d: ([0-9.]+) s", bench)]
        hwm.append(int(re.search(r"VmHWM:\s+(\d+) kB", bench).group(1)))
        refused += int(re.search(r"mlock refused lines: (\d+)", bench).group(1))
        same &= texts(d / "texts.tsv") == gpu
    median = statistics.median(runs)
    ok = median <= 0.30 and max(longs) <= 6 and same and max(hwm) <= 600 * 1024 and refused == 0
    results[t] = (median, max(longs), max(hwm), same, refused, ok)
    print(f"threads={t:<3} 4 s median {median:.3f} s (n={len(runs)}) | 124 s max {max(longs):.2f} s | "
          f"peak RAM {max(hwm) / 1024:.0f} MiB | texts same as GPU: {same} | mlock refused: {refused} | "
          f"{'PASS' if ok else 'FAIL'}")

passing = {t: r for t, r in results.items() if r[5]}
if not passing:
    print("GATE FAILED: no setting passes; the GPU server stays")
    sys.exit(1)
best = min(r[0] for r in passing.values())
choice = min((t for t, r in passing.items() if r[0] <= best * 1.10), key=threads.get)
print(f"CHOICE: CMF_THREADS={'unset' if choice == 'all' else choice} "
      f"(4 s median {results[choice][0]:.3f} s; best {best:.3f} s)")
```

- [ ] **Step 3: Pull the image and run the gate**

```bash
scp -q -o ConnectTimeout=8 /tmp/claude-scripts/cmf/gate.sh silverstone.local:/tmp/gigaam-check/gate.sh
ssh -o ConnectTimeout=8 silverstone.local 'sudo -n docker pull -q ghcr.io/salekseev/gigaam-cortiq:0.9.21 && uptime && sh /tmp/gigaam-check/gate.sh ghcr.io/salekseev/gigaam-cortiq:0.9.21'
```
Expected: the pull prints the image reference; `gate done: /tmp/gigaam-gate` after about 2 minutes (six runs).

- [ ] **Step 4: Evaluate**

```bash
rm -rf /tmp/claude-scripts/cmf/gate && scp -q -r -o ConnectTimeout=8 silverstone.local:/tmp/gigaam-gate /tmp/claude-scripts/cmf/gate
python3 /tmp/claude-scripts/cmf/gate_eval.py /tmp/claude-scripts/cmf/gate /tmp/claude-scripts/cmf/results/out-ours/texts.tsv \
  | tee /tmp/claude-scripts/cmf/gate-result.txt
```
Expected: three `threads=…` lines and a `CHOICE:` line. If it prints `GATE FAILED`, stop: report the three lines to the
user and do not start Part C. Ask the user whether to keep PR A on master (Renovate keeps opening weekly cortiq bumps, each with a CI build, for an image nothing runs) or revert it.

Record for Part C: the choice, the chosen setting's 4 s median (rounded to 0.05 s) and its 124 s maximum (rounded to
0.5 s). Tasks 9 and 11 use them.

---

## Part C — the switch (PR B)

### Task 9: The stack

**Files:**
- Modify: `stacks/gigaam.yaml` (whole file)

- [ ] **Step 1: A branch from master**

```bash
cd ~/src/github.com/salekseev/stacks-gigaam-cpu
git fetch -q origin && git switch -q -c feat/gigaam-cortiq-switch origin/master
test -f stacks/gigaam/Dockerfile && echo "PR A is in master"
```
Expected: `PR A is in master`.

- [ ] **Step 2: Write `stacks/gigaam.yaml`**

Use the gate's numbers from Task 8, Step 4 where this text says "about 0.25 s" and "about 4 s" (keep the wording if
they round to the same). If the choice was 6 or 4 threads, add `CMF_THREADS: "<n>"` under `CMF_MLOCK`; if `unset`,
leave it out as below.

```yaml
# $schema: https://raw.githubusercontent.com/compose-spec/compose-spec/refs/heads/main/schema/compose-spec.json
#
# The shared speech recognizer: GigaAM v4 (Sber, MIT) behind an OpenAI-compatible
# POST /v1/audio/transcriptions, on silverstone's CPU. DuoWave (stacks/duowave.yaml)
# and Hermes (stacks/hermes.yaml) reach it as http://gigaam-server:8770/v1 on
# shared-services. Nothing is published on the host and there is no API key.
#
# The server is cortiq (infosave2007/cmf, Apache-2.0), a Rust runtime. The image
# is ours: stacks/gigaam/Dockerfile takes cortiq's release binary and packs
# GigaAM v4 RNN-T from Sber's checkpoint (ai-sage/GigaAM-v4) at a pinned commit,
# 8-bit, with its punctuated head; .github/workflows/gigaam-image.yml builds it
# as ghcr.io/salekseev/gigaam-cortiq:<cortiq version> after a smoke test with
# the real model. Renovate brings each cortiq release once it is a week old.
# Design: docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md
#
# On the CPU so the RTX A400 keeps its memory for other models (the PyTorch
# server held 604 MiB of its 4 GiB). Requests run one at a time: a 4 s command
# takes about 0.25 s and a two-minute voice note about 4 s (0.15 s and 2.7 s on
# the GPU; measured 2026-11-29), slower when the host is busy. Audio over 30 s
# is cut at pauses by the model's own voice-activity network. About 430 MiB of
# RAM.
#
# CMF_MLOCK locks the model file (248 MiB) in memory so the kernel cannot drop
# it under pressure (silverstone has no swap; nothing else can be lost). It
# needs the memlock limit below; without it cortiq logs "mlock refused" and runs
# unlocked.

services:
  gigaam-server:
    image: ghcr.io/salekseev/gigaam-cortiq:0.9.21
    container_name: gigaam-server
    restart: unless-stopped
    # cortiq handles no SIGTERM, and as PID 1 it would ignore `docker stop` until
    # the 10 s kill; Docker's init forwards the signal.
    init: true
    environment:
      CMF_GPU: "0"
      CMF_MLOCK: "1"
    ulimits:
      memlock: -1
    networks:
      - shared-services
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:8770/healthz | grep -q '\"status\":\"ok\"' || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 10
      start_period: 30s

networks:
  # Created out-of-band: `docker network create shared-services`.
  # DuoWave's gateway and hermes-gateway reach gigaam-server by name here.
  shared-services:
    external: true
```

- [ ] **Step 3: Validate**

```bash
docker compose -f stacks/gigaam.yaml config --quiet && echo valid
docker compose -f stacks/gigaam.yaml config | grep -E 'image:|memlock|CMF_'
```
Expected: `valid`; the image line, `memlock: -1` (shown as `soft: -1`/`hard: -1` or `memlock: -1`) and the `CMF_`
variables.

- [ ] **Step 4: Commit**

```bash
git add stacks/gigaam.yaml
git commit -q -F - <<'EOF'
feat(gigaam): run the shared recognizer on the CPU with cortiq

Same service name, port and network, so DuoWave and Hermes change
nothing. The model is locked in memory; no GPU reservation, no models
volume. Gives the RTX A400 its 604 MiB back.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 10: The workflow's tag check and Renovate's stack half

**Files:**
- Modify: `.github/workflows/gigaam-image.yml`, `renovate.json`

- [ ] **Step 1: The tag check**

In `.github/workflows/gigaam-image.yml`, replace:
```yaml
          version=$(sed -nE 's#^ARG CORTIQ_VERSION=v([0-9][0-9.]*)$#\1#p' stacks/gigaam/Dockerfile)
          test -n "$version"
          echo "tag=${version}" >> "$GITHUB_OUTPUT"
```
with:
```yaml
          version=$(sed -nE 's#^ARG CORTIQ_VERSION=v([0-9][0-9.]*)$#\1#p' stacks/gigaam/Dockerfile)
          test -n "$version"
          if ! grep -qE "^ +image: ghcr\.io/salekseev/gigaam-cortiq:${version//./\\.}\$" stacks/gigaam.yaml; then
            echo "::error::stacks/gigaam.yaml must run ghcr.io/salekseev/gigaam-cortiq:${version}, the tag this build publishes"
            exit 1
          fi
          echo "tag=${version}" >> "$GITHUB_OUTPUT"
```
and in its header replace `# bumps that ARG and CORTIQ_SHA256 (customManagers in renovate.json).` with:
```yaml
# bumps that ARG and CORTIQ_SHA256, and the tag in stacks/gigaam.yaml, in one
# pull request (customManagers in renovate.json); the build fails if the stack
# runs another tag.
```

- [ ] **Step 2: Renovate's stack half and the tag-lookup rule**

In `renovate.json`, in the `infosave2007/cmf` manager, replace:
```json
      "managerFilePatterns": ["/^stacks/gigaam/Dockerfile$/"],
      "matchStrings": ["ARG CORTIQ_VERSION=(?<currentValue>v[0-9][0-9.]*)\\nARG CORTIQ_SHA256=(?<currentDigest>[0-9a-f]{64})"],
```
with:
```json
      "managerFilePatterns": ["/^stacks/gigaam/Dockerfile$/", "/^stacks/gigaam\\.yaml$/"],
      "matchStrings": ["ARG CORTIQ_VERSION=(?<currentValue>v[0-9][0-9.]*)\\nARG CORTIQ_SHA256=(?<currentDigest>[0-9a-f]{64})", "image: ghcr\\.io/salekseev/gigaam-cortiq:(?<currentValue>[0-9][0-9.]*)"],
```
Then replace the whole GigaAM server rule:
```json
    {
      "description": "Our GigaAM server, built by salekseev/docker-gigaam-server's vendor workflow and tagged <upstream version>-vendor (docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §4.4): each new image or digest is one reviewed PR, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker"],
      "matchPackageNames": ["ghcr.io/salekseev/gigaam-server"],
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
```
with:
```json
    {
      "description": "our gigaam-cortiq image is cortiq's release binary plus GigaAM v4 packed from Sber's checkpoint, rebuilt by CI; bumps come from the infosave2007/cmf custom manager above, not docker tag lookups (a tag exists only after the bump is merged)",
      "matchDatasources": ["docker"],
      "matchPackageNames": ["ghcr.io/salekseev/gigaam-cortiq"],
      "enabled": false
    },
```

- [ ] **Step 3: Validate**

```bash
docker run --rm -v "$PWD:/repo" --workdir /repo rhysd/actionlint:latest -color .github/workflows/gigaam-image.yml
jq -e '(.customManagers[-1].matchStrings | length) == 2 and ([.packageRules[] | .matchPackageNames // [] | .[]] | index("ghcr.io/salekseev/gigaam-server") == null)' renovate.json
npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -2
version=$(sed -nE 's#^ARG CORTIQ_VERSION=v([0-9][0-9.]*)$#\1#p' stacks/gigaam/Dockerfile); grep -E "^ +image: ghcr\.io/salekseev/gigaam-cortiq:${version//./\\.}\$" stacks/gigaam.yaml
```
Expected: no actionlint output; `true`; `Config validated successfully`; the image line.

- [ ] **Step 4: Commit**

```bash
git add .github/workflows/gigaam-image.yml renovate.json
git commit -q -F - <<'EOF'
ci(gigaam): the stack must run the tag the build publishes

Renovate now moves the stack's image tag with ARG CORTIQ_VERSION, and no
longer looks up tags of our own image or of the old gigaam-server.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 11: Comments and the old spec

**Files:**
- Modify: `stacks/duowave.yaml` (header), `stacks/hermes.yaml` (header),
  `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md`

- [ ] **Step 1: `stacks/duowave.yaml`**

Replace:
```yaml
# Hearing is the shared GigaAM v4 server, gigaam-server (stacks/gigaam.yaml), on
# silverstone's GPU; Hermes uses it too. The gateway reaches it on
# shared-services and sends each utterance as a 16 kHz WAV. It serves one model,
# gigaam-v4-rnnt, which hears Russian and English, and takes one request at a
# time: a 4 s command takes 0.15 s, and a two-minute voice note ahead of it
# costs it about 2.5 s more (measured 2026-11-29), inside DuoWave's 8 s ASR
# timeout.
```
with (same numbers as Task 9, Step 2):
```yaml
# Hearing is the shared GigaAM v4 server, gigaam-server (stacks/gigaam.yaml), on
# silverstone's CPU; Hermes uses it too. The gateway reaches it on
# shared-services and sends each utterance as a 16 kHz WAV. It serves one model,
# gigaam-v4-rnnt, which hears Russian and English, and takes one request at a
# time: a 4 s command takes about 0.25 s, and a two-minute voice note ahead of
# it costs it about 4 s more (measured 2026-11-29), inside DuoWave's 8 s ASR
# timeout.
```

- [ ] **Step 2: `stacks/hermes.yaml`**

Replace:
```yaml
# environment is sent to OpenAI's own URL instead. Set no stt language; v4 hears Russian and English.
```
with:
```yaml
# environment is sent to OpenAI's own URL instead. Set no stt language; v4 hears Russian and English.
# The server runs on silverstone's CPU (cortiq): a two-minute voice note takes about 4 s.
```

- [ ] **Step 3: The old spec**

In `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md`, after the `- **Status:** …` line, add (with
today's date from `date -u +%F`):
```markdown
- **Superseded (the server):** by `2026-11-29-gigaam-cpu-cortiq-design.md` from <today>: cortiq on the CPU. The
  clients, URL and model name of this design are unchanged.
```
and after the last bullet of §10 (`- **A recognizer per agent:** two copies of the model on the card or in RAM for no
gain.`), add:
```markdown
- **Weighed on 2026-11-29, after this design shipped:** GigaAM's Triton example, Triton's OpenAI frontend, Whisper on
  TensorRT-LLM, Triton's vLLM backend and cortiq on the GPU, all rejected; and cortiq on the CPU, which replaced this
  server. See `2026-11-29-gigaam-cpu-cortiq-design.md` §2 and §11.
```

- [ ] **Step 4: Check and commit**

```bash
docker compose -f stacks/duowave.yaml config --quiet && docker compose -f stacks/hermes.yaml config --quiet && echo valid
git diff --stat
git add stacks/duowave.yaml stacks/hermes.yaml docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md
git commit -q -F - <<'EOF'
docs(gigaam): recognition is on the CPU now

DuoWave's and Hermes's headers give the CPU timings; the GPU design is
marked superseded and points at the alternatives weighed since.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```
Expected: `valid` (the compose files may need their secret files to exist; if `config` fails only on a missing
secret or env file, that is not this change: check with `git stash` that master fails the same way, then continue).

### Task 12: PR B

- [ ] **Step 1: Push and open it**

```bash
git push -q -u origin feat/gigaam-cortiq-switch
cat > /tmp/claude-scripts/cmf/pr-b.md <<'EOF'
Second of two PRs: `gigaam-server` now runs `ghcr.io/salekseev/gigaam-cortiq:0.9.21` (published by #<PR A>) on silverstone's CPU instead of the PyTorch server on the RTX A400. DuoWave and Hermes change nothing: same name, port 8770, network and model name.

Design: `docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md` §5-§9.

**Measured on silverstone with this image** (<date>, CMF_THREADS <choice>; spec §7's limits: 4 s median ≤ 0.30 s, 124 s ≤ 6 s, the 14 transcripts identical, peak RAM ≤ 600 MiB):
<paste the three lines and the CHOICE line of /tmp/claude-scripts/cmf/gate-result.txt>

**Changes**
- `stacks/gigaam.yaml`: the new image; `CMF_GPU=0`; `CMF_MLOCK=1` with `ulimits: memlock: -1` (the 248 MiB model file locked in memory; silverstone has no swap); no GPU reservation, no models volume; `start_period` 30 s.
- `gigaam-image.yml`: the build fails unless the stack runs the tag it publishes.
- `renovate.json`: the cortiq manager also moves the stack's tag; docker tag lookups of `gigaam-cortiq` are off, and the old `gigaam-server` rule is gone.
- Comments in `duowave.yaml` and `hermes.yaml`; the GPU design is marked superseded.

**After merge** Portainer redeploys `gigaam-server` (about 15 s). Rollback: revert this PR; the GPU image and its models directory are kept for a week.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
EOF
```
Fill the four `<…>` placeholders in `/tmp/claude-scripts/cmf/pr-b.md` from PR A's number, today's date and
`gate-result.txt` (real values only), then:
```bash
grep -n '<' /tmp/claude-scripts/cmf/pr-b.md || echo "no placeholders left"
gh pr create --head feat/gigaam-cortiq-switch --base master \
  --title "feat(gigaam): run the shared recognizer on the CPU with cortiq" --body-file /tmp/claude-scripts/cmf/pr-b.md
```
Expected: `no placeholders left`, then the PR URL. `link_pull_request` it, then `watch_pull_request`.

- [ ] **Step 2: CI passes**

Expected: the `gigaam / build` job passes its tag check and the smoke test; `ci` green.

- [ ] **Step 3 `[USER]`: Merge PR B**

Ask the user to merge. Unwatch the PR after it is merged.

---

## Part D — after the switch (§8, §9)

### Task 13: The server and the card

- [ ] **Step 1: Redeployed and healthy**

```bash
ssh -o ConnectTimeout=8 silverstone.local 'sudo -n docker inspect gigaam-server --format "{{.Config.Image}} {{.State.Health.Status}} started {{.State.StartedAt}}"; \
  pid=$(sudo -n docker inspect -f "{{.State.Pid}}" gigaam-server); grep -E "VmLck|VmRSS" /proc/$pid/status; \
  sudo -n docker logs gigaam-server 2>&1 | grep -c "mlock refused"' | tee /tmp/claude-scripts/cmf/after.txt
```
Expected: `ghcr.io/salekseev/gigaam-cortiq:0.9.21 healthy started 2026-…`; `VmLck` about 254000 kB; `0`. If the image
is still the old one a few minutes after the merge, Portainer has not redeployed: tell the user (Portainer's GitOps
update of the gigaam stack), do not redeploy it yourself.

- [ ] **Step 2: The card's memory is back**

```bash
ssh -o ConnectTimeout=8 silverstone.local 'nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader | while IFS=, read p m; do \
  c=$(grep -o "docker-[0-9a-f]\{12\}" /proc/$p/cgroup 2>/dev/null | head -1 | cut -c8-); \
  echo "$p$m $( [ -n "$c" ] && sudo -n docker inspect -f "{{.Name}}" $c 2>/dev/null || ps -o comm= -p $p)"; done; \
  nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader' | tee -a /tmp/claude-scripts/cmf/after.txt
```
Expected: no `/gigaam-server` line; total use about 600 MiB lower than the 2,354 MiB of 2026-11-29 (other processes
vary, so compare per process: Frigate, the two TEIs and the ffmpeg decoders should account for the rest).

- [ ] **Step 3: A request from the clients' network**

```bash
ssh -o ConnectTimeout=8 silverstone.local 'sudo -n docker run --rm --network shared-services -v /tmp/gigaam-check:/w:ro --entrypoint sh ghcr.io/salekseev/gigaam-cortiq:0.9.21 \
  -c "curl -fsS http://gigaam-server:8770/v1/models; echo; curl -fsS -F file=@/w/ru.wav -F model=gigaam-v4-rnnt http://gigaam-server:8770/v1/audio/transcriptions"'
```
Expected: `{"data":[{"id":"gigaam-v4-rnnt",…}]…}` and `{"text":"Алиса, включи музыку."…}`.

### Task 14: Retire the fork's builds

- [ ] **Step 1: Disable the fork's `vendor` workflow**

```bash
gh workflow disable vendor.yml -R salekseev/docker-gigaam-server
gh workflow list -R salekseev/docker-gigaam-server --all --json name,state --jq '.[] | "\(.state) \(.name)"'
```
Expected: the vendor workflow listed as `disabled_manually`. EvilFreelancer/docker-gigaam-server#6 stays open; the
fork's `feat/gigaam-v4` branch is its head and stays.

### Task 15: The voices (§8.3, §8.4)

- [ ] **Step 1 `[USER]`: At least nine voice commands to the speaker**

Ask the user to give the Yandex Station at least nine commands (a mix of music, questions and short commands), then:
```bash
since=$(ssh -o ConnectTimeout=8 silverstone.local 'sudo -n docker inspect gigaam-server --format "{{.State.StartedAt}}"' | cut -c1-19)
ssh -o ConnectTimeout=8 silverstone.local 'sudo -n sh -c "cat /mnt/spool/apps/data/duowave/sessions/*/*/events.jsonl"' \
  | jq -r --arg since "$since" 'select(.kind=="voiceTimeline" and .ts >= $since) | .summary | capture("asr (?<asr>[0-9]+)ms")?.asr // empty' \
  | sort -n | awk '{a[NR]=$1} END {if (NR) printf "utterances=%d  asr ms: min=%d median=%d p90=%d max=%d\n", NR, a[1], a[int((NR+1)/2)], a[int(NR*0.9)], a[NR]; else print "no utterances yet"}' \
  | tee -a /tmp/claude-scripts/cmf/after.txt
```
Expected: `utterances=` 9 or more and a median of 300 ms or less (179 ms on the GPU). Ask the user whether the
transcripts were right (what they said against what the speaker did). If the median is over 300 ms, report it with
the host's load (`uptime`) and offer the rollback (revert PR B).

- [ ] **Step 2 `[USER]`: One Hermes voice note**

Ask the user to send Hermes a voice note and say whether Hermes answered what was said. (cortiq does not log
requests, so the user's answer is the check.) Append the outcome to `/tmp/claude-scripts/cmf/after.txt`.

### Task 16: Clean up the trial

- [ ] **Step 1: The trial's leftovers**

```bash
docker image rm cmf-trial:0.9.21 gigaam-cortiq:test 2>&1 | tail -2
rm -rf /tmp/claude-scripts/cmf/pack-out /tmp/claude-review-repos/gigaam-v4-hf /tmp/claude-review-repos/cortiq-release
ssh -o ConnectTimeout=8 silverstone.local 'sudo -n docker image rm cmf-trial:0.9.21 2>&1 | tail -1; rm -rf /tmp/cmf-trial /tmp/gigaam-gate /tmp/gigaam-check; ls -d /tmp/cmf-trial /tmp/gigaam-check 2>&1'
```
Expected: the images untagged and deleted; `ls` reports both directories missing.

### Task 17: A week after PR B is merged

- [ ] **Step 1 `[USER]`: Confirm the GPU server is not coming back**

Ask the user whether to delete the GPU server's leftovers now. Only on a yes:

- [ ] **Step 2: Delete them**

```bash
ssh -o ConnectTimeout=8 silverstone.local 'ls -la /mnt/spool/apps/data/gigaam/models; sudo -n docker image ls --format "{{.Repository}}:{{.Tag}} {{.ID}} {{.Size}}" | grep -E "gigaam-server|duowave/asr|<none>"'
```
Show the list to the user, then delete the models directory and the images they agree to:
```bash
ssh -o ConnectTimeout=8 silverstone.local 'sudo -n rm -rf /mnt/spool/apps/data/gigaam/models && sudo -n rmdir /mnt/spool/apps/data/gigaam 2>/dev/null; sudo -n docker image rm ghcr.io/salekseev/gigaam-server:1.0.0-vendor'
```
Expected: the directory gone; the image untagged and deleted (add the other image IDs the user agreed to).
