# GigaAM v4 speech recognition on the CPU, with cortiq — Design Spec

- **Date:** 2026-11-29
- **Status:** Design approved 2026-11-29 (brainstormed section by section); written spec awaiting review.
- **Stack files:** `stacks/gigaam.yaml` (changed), `stacks/gigaam/` (new: Dockerfile, test clips),
  `.github/workflows/gigaam-image.yml` (new), `.github/workflows/ci.yml`, `renovate.json`; comments in
  `stacks/duowave.yaml` and `stacks/hermes.yaml`
- **Supersedes:** the server choice of `2026-11-28-gigaam-shared-stt-design.md` (EvilFreelancer's server from our fork,
  on the GPU). Its clients, URL and model name stay.
- **Superseded:** on 2026-12-02, by the GPU server of `2026-11-28-gigaam-shared-stt-design.md` again, from upstream's
  image. When a client hangs up mid-transcription, cortiq lets the next request run while the first still works,
  and the two crash its worker pool (infosave2007/cmf#212). DuoWave hangs up on an interim recognition at the end
  of many commands. The image build (`stacks/gigaam/`, `.github/workflows/gigaam-image.yml`) and its Renovate rules
  are removed; git history has them.
- **Author:** brainstormed with Claude Code
- **Host facts:** measured on silverstone on 2026-11-29, in a trial with throwaway containers (§2).

---

## 1. Goal & framing

The shared speech recognizer (`gigaam-server`, GigaAM v4 RNN-T, punctuated `e2e` head) runs on silverstone's RTX A400
and holds 604 MiB of its 4 GiB. That memory is wanted for a local decision model for Hindsight
(`hindsight-ai/hs-decide-1-flash`, a Qwen3.5-0.8B fine-tune, 853 M parameters, 1,627 MiB of BF16 weights) on vLLM,
which does not fit beside everything else today.

Goal: **serve the same model on silverstone's CPU, with [cortiq](https://github.com/infosave2007/cmf) (Rust, Apache-2.0)
instead of PyTorch, at comparable speed, and give the card's 604 MiB back.** DuoWave and Hermes keep the URL
`http://gigaam-server:8770/v1` and change nothing.

The decision model is a separate spec, written after this one ships: it measures vLLM's real use of the card and picks
BF16 or 8-bit weights.

Decisions taken while brainstorming:

| Question | Decision |
|---|---|
| Which runtime on the CPU? | **cortiq** (§2); gigastt still caps v4 at 30 s (§11) |
| Where does the binary come from? | **Upstream's prebuilt Linux release**, pinned by its SHA-256 (release assets can be replaced) |
| Where does the model come from? | **Packed in our build** from Sber's `ai-sage/GigaAM-v4` at a pinned commit; it reproduces the author's published file byte for byte |
| Service name, port, model name | **Unchanged**: `gigaam-server`, 8770, `gigaam-v4-rnnt` |
| Swap-out of the model | **`CMF_MLOCK=1`** with `ulimits: memlock: -1` |
| Threads | **Measured** before the switch (§7) |
| Rollout | **Two PRs**: the image first, then the stack |

## 2. Measurements (2026-11-29)

All on silverstone (Xeon W-2235, 6 cores / 12 threads; RTX A400) with the same script and clips: 12 cuts of a 4 s
Russian command (1.07–3.82 s, synthesized), the 4 s clip itself, a 1.5 s English clip and a 124 s note (synthesized,
recognized badly by both servers, so it times the work and checks the cutting, not accuracy). Requests over HTTP, one
at a time, as DuoWave sends them.

| | gigaam-server, GPU | cortiq, GPU (trial) | cortiq, CPU |
|---|---:|---:|---:|
| 12 short cuts | 0.12–0.17 s | 0.021–0.032 s | 0.09–0.28 s, growing with length (~0.10 s at 1 s, ~0.24 s at 3.8 s) |
| 4 s clip | 0.14–0.17 s | 0.030–0.033 s | 0.20–0.25 s at load 4.4; 0.21–0.32 s at load 7 |
| 124 s note | 2.6–2.8 s | 1.04–1.06 s | 3.7–4.4 s |
| Card memory | 604 MiB | 1,250 MiB | none |
| RAM | ~1.58 GiB | — | 432 MiB |

- **Transcripts:** all 14 short clips are identical across the three, punctuation included.
- **cortiq on the GPU is rejected** (§11): it uploads the encoder as 32-bit floats (about 900 MiB) and has no setting
  to keep it smaller, so it would cost more of the card, not less.
- **`CMF_GIGAAM_DENSE=1`** (unpacked weight copies) gave no gain on the CPU and took 1.3 GiB of RAM.
- **Memory locking:** silverstone has no swap, so only the mapped model file can be dropped under memory pressure.
  `CMF_MLOCK=1` with the memlock limit raised locked 248 MiB (the whole file, `VmLck`) with no warning; alternating
  locked and unlocked runs were equally fast.
- **Load:** the CPU path slows as the host gets busier (the other services keep the load average at 4–7); the GPU
  path barely does. This is the main cost of the move.
- **Model provenance:** `cortiq convert --quant q8_2f` of Sber's files at `ai-sage/GigaAM-v4` commit
  `180301a192bb45bc2b2ca122e0d4aab24ffe7a96` produced `caf9653d0010e17a3d37cc6436765c741762d0049894712a2dce2c87a1d9d4f2`,
  the hash of the author's `GigaAM-v4-rnnt-q8_2f.cmf`, in 0.9 s.
- **Caveat:** the trial binary was our own build (CUDA feature, 16 codegen units, no LTO). The release binary is built
  with upstream's profile (thin LTO, one unit) and should be as fast or faster; §7 re-measures it before the switch.

cortiq's published accuracy on real Russian speech (8-bit file against Sber's PyTorch code, same clips): word error rate
4.93 % against 4.96 % on Golos Farfield, 14.15 % against 14.19 % on Golos Crowd, 4.29 % against 4.27 % on Russian
LibriSpeech.

