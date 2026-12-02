# Shared GigaAM v4 speech recognition, from our fork of docker-gigaam-server — Design Spec

- **Date:** 2026-11-28
- **Status:** Design approved 2026-11-28 (brainstormed section by section); written spec awaiting review.
- **Superseded (the server), then restored:** cortiq on the CPU (`2026-11-29-gigaam-cpu-cortiq-design.md`) served from
  2026-11-30 to 2026-12-02. It crashed when a client hung up mid-transcription and the next request came at once
  (infosave2007/cmf#212), so this design's server came back, now from upstream's image: `evilfreelancer/gigaam-server`
  1.0.1 took our v4 support (EvilFreelancer/docker-gigaam-server#6), and the fork and its `vendor` workflow are gone.
  The clients, URL and model name are unchanged.
- **Stack files:** `stacks/gigaam.yaml` (new), `stacks/duowave.yaml` and `stacks/hermes.yaml` (changed); a new fork
  `salekseev/docker-gigaam-server` with its own `vendor` workflow
- **Author:** brainstormed with Claude Code
- **Host facts:** checked on silverstone on 2026-11-28 unless marked *(verify)*.

---

## 1. Goal & framing

Two agents on silverstone need speech recognition: DuoWave (the Yandex Station gateway, `stacks/duowave.yaml`) and
Hermes (`stacks/hermes.yaml`), which has none configured today. Nod would be third, but it cannot use a custom
recognition server, so it is out of scope. Both should hear Russian and English. GigaAM v4 (Sber, MIT) recognizes both
and was released on 2026-11-27 (GigaAM `e9bbf2e`).

Goal: **one GigaAM v4 server on silverstone's GPU, behind an OpenAI-compatible `/v1/audio/transcriptions`, used by
DuoWave and Hermes.** It replaces DuoWave's own recognizer (`duowave-asr`, upstream's `asr-cuda` image, which since #249
recognizes on the CPU). The server is [EvilFreelancer/docker-gigaam-server](https://github.com/EvilFreelancer/docker-gigaam-server)
(MIT, FastAPI), built from our fork with v4 support added, and that patch is offered upstream.

This supersedes §5 ("CUDA recognition") of `2026-11-28-duowave-vendor-images-design.md`. The DuoWave gateway's own
pipeline (fork `salekseev/duowave`, `vendor` workflow) is unchanged.

Decisions taken while brainstorming:

| Question | Decision |
|---|---|
| Which server? | **EvilFreelancer's docker-gigaam-server, forked**, v4 added by us and offered upstream |
| gigastt (Rust/ONNX) instead? | **Not now; watched** (§10): its v4 is unreleased, needs an Intel MKL runtime pinned to one toolchain, and caps v4 audio at 30 s |
| speaches instead? | **No**: waits on onnx-asr v4 and a GigaAM backend of our own in a much larger codebase |
| Who uses it? | **DuoWave and Hermes**; `duowave-asr` is removed |
| Where does it run? | **The GPU** (RTX A400), with the CPU as a fallback on the same image |
| Which model? | **`v4_rnnt`, punctuated head (`e2e`)**, served as `gigaam-v4-rnnt` |
| Authentication | **None**: internal network, no host port (`GIGAAM_API_KEY` can turn it on later) |

## 2. The fork, `salekseev/docker-gigaam-server`

### 2.1 Branches

A GitHub fork of `EvilFreelancer/docker-gigaam-server`, set up the way `salekseev/duowave` is (see that spec, §2):

- **`vendor`** is the default branch, so the scheduled workflow runs. Its history is upstream's newest release tag
  (today `v1.0.0`, upstream's only release), then the commits that add the pipeline (§2.3, §2.5), then our patches
  (today: v4 support, §2.2). It is force-pushed on every refresh.
- **`feat/gigaam-v4`** is based on upstream `main` (`10bb60d`, 2026-11-18; it differs from `v1.0.0` only by a CUDA 12.6
  workflow and its docs) and is the branch of the upstream PR (§6). Its commit is cherry-picked onto `vendor`.

### 2.2 The v4 patch

GigaAM's v4 RNNT is a **dual-head** model (`GigaAMDualASR`): `_decode` returns one result list per head,
`{"e2e": [...], "raw": [...]}`, where `e2e` has punctuation and capitals and `raw` has neither. Upstream's
`gigaam/asr.py` `_decode_chunks` unpacks `for text, words in model._decode(...)`, which only fits single-head models.

The patch, kept as small as the change needs:

1. **`gigaam/asr.py`:** when `_decode` returns a dict, take its `e2e` list; single-head models are unchanged.
2. **Pin:** `GIGAAM_REF` from `559d88d` to `e9bbf2e` in `gigaam/Dockerfile` (the CUDA image) only. Between the two
   commits are four upstream commits. Everything `asr.py` uses still has the same shape at `e9bbf2e`:
   `load_model(name, fp16_encoder, device, download_root)`, `AudioDataset(items, tokenizer=None)` with
   `AudioDataset.collate -> (wavs, lengths)`, `forward(wav, lengths)`, `model._device`/`model._dtype`,
   `gigaam.preprocess.load_audio`/`SAMPLE_RATE`. GigaAM needs `torch>=2.6`; the image has 2.10.0.
   `gigaam/Dockerfile.xpu` stays on `559d88d` (decided in Task 2's review): from `e9bbf2e` on, GigaAM puts the
   encoder in fp16 and autocasts only on CUDA (at `559d88d`, on any device but the CPU), so the Intel image would
   silently run in fp32, and we have no Arc card to check it. The patched `asr.py` works with both pins.
3. **Tests, upstream's way** (its `AGENTS.md`): a focused `unittest` first, failing for the intended reason, with a
   mocked dual-head model in the existing ASR test support (no torch, no checkpoints); then the change; then the whole
   suite (`python3 -m unittest discover -s tests -v`, `requirements-test.txt`).
4. **README** (Russian, like the file): `v4_rnnt` among the models, served as `gigaam-v4-rnnt`, Russian and English.

Not changed: the default model (`v3_e2e_rnnt`), model aliases, error envelopes, chunking, serialization. One effect
of the pin to state in the PR: GigaAM's own short names (`rnnt`, `e2e_rnnt`, `ctc`, `e2e_ctc`, `ssl`) now mean v4,
so `GIGAAM_MODELS=e2e_rnnt` would switch to v4; the full names (`v3_e2e_rnnt`, upstream's default) are unaffected.
Because GigaAM changed about 3.9k lines between the pins (encoder, audio loading), the default `v3_e2e_rnnt` is also
run for real once before the PR (Task 4). Not added:
Multilingual-v2 (needs its language wiring and its own testing; gigastt's benchmark measured 7.7 GiB peak for it),
choosing the `raw` head.

### 2.3 `.github/workflows/vendor.yml`

Copied from `salekseev/duowave` with its planner (`.github/vendor/plan.sh`, which already matches plain `vX.Y.Z`
tags, and `plan_test.sh`): daily schedule plus `workflow_dispatch` (`ref`, `publish`), no `push` trigger,
`concurrency: vendor`, `bash -eo pipefail`, only `vendor` publishes, the image is pushed only after every check and the
branch token, an issue on a failed rebase or a missing base. Upstream is `https://github.com/EvilFreelancer/docker-gigaam-server.git`;
the image is `ghcr.io/salekseev/gigaam-server`, tagged `<upstream version>-vendor` (today `1.0.0-vendor`), labelled
with `org.opencontainers.image.revision`. What differs from DuoWave's:

- **Tests:** Python 3.12, `pip install -r requirements-test.txt`, `python -m unittest discover -s tests -v` instead
  of `cargo test`.
- **Build:** context `./gigaam`, file `gigaam/Dockerfile`, no build arguments (CUDA 12.8 wheels), `load: true`. The
  runner frees disk space first, as upstream's own workflow does, for the torch wheels.
- **Smoke test** instead of the version check. GitHub's runners have no GPU, so the built image runs with
  `GIGAAM_DEVICE=cpu GIGAAM_MODELS=v4_rnnt`. The checkpoint (~486 MB from Sber's CDN) is kept in `actions/cache`
  under a key with the md5 that the built image's GigaAM expects for it (read from the image, so a new pin with a
  new checkpoint never restores a stale file). After `/health` reports `ok` with `gigaam-v4-rnnt`, these must pass:
  - espeak-ng "Алиса, включи музыку" (WAV): `json` text contains `музык`;
  - espeak-ng "Turn on the music": text contains `music`;
  - a ~60 s clip of espeak-ng sentences with pauses: `verbose_json` with `duration` over 50 s, at least two segments
    and word timestamps on the whole clip's timeline (the last word after 30 s), which proves the silero split path.
    It checks structure, not accuracy: GigaAM v3 and v4 alike, on either pin, hear espeak-ng's longer Russian
    sentences poorly (found while building the smoke test; upstream's untouched v1.0.0 gives the same text);
  - `stream=true` on the short phrase ends with a `transcript.text.done` whose text contains `музык`.

  Every request has a time limit and the smoke step has its own timeout; the builder's layer copy is pruned after
  the build to leave the runner disk for the image.

### 2.4 Upstream's workflows in the fork

`build-and-push.yml` (Docker Hub on `v*` tags; needs upstream's secrets) and `docker-cuda126.yml` (on pushes to `main`)
are disabled, and every publishing run disables any workflow a rebase brings, as in DuoWave's fork.

### 2.5 Token

The branch push uses octo-sts (installed for every `salekseev` repository) with
`.github/chainguard/vendor.sts.yaml`: subject in GitHub's immutable form
`repo:salekseev@100800/docker-gigaam-server@<repository id>:ref:refs/heads/vendor` (the id is read once the fork
exists), permissions `contents: write`, `workflows: write`, `metadata: read`.

## 3. The image

`ghcr.io/salekseev/gigaam-server:<version>-vendor` is upstream's own CUDA Dockerfile, unchanged except for the pin:
`python:3.12-slim`, ffmpeg, torch/torchaudio 2.10.0 from the cu128 index, GigaAM at `e9bbf2e`, silero-vad, uvicorn on
port 8770, `GIGAAM_DEVICE=cuda` by default. About 4.5 GB (upstream's `1.0.0-cuda` is 4.52 GB). The same image runs on
the CPU with `GIGAAM_DEVICE=cpu`; torch's CUDA wheels work there. Weights are not baked in: GigaAM downloads `v4_rnnt`
into `GIGAAM_CACHE_DIR` on the first start. The first publish creates the GHCR package; it must be made public once
*(verify whether it already is)* so Portainer pulls without credentials.

## 4. Stacks

### 4.1 `stacks/gigaam.yaml` (new)

One service, `gigaam-server` (container name = host name):

- `image: ghcr.io/salekseev/gigaam-server:1.0.0-vendor@sha256:<digest>`, `restart: unless-stopped`;
- environment: `GIGAAM_DEVICE: cuda`, `GIGAAM_MODELS: v4_rnnt`, `GIGAAM_CACHE_DIR: /models`,
  `GIGAAM_BATCH_SIZE: "2"` (§5), `PYTORCH_CUDA_ALLOC_CONF: expandable_segments:True` (as upstream's compose);
- volume `/mnt/spool/apps/data/gigaam/models:/models` (created once with `install -d`; the image runs as root);
- network `shared-services` (external), **no published port**;
- the GPU as DuoWave's recognizer had it: `deploy.resources.reservations.devices` (`nvidia`, `count: 1`, `[gpu]`);
- healthcheck as upstream's compose: `curl -fsS http://127.0.0.1:8770/health | grep -q '"status":"ok"'`, interval
  30 s, timeout 5 s, retries 10, `start_period: 180s`.

The header records what the server is, the fork and its pipeline, this spec, who uses it, the GPU budget (§5), and
how to fall back to the CPU (`GIGAAM_DEVICE: cpu`, drop the `deploy` block). A Portainer Git stack `gigaam` is created
once by hand, with GitOps auto-update like the other stacks.

Server behavior the clients rely on: one request at a time (one lock around each request); audio up to 22 s
(`GIGAAM_MAX_CHUNK_S`) goes to the model whole, longer audio is cut at pauses by silero-vad into pieces of up to 22 s;
uploads up to 1 GB; ffmpeg decodes any format (WAV from DuoWave, OGG/Opus from Telegram); `language` and `prompt` are
accepted; `json`, `text`, `srt`, `vtt`, `verbose_json` with word timestamps; `GET /v1/models`, `GET /health`
(`{"status","models","device"}`). Inference runs on the event loop's thread pool (`asyncio.to_thread`), so threads
are reused across requests (§9).

### 4.2 `stacks/duowave.yaml`

- Remove the `asr` service, the `hear` network and the gateway's membership in it; the gateway is already on
  `shared-services`.
- Gateway environment: `ASR_BASE_URL: http://gigaam-server:8770/v1`, `ASR_MODEL: gigaam-v4-rnnt`. DuoWave's default
  `ASR_TIMEOUT_MS` (8 s) stays.
- Rewrite the header's recognition paragraphs (the CPU stopgap from #249 goes away) to point at `stacks/gigaam.yaml`.

DuoWave's client sends a 16 kHz mono WAV, `response_format=json`, the household's language and an optional prompt; its
word-timing calls use `verbose_json` with word timestamps; it reads `GET /models` and checks `/health` next to the base
URL. The server accepts all of these. Stack 36 has no GitOps auto-update: it needs **Pull and redeploy** by hand.

### 4.3 Hermes (`stacks/hermes.yaml`)

No compose change: `hermes-gateway` is already on `shared-services`. Recognition is configured once in
`/opt/data/config.yaml`, like the other one-time settings listed in the stack header, which gains these lines:

```
docker exec hermes-gateway hermes config set stt.enabled true
docker exec hermes-gateway hermes config set stt.provider openai
docker exec hermes-gateway hermes config set stt.openai.base_url http://gigaam-server:8770/v1
docker exec hermes-gateway hermes config set stt.openai.model gigaam-v4-rnnt
docker exec hermes-gateway hermes config set stt.openai.api_key unused
```

Why each: the provider defaults to `local` (today `stt.local.model: base`); a key must be in the config, because a key
from the environment (`VOICE_TOOLS_OPENAI_KEY`/`OPENAI_API_KEY`) is paired with OpenAI's own URL and the configured
base URL is ignored, and without any key Hermes accepts only loopback, RFC-1918 and `.local`/`.lan`/`.internal` hosts;
the server ignores the value. No language is set (`stt.openai.language`, `stt.language`, environment): v4 hears
Russian and English by itself. The exact key names and whether Hermes needs a restart are checked against the running
version *(verify)*. Hermes uploads the original file and splits only by size (25 MB) for a custom model, so long voice
notes reach the server whole, which splits them.

### 4.4 Renovate (`renovate.json`)

- The `duowave` group rule loses `ghcr.io/duowaveai/duowave/asr-cuda` and keeps the gateway, still never automerged.
- New rule for `ghcr.io/salekseev/gigaam-server`: never automerged, like the DuoWave gateway (our own build).

### 4.5 CI

`scripts/check-duowave-versions.sh` and the `ci.yml` job `duowave` (with its path filter line and its place in the
final job's `needs`) are removed: with no `asr-cuda`, there is no pair to keep in step.

## 5. GPU budget

RTX A400, 4,094 MiB, driver 580.173.02 (CUDA 13.0), Ampere, so the cu128 wheels run on it.

| On the card, 2026-11-28 | MiB |
|---|---|
| Frigate (embeddings manager 768, detector 128, three ffmpeg decoders 65 + 65 + 86) | 1,112 |
| Hindsight's two embedding servers (318 + 286) | 604 |
| Not attributed to a process | 40 |
| **In use** | **1,756** |
| v4 RNNT on CUDA, measured in DuoWave's recognizer (Task 13/15 records) | 576–622 |
| **Expected with the shared server** | **~2.3 GiB, ~1.7 GiB left** for Plex transcodes and long notes |

Long audio is recognized in batches of `GIGAAM_BATCH_SIZE` pieces of up to 22 s (upstream's default is 8), and
PyTorch keeps its peak reserved. A batch of 2 bounds that peak; the measured peak during a 2-minute note (§8)
decides whether 2 stays. Host RAM matters too: 62 GB with about 10 GB available; the server's RAM is about the same on
the GPU as on the CPU, and removing `duowave-asr` frees about as much.

## 6. Upstream PRs

1. **v4 support** (§2.2), from `feat/gigaam-v4` to `EvilFreelancer/docker-gigaam-server` `main`: the tests, the README,
   and evidence from a real run (the CI smoke test on the CPU, `v3_e2e_rnnt` run locally at the new pin, and
   silverstone's GPU latency and memory). The PR says why the XPU image keeps its pin, and that the short names now
   mean v4. It asks whether a CPU image in upstream's build matrix (`TORCH_INDEX` CPU index) would be welcome; that
   would be a second PR only if he wants it.
2. **Only if §8 shows it:** if a request on a pool thread that is new to CUDA pays the ~300 ms cost measured in
   DuoWave's server, the fix is one inference worker thread (as in duowaveai/duowave#4), patched on `vendor` and
   offered upstream.

When upstream merges and releases, the daily rebase drops our commit or stops on a conflict and opens an issue.

## 7. Cutover & rollback

1. Fork, `vendor` with the pipeline and the patch; the first publishing run; the package made public.
2. **Stacks PR A:** `stacks/gigaam.yaml`, the Renovate rule, the Hermes header lines. After merge: create the data
   directory (optionally copy DuoWave's cached `asr-cache/gigaam/v4_rnnt.ckpt` into it to skip the download), create
   the Portainer stack `gigaam`, check it (§8 server checks).
3. **Hermes:** the one-time `hermes config set` lines; voice-note checks.
4. **Stacks PR B:** the DuoWave switch (§4.2), Renovate group and CI guard removal. After merge: **Pull and redeploy**
   `duowave`; voice checks.
5. The upstream PR (§6), with the measured numbers.

Rollback: DuoWave by reverting PR B (its `asr` service returns as it was); the server to the CPU with
`GIGAAM_DEVICE: cpu` and no `deploy` block, same image; Hermes by `hermes config set stt.provider local`.

## 8. Verification

- **Fork:** the planner tests, upstream's unit tests and the smoke test pass in the `vendor` run; the image's
  `org.opencontainers.image.revision` is `vendor`'s HEAD.
- **Server on silverstone:** healthy; `/health` shows `["gigaam-v4-rnnt"]` and `cuda`; `nvidia-smi` shows its process
  and the total; from a throwaway container on `shared-services`, the short WAV ten times in a row: first and later
  latencies recorded (the later ones near GPU speed, not ~300 ms more), then a 2-minute clip: its time and the peak
  memory on the card.
- **DuoWave:** the three voice checks from the vendor-images rollout (Task 14), and the gateway's recognition times
  (`asrDone - asrStart`) over at least nine utterances, compared with the CPU numbers recorded before (median 344 ms
  for v3 on the CPU).
- **Hermes:** a short Russian voice note, a short English one, and one of about 2 minutes are transcribed.
- **Resources:** `duowave-asr` is gone; the server's RAM and the card's total are recorded.

## 9. Risks

| Risk | Mitigation |
|---|---|
| The card fills up (Plex transcodes, Frigate, a long note) and a request fails | Batch of 2, expandable segments, peak measured; Hermes retries once on a 5xx; fall back to the CPU on the same image |
| CUDA's per-thread cost reappears | Pool threads are reused; measured in §8; one worker thread if needed (§6.2) |
| A request waits behind another (one at a time) | On the GPU a 2-minute note should take a second or two (estimated from 42 ms per 4 s; measured in §8); DuoWave's 8 s timeout covers it |
| GigaAM internals move again | Pinned commit; the smoke test runs the real model before anything is published |
| Sber's CDN is slow or down | Only the first start and a CI cache miss download; the stack keeps its cached copy |
| Upstream does not merge | We carry a small patch on a quiet repository; a conflict opens an issue and stacks keeps the current image |
| Upstream rewrites history or stops releasing | The planner fails and opens an issue; the current image keeps running |
| GitHub disables the fork's schedule after 60 days without repository activity (likely: upstream has one release and `vendor` is pushed only on a change) | Accepted, as in the DuoWave fork (whose review dropped a keep-alive): GitHub emails before it disables; re-enable `vendor` on the Actions page. A new upstream release waits until then |
| A refresh that rebases cleanly but fails upstream's tests or the smoke test | No issue is opened (only tag and rebase failures open one, as in the DuoWave fork); GitHub's failure email reports it; the current image keeps running |
| DuoWave's latency gets worse (HTTP plus ffmpeg decode) | Measured against the recorded numbers; rollback by reverting PR B |
| The 4.5 GB image | Pulled once per release; silverstone has the disk |

## 10. Rejected alternatives, and when to revisit gigastt

- **Fork [gigastt](https://github.com/ekhodzitsky/gigastt)** (Rust, ONNX Runtime, very active). Rejected for now: v4 is
  opt-in FP32 CPU only, needs a build with the `v4-mkl` feature and an Intel MKL 2024.2 runtime whose bridge must
  match pinned bytes (built with Ubuntu 26.04's GCC `15.2.0-16ubuntu1`, needing glibc 2.43); its v4 bundle comes only
  from the unpublished v2.23.0 release; in v4 mode it rejects audio over 30 s, `language`, `prompt` and
  `verbose_json`, and has no authentication. **Revisit when** its published image carries v4 and its server accepts
  v4 audio over 30 s. Moving would be a stack change; DuoWave would then need `ASR_LANGUAGE` blank and would lose word
  timings unless gigastt serves them.
- **speaches** with a GigaAM backend on onnx-asr: waits for onnx-asr's v4, and the backend would be ours to carry in a
  much larger project.
- **DuoWave's own `asr-cuda` image as the shared server:** WAV only, truncates at 24 s, and pays CUDA's per-thread cost
  on every request.
- **The CPU:** about 5× slower (222 ms against 42 ms for a 4 s command), which also makes requests wait longer behind
  each other.
- **A recognizer per agent:** two copies of the model on the card or in RAM for no gain.
- **Weighed on 2026-11-29, after this design shipped:** GigaAM's Triton example, Triton's OpenAI frontend, Whisper on
  TensorRT-LLM, Triton's vLLM backend and cortiq on the GPU, all rejected; and cortiq on the CPU, which replaced this
  server until 2026-12-02 (see Status). See `2026-11-29-gigaam-cpu-cortiq-design.md` §2 and §11.

## 11. Out of scope

Nod (no custom recognition server); Home Assistant (later through `wyoming_openai`, which needs its own design for how
Home Assistant reaches it); Multilingual-v2; text-to-speech; an API key; a weekly check of gigastt's releases (offered
separately).