## 3. The image

`ghcr.io/salekseev/gigaam-cortiq:<cortiq version>`, first `0.9.21`, from `stacks/gigaam/Dockerfile`.

**Build stage** (`ubuntu:26.04`, plus curl and ca-certificates):

1. Download `cortiq-x86_64-unknown-linux-gnu.tar.gz` from the release `${CORTIQ_VERSION}` (`ARG CORTIQ_VERSION=v0.9.21`, the release tag)
   and check it against `ARG CORTIQ_SHA256` (`332e46c6…`, GitHub's own digest of the asset), then unpack the binary.
   The pin is the check: release assets can be replaced, and so can the `.sha256` published beside the tarball.
   Sber's files (step 2) come first in the Dockerfile, so a cortiq bump keeps their ~490 MB layer cached.
2. Download Sber's six files from `https://huggingface.co/ai-sage/GigaAM-v4/resolve/${GIGAAM_HF_COMMIT}/`
   (`ARG GIGAAM_HF_COMMIT=180301a192bb45bc2b2ca122e0d4aab24ffe7a96`) and check them against sums in the Dockerfile:

   | file | sha256 |
   |---|---|
   | `config.json` | `05bc09964ee47e29c1e926ef01d70978e3d686d102f1ca0324067bead88682ca` |
   | `model.safetensors` | `2c38690c38edbd9dfc2190f1a2dacdcfbea2a692078457fc145a6034c031840a` |
   | `vad.safetensors` | `fd8dfeba717992416d7f76689977c4ae9e9cc99737c1853ed625355b9f2bf692` |
   | `vad_config.json` | `a2668614c2e0f8385115b6676c10c4cc02eb105bec4b4982582c56838c4b1141` |
   | `e2e_tokenizer.model` | `f547bcb38e071694ef1ddb25d9d40c86b4ab88cd0b16ab9fd52f27dd52c48e39` |
   | `raw_tokenizer.model` | `dcbe2598d1b374065091832970593a06065d498a43fbb1787de73e180d0556bc` |

3. `cortiq convert --model <dir> --output gigaam-v4-rnnt.cmf --quant q8_2f`. The output's hash is printed, not
   pinned: a new cortiq may pack differently, and the smoke test (§4) judges the result.

**Final stage** (`ubuntu:26.04`, the release's build host: upstream builds on GitHub's `ubuntu-latest`, now 26.04, and the binary needs its glibc 2.43): ffmpeg and curl
(`--no-install-recommends`), the binary at `/usr/local/bin/cortiq`, the model at `/models/gigaam-v4-rnnt.cmf`, a
non-root user, and `ENTRYPOINT ["cortiq", "serve", "/models/gigaam-v4-rnnt.cmf", "--host", "0.0.0.0", "--port", "8770"]`. The bind address is pinned: cortiq's default host is 0.0.0.0, but loopback for some file kinds, and a loopback default would cut the clients off while the smoke test (which calls from inside the container) still passed. The file name
makes `/v1/models` list `gigaam-v4-rnnt` (cortiq takes the id from the file name: the trial's
`GigaAM-v4-rnnt-q8_2f.cmf` was listed as `GigaAM-v4-rnnt-q8_2f`). The image is
885 MB: the base 102 MB, curl and ffmpeg 449 MB (mostly ffmpeg's hard dependencies: SDL, Mesa, LLVM), the binary 74 MB and the model 260 MB, against 4.5 GB for the GPU image. It carries its own OCI labels (title, description, source, version).

## 4. Workflow and smoke test

`.github/workflows/gigaam-image.yml`, on the pattern of `codex-lb-image.yml`:

- **Triggers:** push to master on `stacks/gigaam/**` or the workflow itself (a change to `stacks/gigaam.yaml` alone has nothing to build); `workflow_call` from
  `ci.yml` for pull requests (a `gigaam` output in `changes`, a calling job, listed in `ci.needs`); `workflow_dispatch`.
- **Tag:** read from `ARG CORTIQ_VERSION` in the Dockerfile, without its `v`. From PR B on, the build fails unless `stacks/gigaam.yaml`
  runs `ghcr.io/salekseev/gigaam-cortiq:<that version>`.
- **Every run** builds and loads the image and runs the smoke test; **only master** pushes, after the test. Pull requests may merge without being up to date, so master's tree can be a combination no pull request ran. Pull requests do not write the build cache (only they could read it), and a manual run on another branch does not push.

The smoke test runs the image on the runner's CPU with `--network none`, `CMF_GPU=0`, `CMF_MLOCK=1` and
`--ulimit memlock=-1:-1`, and fails unless:

1. `/healthz` answers `"status":"ok"` within 60 s, and `/v1/models` lists exactly `gigaam-v4-rnnt`;
2. `stacks/gigaam/test/ru.wav` comes back exactly `Алиса, включи музыку.` (asked as DuoWave asks: `response_format=json`, `language=ru`), and `en.wav` contains `music`;
3. an OGG/Opus copy of `ru.wav`, made with the image's own ffmpeg, comes back the same (Hermes sends OGG);
4. `response_format=verbose_json` with `timestamp_granularities[]=word` returns `words` that DuoWave keeps: a non-empty `word`, numeric `start` and `end`, `end >= start`;
5. a 62 s file made of `ru.wav` and silence comes back in more than one segment, all five copies are heard, and its last word ends within 4 s of
   the file's end (the last copy's speech ends 2.1 s before it), so the voice-activity cutting works;
6. the container's log has no `mlock refused`, and `VmLck` is over 200 MB.

`ru.wav` (4 s, 16 kHz) and `en.wav` (1.5 s, 22.05 kHz) are the synthesized clips used in §2.

## 5. Stacks and Renovate

### 5.1 `stacks/gigaam.yaml`

The service keeps its name, network and health check; the image, environment and limits change:

```yaml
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
```

Gone: the `deploy:` GPU reservation, `GIGAAM_*`, `PYTORCH_CUDA_ALLOC_CONF`, `TORCH_CUDNN_V8_API_DISABLED` and the
models volume. `CMF_THREADS` is set from §7's measurement, and left out if that picks the default (all 12
threads). The header comment is rewritten for cortiq on the CPU, with §2's numbers.

### 5.2 Clients

No change to DuoWave or Hermes. DuoWave sends WAV with `model` and, when set, `language` and `prompt` (cortiq
ignores all three), and reads `text`, `words` and, if present, `language` (cortiq sends none; DuoWave then uses the
language it asked for).
When `/models` lists one model, DuoWave shows that name in its logs only. The header comments of `stacks/duowave.yaml`
and `stacks/hermes.yaml` are updated: recognition is on the CPU, a 4 s command takes about 0.25 s.

### 5.3 Renovate

- One custom manager, `depName` `infosave2007/cmf`, datasource `github-release-attachments`, matching
  `ARG CORTIQ_VERSION=v…` (the release tag: the datasource looks releases up by tag name) with `ARG CORTIQ_SHA256=` on
  the next line in `stacks/gigaam/Dockerfile` (it finds the asset by its current digest and gives the new release's),
  and the tag without the `v` in `stacks/gigaam.yaml`, so one PR moves all three. PR A adds the Dockerfile half; PR B
  adds the stack half.
- A package rule for it: `minimumReleaseAge: "7 days"`. Upstream releases every day or two; the repo's Monday schedule
  already limits PRs to one a week. It accepts only plain `vX.Y.Z` tags.
- The rule that makes each new `ghcr.io/salekseev/gigaam-server` tag a reviewed PR is replaced by one disabling docker
  tag lookups for `ghcr.io/salekseev/gigaam-cortiq` (a tag exists only after the bump is merged), as for codex-lb and
  nod.
- The tag is mutable, as for the repo's other images: a base-image digest bump, a `GIGAAM_HF_COMMIT` bump or a change to the smoke test rebuilds and re-pushes the same `<version>` tag. The running container keeps its image until the stack redeploys, and reverting such a change does not bring the earlier image back (its inputs are pinned, so a rebuild comes close).
- For a bump, Renovate reads the new digest from upstream's `.sha256` (replaceable, like the tarball); its PR carries a note to check that digest against GitHub's own digest of the asset.
- `GIGAAM_HF_COMMIT` is bumped by hand.

## 6. Card budget

| Process | Now (MiB) | After (MiB) |
|---|---:|---:|
| Frigate (embeddings 756, detector 128) | 884 | 884 |
| gigaam-server | 604 | 0 |
| Hindsight embedder (TEI) | 318 | 318 |
| Hindsight reranker (TEI) | 286 | 286 |
| three ffmpeg decoders | 216 | 216 |
| **Used, of 4,094** | **2,354** | **~1,750** |

About 2,340 MiB free afterwards, against about 1,740 now. Whether `hs-decide-1-flash` fits in it, and in which
precision, is the next spec's question.

## 7. Rollout

**PR A — the image.** `stacks/gigaam/` (Dockerfile, `test/smoke.sh`, `test/ru.wav`, `test/en.wav`), `gigaam-image.yml` without the stack
tag check, the `ci.yml` wiring, and the Dockerfile half of the Renovate manager with its age rule. Merging publishes
`gigaam-cortiq:0.9.21`; the stack still runs the GPU server. Portainer redeploys about 15 s after a merge, so the image
must exist before any stack points at it.

**Measurement gate, before PR B.** Pull the image PR A published onto silverstone (what PR B will deploy) and run the
trial script against it (`--network none`, as in the trial), with `CMF_THREADS` unset (all 12 threads), 6 and 4, the
three in turn and then all three again, so a change in the host's load does not favour one of them. A setting passes
only if all hold:

| Check | Limit |
|---|---|
| 4 s command, median of its 20 runs | ≤ 0.30 s |
| 124 s note, all four runs | ≤ 6 s |
| 14 short clips | identical to today's GPU transcripts |
| Peak RAM (`VmHWM`) | ≤ 600 MiB |

Of the settings that pass, PR B takes the one with the fewest threads whose 4 s median is within 10 % of the best.
If no setting passes, stop and report; the GPU server stays.

**PR B — the switch.** `stacks/gigaam.yaml` (§5.1), the workflow's tag check, the stack half of the Renovate manager,
the rule turning off tag lookups of `gigaam-cortiq` (replacing the `gigaam-server` rule), the `duowave.yaml` and `hermes.yaml` comments, and in `2026-11-28-gigaam-shared-stt-design.md` a
"superseded by" line plus §11's alternatives added to its §10. Merging redeploys `gigaam-server` on the CPU; DuoWave
and Hermes keep their URL.

## 8. Verification after PR B

1. `gigaam-server` is healthy and runs `gigaam-cortiq:0.9.21`; its `VmLck` is about 248 MiB and its log has no
   `mlock refused`.
2. `nvidia-smi` lists no `gigaam-server` process; the card's use is about 600 MiB lower.
3. DuoWave: after at least 9 voice commands from the user, the gateway's logged recognition time has a median
   ≤ 0.30 s (179 ms on the GPU, 2026-11-29) and the transcripts are right.
4. Hermes: one voice note from the user is transcribed.

## 9. Rollback & cleanup

- **Rollback:** revert PR B. Portainer redeploys the GPU image (`gigaam-server:1.0.0-vendor`, still in ghcr.io) with its
  models directory, which stays on disk for a week. DuoWave and Hermes need nothing.
- **When PR B is merged:** disable the `vendor` workflow of the fork `salekseev/docker-gigaam-server`. The fork stays as
  the head of EvilFreelancer/docker-gigaam-server#6, which stays open.
- **A week after:** delete `/mnt/spool/apps/data/gigaam/models` and the GPU images on silverstone.
- **After §8's checks:** delete the trial's leftovers: the `cmf-trial` images here and on silverstone,
  `/tmp/cmf-trial` and `/tmp/gigaam-check` on silverstone.

## 10. Risks

| Risk | Handling |
|---|---|
| One maintainer (2,379 of 2,381 commits), a release every day or two, GigaAM a small corner of a large runtime | Pinned version; Renovate waits 7 days and the smoke test gates every bump; rollback is a revert |
| Release assets can be replaced (`v0.9.21`'s tarball and `.sha256` are not immutable) | The tarball is pinned by SHA-256 in the Dockerfile, so a different binary fails the build; Renovate proposes version and digest together in a reviewed PR |
| The CPU path slows when the host is busy (Frigate, Plex software transcodes, other services) | Measured at loads 4–7 (§2); the gate's limits leave room; the GPU image stays available for a week |
| Long voice notes take about 1.5× longer (4 s for 2 min) | Accepted: Hermes answers after an LLM call anyway |
| A new cortiq packs the model differently or changes the API | The smoke test checks transcripts, formats, segments and `/v1/models` on every bump |
| Locking silently refused (logged, not fatal) | `ulimits` in the stack; the smoke test and §8 check the log and `VmLck` |
| OGG from Hermes needs ffmpeg | In the image; checked by the smoke test (§4, check 3) and in §8 |
| No `language` in cortiq's `verbose_json` | DuoWave uses the language it asked for (§5.2) |
| A newer `ubuntu-latest` at upstream raises the binary's glibc again | The smoke test runs the binary on every bump; move the base image to match |
| cortiq handles no SIGTERM; as PID 1 it ignores `docker stop` (10.2 s, then a kill) | `init: true` in the stack (§5.1) |
| A cortiq bump's merge redeploys the stack (Portainer, ~15 s) before CI has pushed the new tag (~5–10 min) | The pull fails and the running container stays; codex-lb, hermes and nod share this. Check the first bump's redeploy (§8) and redeploy by hand if Portainer does not retry |

## 11. Rejected alternatives

- **cortiq on the GPU:** 5× faster than our server (0.03 s per command) but 1,250 MiB on the card, twice the PyTorch
  server's, because the CUDA backend expands the encoder to 32-bit floats. Revisit if it gains 16-bit weights on CUDA
  (about 0.8 GB).
- **Building cortiq from source in CI:** control over features, but upstream's profile compiles its 20 MB engine crate
  on one thread (likely 30–60 min per build), and it is their code either way.
- **The author's packed model file** from `infosave/GigaAM-v4-cmf`: identical today, but ties us to their Hugging Face
  repository, and our own packing stays matched to the cortiq version in the image.
- **gigastt v2.23.0** (CPU-first, now published): v4 only in 32-bit precision with a separately provisioned oneMKL
  runtime, server files capped at 30 s, voice-activity cutting only for the plain-words head from its CLI or Rust API
  (up to 120 s), no 8-bit v4. Still watched.
- **GigaAM's Triton example** (`triton_scripts/`): Triton's own protocol with raw samples, text only (no segments or
  word timings), TensorRT plans to build on the serving GPU; it speeds up the part that was already fast.
- **Triton's OpenAI-compatible frontend:** chat, completions, embeddings and models only; no `/v1/audio/transcriptions`.
- **Whisper on Triton's TensorRT-LLM backend:** Triton's protocol again (`WAV`, `WAV_LENS`, `TEXT_PREFIX` over gRPC),
  text only, and Whisper rather than GigaAM.
- **Triton's vLLM backend:** vLLM has no GigaAM, and the backend takes only `text_input` and `image`.

## 12. Out of scope

`hs-decide-1-flash` on vLLM (the next spec); the as-built section of `2026-11-28-gigaam-shared-stt-design.md` (separate
work); asking cortiq upstream for 16-bit weights on CUDA (offered, not requested); Multilingual-v2; streaming
recognition.
