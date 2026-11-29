# Shared GigaAM v4 speech recognition — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One GigaAM v4 server on silverstone's GPU, built from our fork of EvilFreelancer's docker-gigaam-server,
serves `/v1/audio/transcriptions` to DuoWave and Hermes, and replaces DuoWave's own recognizer.

**Architecture:** In the fork `salekseev/docker-gigaam-server`, the default branch `vendor` holds upstream's newest
release plus a pipeline and our v4 patch. A daily workflow rebases it, runs upstream's tests and a smoke test with the
real model, and publishes `ghcr.io/salekseev/gigaam-server:<version>-vendor`. In stacks, `stacks/gigaam.yaml` runs it
on `shared-services` with the GPU; DuoWave and Hermes point at `http://gigaam-server:8770/v1`.

**Tech Stack:** GitHub Actions (octo-sts, docker/build-push-action, actions/setup-python, actions/cache), Bash, Python
3.12 `unittest`, FastAPI, PyTorch + GigaAM, espeak-ng, Docker Compose, Renovate, GHCR, Portainer on TrueNAS
(silverstone), NVIDIA RTX A400.

**Spec:** `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md`. Section numbers below (§) refer to it.

---

## Ground rules for whoever executes this

- **Repositories:**
  - The fork's clone: `~/src/github.com/salekseev/docker-gigaam-server` (created in Task 1), remotes `origin` =
    `salekseev/docker-gigaam-server`, `upstream` = `EvilFreelancer/docker-gigaam-server`.
  - The DuoWave fork's clone `~/src/github.com/salekseev/duowave` (exists): the source of the pipeline files.
  - Stacks worktree for PR A: `~/src/github.com/salekseev/stacks-gigaam-stt`, branch `feat/gigaam-shared-stt`, which
    already holds the spec commit. PR B gets its own worktree (Task 14).
- **silverstone** is `ssh silverstone.local`; `sudo -n` works there without a password (Docker needs it). Never print
  secret files, `.env` contents or tokens. Print only the `stt:` section of Hermes's `config.yaml`.
- **`[USER]`** marks a step only the user can do: a GitHub settings page, a Portainer button, merging a PR, sending a
  voice note or speaking to the speaker. Stop and ask for it. Do not work around it.
- **Commits** end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. PR bodies end with
  `🤖 Generated with [Claude Code](https://claude.com/claude-code)`. Link every PR you open with `link_pull_request`.
- **Waiting:** no `sleep` loops in the foreground. Watch a workflow run with
  `gh run watch <id> -R <repo> --exit-status --interval 60` as a background command and wait on it with
  `t3_background_wait`; for PR checks use `watch_pull_request`.
- **Records** of each verification go to `/tmp/claude-scripts/gigaam/` (create it); the last task copies them into
  the spec.
- **Downloaded third-party code** (the review clones under `/tmp/claude-review-repos/`) is never run. The fork is
  code the user asked us to build and run.
- **Starting state (2026-11-28):** stacks `master` is `9ef39f9`; `duowave-asr` (upstream `asr-cuda:0.20.0`,
  `GIGAAM_DEVICE: cpu` since #249) serves DuoWave; Hermes has no recognition configured; upstream
  `EvilFreelancer/docker-gigaam-server` has one release, `v1.0.0`, and `main` at `10bb60d`.

## File map

| Repository | File | Responsibility |
|---|---|---|
| fork | `gigaam/asr.py` (modify) | Take the `e2e` head when a dual-head model decodes |
| fork | `tests/test_asr_streaming.py` (modify) | The dual-head test |
| fork | `gigaam/Dockerfile` (modify) | `GIGAAM_REF` → `e9bbf2e` (the XPU Dockerfile keeps `559d88d`, spec §2.2) |
| fork | `README.md` (modify) | `v4_rnnt` among the checkpoints (Russian) |
| fork | `.github/vendor/plan.sh`, `plan_test.sh` (create, copied) | Release planner and its tests |
| fork | `.github/vendor/smoke.sh` (create) | Runs the built image on the CPU with the real v4 model |
| fork | `.github/vendor/long-ru.ssml` (create) | ~70 s of Russian sentences with pauses for the long-audio check |
| fork | `.github/workflows/vendor.yml` (create) | Refresh: rebase, test, build, smoke, publish, push, workflows off, issues |
| fork | `.github/chainguard/vendor.sts.yaml` (create) | octo-sts trust policy for the branch push |
| fork | `gigaam/main.py`, `tests/test_inference_thread.py` (only if Task 12 runs) | One inference thread |
| stacks | `stacks/gigaam.yaml` (create) | The shared server |
| stacks | `renovate.json` (modify) | Rule for `gigaam-server`; later the `duowave` rule loses `asr-cuda` |
| stacks | `stacks/hermes.yaml` (modify, header only) | The one-time `stt` settings |
| stacks | `stacks/duowave.yaml` (modify) | No `asr`, points at `gigaam-server` |
| stacks | `scripts/check-duowave-versions.sh` (delete), `.github/workflows/ci.yml` (modify) | The obsolete version guard |
| stacks | `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md` (modify, last task) | As-built record |

---

## Part A — the fork

### Task 1: Fork and clone

- [ ] **Step 1: Fork on GitHub**

```bash
gh repo fork EvilFreelancer/docker-gigaam-server --clone=false
gh api repos/salekseev/docker-gigaam-server --jq '"\(.full_name) id=\(.id) fork=\(.fork) parent=\(.parent.full_name)"'
```
Expected: `salekseev/docker-gigaam-server id=<number> fork=true parent=EvilFreelancer/docker-gigaam-server`. Note the
id; Task 4 uses it.

- [ ] **Step 2: Clone with both remotes**

```bash
mkdir -p /tmp/claude-scripts/gigaam
git clone --quiet https://github.com/salekseev/docker-gigaam-server.git ~/src/github.com/salekseev/docker-gigaam-server
cd ~/src/github.com/salekseev/docker-gigaam-server
git remote add upstream https://github.com/EvilFreelancer/docker-gigaam-server.git
git fetch --quiet --tags upstream
git log -1 --format='%h %s' upstream/main
git tag -l 'v*'
```
Expected: `10bb60d Merge pull request #5 from tanat74/main` (if upstream moved, note the new head) and `v1.0.0`.

- [ ] **Step 3: A test environment outside the repository** (upstream's `.gitignore` has `/venv/`, not `.venv`)

```bash
cd ~/src/github.com/salekseev/docker-gigaam-server
python3 -m venv /tmp/gigaam-venv
/tmp/gigaam-venv/bin/pip install --quiet -r requirements-test.txt
/tmp/gigaam-venv/bin/python -m unittest discover -s tests 2>&1 | tail -3
```
Expected: `Ran 63 tests` and `OK`.

### Task 2: The v4 patch, upstream's way (§2.2)

**Files:** Modify `tests/test_asr_streaming.py`, `gigaam/asr.py:231-234`, `gigaam/Dockerfile:23`, `README.md`
(after the "Есть и другие чекпойнты" paragraph).

**As done (2026-11-28):** commit `fc7c97a feat(gigaam): serve v4 checkpoints from their e2e head`. The review changed
four things against the steps below: `gigaam/Dockerfile.xpu` keeps `559d88d` (from `e9bbf2e` on, GigaAM uses fp16
only on CUDA, so Intel Arc would silently run fp32); the README paragraph adds that v4 is in the NVIDIA images only
(the XPU image's GigaAM has no `v4_*` names); the `raw` head's fake word times differ from `e2e`'s (0.15/0.45,
0.25/0.55) so the timing assertion tells the heads apart; the commit title is conventional, like upstream's, and its
body explains the XPU pin.

- [ ] **Step 1: Branch from upstream's main**

```bash
cd ~/src/github.com/salekseev/docker-gigaam-server
git switch -c feat/gigaam-v4 upstream/main
```

- [ ] **Step 2: Write the failing test**

In `tests/test_asr_streaming.py`, add this class right after `class FakeModel` (after its `_decode`):

```python
class FakeDualHeadModel(FakeModel):
    """GigaAM v4: one result list per head, `e2e` (punctuated) and `raw`."""

    def _decode(self, *_args):
        return {
            "e2e": [
                ("Первый.", [SimpleNamespace(text="Первый.", start=0.1, end=0.4)]),
                ("Second.", [SimpleNamespace(text="Second.", start=0.2, end=0.5)]),
            ],
            "raw": [
                ("первый", [SimpleNamespace(text="первый", start=0.1, end=0.4)]),
                ("second", [SimpleNamespace(text="second", start=0.2, end=0.5)]),
            ],
        }
```

and this method in `AsrStreamingTests`, right after `test_decode_stops_sending_segments_when_cancelled`:

```python
    def test_dual_head_model_is_decoded_from_its_e2e_head(self):
        engine = self.asr.AsrEngine.__new__(self.asr.AsrEngine)
        engine.batch_size = 2
        with patch.object(self.asr, "DataLoader", FakeDataLoader):
            decoded = engine._decode_chunks(
                FakeDualHeadModel(), FakeWave(), [(0.0, 1.0), (1.0, 2.0)], word_timestamps=True
            )
        self.assertEqual([segment.text for segment in decoded], ["Первый.", "Second."])
        self.assertEqual(decoded[1].words[0].text, "Second.")
        self.assertEqual(decoded[1].words[0].start, 1.2)
```

- [ ] **Step 3: Run it and see it fail for the right reason**

Run: `/tmp/gigaam-venv/bin/python -m unittest tests.test_asr_streaming -v 2>&1 | tail -8`
Expected: `test_dual_head_model_is_decoded_from_its_e2e_head ... ERROR` with
`ValueError: too many values to unpack (expected 2)` (the loop unpacks the dict's key `"e2e"`).

- [ ] **Step 4: The change in `gigaam/asr.py`**

Replace

```python
            encoded, encoded_len = model.forward(wav_pad, wav_lens)
            for text, words in model._decode(
                encoded, encoded_len, wav_lens, word_timestamps
            ):
```

with

```python
            encoded, encoded_len = model.forward(wav_pad, wav_lens)
            decoded = model._decode(encoded, encoded_len, wav_lens, word_timestamps)
            # Dual-head checkpoints (v4_rnnt) decode every head; e2e is the punctuated one.
            if isinstance(decoded, dict):
                decoded = decoded["e2e"]
            for text, words in decoded:
```

- [ ] **Step 5: Run the focused test, then the whole suite**

```bash
/tmp/gigaam-venv/bin/python -m unittest tests.test_asr_streaming -v 2>&1 | tail -4
/tmp/gigaam-venv/bin/python -m unittest discover -s tests 2>&1 | tail -3
```
Expected: the new test `ok`; then `Ran 64 tests` and `OK`.

- [ ] **Step 6: Pin GigaAM at the commit that has v4**

```bash
sed -i 's/559d88d6b72541412743929f633a6ae7c9950b85/e9bbf2e773eedd217c6f0d3b89b9728c41332b7d/' gigaam/Dockerfile gigaam/Dockerfile.xpu
grep -n 'ARG GIGAAM_REF' gigaam/Dockerfile gigaam/Dockerfile.xpu
```
Expected: both lines end in `e9bbf2e773eedd217c6f0d3b89b9728c41332b7d`.

- [ ] **Step 7: README**

In `README.md`, after the paragraph that starts `Есть и другие чекпойнты, это` and ends `модель выбирается полем
`model`.`, add one empty line and:

```markdown
Чекпойнт GigaAM v4 `v4_rnnt` (отдаётся как `gigaam-v4-rnnt`) распознаёт русскую и английскую
речь. У него две головы, `e2e` и `raw`, и сервер берёт текст из `e2e`, с пунктуацией и
заглавными буквами.
```

- [ ] **Step 8: Commit**

```bash
git add gigaam/asr.py tests/test_asr_streaming.py gigaam/Dockerfile gigaam/Dockerfile.xpu README.md
git commit -q -F - <<'EOF'
Serve GigaAM v4 checkpoints from their e2e head

GigaAM v4 (v4_rnnt) is a dual-head model: GigaAMDualASR._decode returns
{"e2e": [...], "raw": [...]}, and _decode_chunks unpacked it as a list
of (text, words). Take the punctuated e2e head; single-head models are
unchanged. Pin GigaAM at e9bbf2e, the first commit with v4 checkpoints.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git log -1 --format='%h %s'
```
Record the short SHA: it is cherry-picked in Task 4 and becomes the upstream PR in Task 17.

### Task 3: Start `vendor` with the release planner

**Files:** Create `.github/vendor/plan.sh`, `.github/vendor/plan_test.sh` (copied from the DuoWave fork).

- [ ] **Step 1: Branch from the release**

```bash
cd ~/src/github.com/salekseev/docker-gigaam-server
git switch -c vendor v1.0.0
```

- [ ] **Step 2: Copy the planner and point it at this spec**

```bash
mkdir -p .github/vendor
git -C ~/src/github.com/salekseev/duowave fetch --quiet origin
git -C ~/src/github.com/salekseev/duowave show origin/vendor:.github/vendor/plan.sh > .github/vendor/plan.sh
git -C ~/src/github.com/salekseev/duowave show origin/vendor:.github/vendor/plan_test.sh > .github/vendor/plan_test.sh
chmod +x .github/vendor/plan.sh .github/vendor/plan_test.sh
sed -i 's|docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md §2.2|docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §2.3|' .github/vendor/plan.sh
grep -n 'Design:' .github/vendor/plan.sh
```
Expected: `# Design: salekseev/stacks, docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §2.3.`

- [ ] **Step 3: Its tests pass here**

Run: `bash .github/vendor/plan_test.sh`
Expected: ten `ok   ` lines, no `FAIL`, exit 0.

- [ ] **Step 4: Commit**

```bash
git add .github/vendor/plan.sh .github/vendor/plan_test.sh
git commit -q -F - <<'EOF'
Plan each vendor refresh from upstream's release tags.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 4: The refresh workflow, its smoke test and token policy

**Files:** Create `.github/vendor/long-ru.ssml`, `.github/vendor/smoke.sh`, `.github/workflows/vendor.yml`,
`.github/chainguard/vendor.sts.yaml`.

**As done (2026-11-28):** the files below, then the review's hardening, amended into the pipeline commit (the fork is
the source of truth for the final text): the long clip checks `words > 0` instead of `> 20` (GigaAM hears espeak-ng's
long Russian sentences poorly on both pins, `task04-espeak-finding.txt`); a "Free the builder's disk" step after the
build; the model cache key comes from the image (`gigaam._MODEL_HASHES["v4_rnnt"]`); `timeout-minutes: 30` on the
smoke step; in `smoke.sh` an absolute models dir, the trap before `docker run`, `--max-time` on every curl, an
explicit readiness timeout, and the SSE response captured before it is checked, with its final text checked for
`музык`.

- [ ] **Step 1: The long clip's text**

Create `.github/vendor/long-ru.ssml`:

```xml
<speak>
Сегодня утром я проснулся рано и выпил чашку крепкого кофе.<break time="1000ms"/>
Потом я вышел на улицу и пошёл пешком до станции метро.<break time="1000ms"/>
В вагоне было много людей, и мне пришлось стоять всю дорогу.<break time="1000ms"/>
На работе меня ждали три письма и одно срочное совещание.<break time="1000ms"/>
После обеда мы обсуждали план на следующую неделю.<break time="1000ms"/>
Вечером я зашёл в магазин и купил хлеб, сыр и яблоки.<break time="1000ms"/>
Дома я приготовил ужин и позвонил своим родителям.<break time="1000ms"/>
Мы говорили о погоде, о книгах и о предстоящем отпуске.<break time="1000ms"/>
Потом я посмотрел новый фильм, который мне посоветовал друг.<break time="1000ms"/>
Фильм оказался длинным, но очень интересным.<break time="1000ms"/>
Перед сном я прочитал несколько страниц из любимой книги.<break time="1000ms"/>
Завтра будет новый день, и я надеюсь, что он будет хорошим.<break time="1000ms"/>
Утром нужно не забыть позвонить в банк.<break time="1000ms"/>
А ещё надо записаться к врачу на следующую среду.<break time="1000ms"/>
В выходные мы поедем за город к друзьям.<break time="1000ms"/>
Там мы будем гулять по лесу и жарить шашлыки.
</speak>
```

Check its length: `espeak-ng -m -v ru -s 150 -w /tmp/long.wav -f .github/vendor/long-ru.ssml && ffprobe -v error -show_entries format=duration -of csv=p=0 /tmp/long.wav`
Expected: between 55 and 90 (seconds). If it is under 55, the pauses were not honored: check `espeak-ng --version`
supports SSML (`-m`) and fix before going on.

- [ ] **Step 2: The smoke test**

Create `.github/vendor/smoke.sh`:

```bash
#!/usr/bin/env bash
# Runs the built image on the CPU with the real GigaAM v4 checkpoint and checks what stacks relies on: the model is
# served as gigaam-v4-rnnt, it hears Russian and English, and audio longer than one chunk (22 s) is cut at pauses.
#
#   smoke.sh <image> <models dir>    the models dir is GIGAAM_CACHE_DIR; the checkpoint downloads there once
#
# Needs docker, curl, jq and espeak-ng. Design: salekseev/stacks,
# docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §2.3.
set -euo pipefail

image=${1:?usage: smoke.sh <image> <models dir>}
models=${2:?usage: smoke.sh <image> <models dir>}
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
name=gigaam-smoke-$$
url=http://127.0.0.1:8770

mkdir -p "$models"
docker run -d --name "$name" -p 127.0.0.1:8770:8770 \
  -e GIGAAM_DEVICE=cpu -e GIGAAM_MODELS=v4_rnnt -e GIGAAM_CACHE_DIR=/models \
  -v "$models:/models" "$image" >/dev/null
cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then docker logs --tail 50 "$name" >&2 || true; fi
  docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# The first start downloads the checkpoint (~486 MB); allow 15 minutes.
for _ in $(seq 180); do
  if curl -fsS "$url/health" 2>/dev/null | jq -e '.status == "ok"' >/dev/null 2>&1; then break; fi
  if [ "$(docker inspect -f '{{.State.Running}}' "$name")" != true ]; then echo "the server exited" >&2; exit 1; fi
  sleep 5
done
health=$(curl -fsS "$url/health")
echo "health: $health"
jq -e '.status == "ok" and .models == ["gigaam-v4-rnnt"] and .device == "cpu"' <<<"$health" >/dev/null

espeak-ng -v ru -s 150 -w "$work/ru.wav" 'Алиса, включи музыку.'
espeak-ng -v en -s 150 -w "$work/en.wav" 'Turn on the music.'
espeak-ng -m -v ru -s 150 -w "$work/long.wav" -f "$here/long-ru.ssml"

transcribe() {  # <file> <response_format>
  curl -fsS "$url/v1/audio/transcriptions" -F "file=@$1" -F model=gigaam-v4-rnnt -F "response_format=$2"
}

ru=$(transcribe "$work/ru.wav" json | jq -r .text)
echo "ru: $ru"
grep -qi 'музык' <<<"$ru"

en=$(transcribe "$work/en.wav" json | jq -r .text)
echo "en: $en"
grep -qi 'music' <<<"$en"

# Structure, not accuracy: GigaAM hears espeak-ng's long Russian sentences poorly (v3 and v4 alike), so check that the
# clip is split into segments and that the words of later pieces sit on the whole clip's timeline.
long=$(curl -fsS "$url/v1/audio/transcriptions" -F "file=@$work/long.wav" -F model=gigaam-v4-rnnt \
  -F response_format=verbose_json -F 'timestamp_granularities[]=segment' -F 'timestamp_granularities[]=word')
jq -r '"long: \(.duration) s, \(.segments | length) segments, \(.words | length) words, last word ends at \(.words[-1].end) s"' <<<"$long"
jq -e '.duration > 50 and (.segments | length) >= 2 and (.words | length) > 0 and .words[-1].end > 30' <<<"$long" >/dev/null

# Streaming (SSE) finishes with the whole text.
curl -fsS -N "$url/v1/audio/transcriptions" -F "file=@$work/ru.wav" -F model=gigaam-v4-rnnt -F stream=true \
  | grep -q 'transcript.text.done'
echo "stream: done"
echo "smoke test passed"
```

Then: `chmod +x .github/vendor/smoke.sh && bash -n .github/vendor/smoke.sh && echo syntax ok`
Expected: `syntax ok`

- [ ] **Step 3: Prove the patched server locally with the real model**

Build the patched `gigaam/` directory straight from `feat/gigaam-v4` (it is identical to `v1.0.0`'s plus the patch:
upstream's `main` differs from `v1.0.0` only in a workflow and the README), with the CPU torch wheels, which are
smaller than CI's CUDA ones:

```bash
git archive feat/gigaam-v4:gigaam \
  | docker build --quiet --build-arg TORCH_INDEX=https://download.pytorch.org/whl/cpu -t gigaam-server:local-cpu -
bash .github/vendor/smoke.sh gigaam-server:local-cpu /tmp/gigaam-smoke-models 2>&1 | tee /tmp/claude-scripts/gigaam/task04-local-smoke.txt
```
Expected: the build takes a few minutes. The smoke test prints `health: {"status":"ok",
"models":["gigaam-v4-rnnt"],"device":"cpu"}`, a Russian line containing `музык`, an English line containing `music`,
`long: <more than 50> s, <2 or more> segments, <some> words, last word ends at <more than 30> s` (as done:
`62.09 s, 5 segments, 47 words, last word ends at 61.896 s`; the clip has 147 words, but GigaAM v3 and v4 alike,
on either pin, hear espeak-ng's longer Russian sentences poorly, see `task04-espeak-finding.txt`),
`stream: done`, and `smoke test passed`. The first run downloads the checkpoint into `/tmp/gigaam-smoke-models`
(root-owned: the container writes it). If v4 fails to load or decode here, stop: the pin or the patch is wrong, and CI
would fail the same way.

- [ ] **Step 3b: Upstream's default model at the new pin, once, for the upstream PR**

GigaAM changed about 3.9k lines between the pins, and the default `v3_e2e_rnnt` runs through them too:

```bash
docker run -d --name gigaam-v3-check -p 127.0.0.1:8771:8770 -e GIGAAM_DEVICE=cpu -e GIGAAM_MODELS=v3_e2e_rnnt \
  -e GIGAAM_CACHE_DIR=/models -v /tmp/gigaam-smoke-models:/models gigaam-server:local-cpu
# when `curl -fsS 127.0.0.1:8771/health` shows "ok" (the first start downloads ~449 MB):
espeak-ng -v ru -s 150 -w /tmp/ru.wav 'Алиса, включи музыку.'
espeak-ng -m -v ru -s 150 -w /tmp/long.wav -f .github/vendor/long-ru.ssml
curl -fsS 127.0.0.1:8771/v1/audio/transcriptions -F file=@/tmp/ru.wav -F model=gigaam | jq -r .text
curl -fsS 127.0.0.1:8771/v1/audio/transcriptions -F file=@/tmp/long.wav -F model=gigaam -F response_format=verbose_json \
  -F 'timestamp_granularities[]=segment' -F 'timestamp_granularities[]=word' \
  | jq -r '"\(.duration) s, \(.segments | length) segments, \(.words | length) words, last word ends at \(.words[-1].end) s"'
curl -fsS -N 127.0.0.1:8771/v1/audio/transcriptions -F file=@/tmp/ru.wav -F model=gigaam -F stream=true | grep -c 'transcript.text.done'
docker rm -f gigaam-v3-check
```
Expected: a text containing `музык`; more than 50 s, two or more segments, some words, the last word after 30 s; `1`
(as done: `62.09 s, 3 segments, 20 words, last word ends at 61.856 s`, the same text as upstream's v1.0.0 gives). Append the output to `/tmp/claude-scripts/gigaam/task04-local-smoke.txt` (`v3_e2e_rnnt:` first). It is
evidence for the upstream PR (Task 17), not a CI step.

- [ ] **Step 4: The workflow**

Create `.github/workflows/vendor.yml`:

```yaml
# Keeps `vendor` (this fork's default branch) on the newest upstream docker-gigaam-server release with our patches on
# top, tests them, and publishes the server as ghcr.io/salekseev/gigaam-server:<version>-vendor for salekseev/stacks.
#
# vendor = the newest upstream release + the commits that add this pipeline + our patches. A scheduled run builds only
# when upstream released, when nothing is published for the current version yet, or when `vendor` moved past the
# published image (a patch was added); a run started by hand always builds. There is no push trigger: this workflow's
# own force-push would start it again and publish a new digest each time.
#
# The image is pushed only after upstream's tests and a smoke test with the real v4 model passed and the branch token
# was granted, so a run that fails before the push publishes nothing. A patch that no longer applies opens an issue
# here; stacks keeps running the current image. Upstream's own workflows stay disabled in this fork: every publishing
# run disables any new one a rebase brings.
#
# Design: salekseev/stacks, docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md
name: vendor

on:
  schedule:
    - cron: '47 5 * * *'
  workflow_dispatch:
    inputs:
      ref:
        description: The branch to refresh (only `vendor` publishes)
        default: vendor
      publish:
        description: Push the image and the branch
        type: boolean
        default: true

concurrency:
  group: vendor
  cancel-in-progress: false

permissions:
  contents: read
  packages: write
  issues: write
  actions: write
  id-token: write

# bash -eo pipefail: a failing command piped into tee fails its step.
defaults:
  run:
    shell: bash

env:
  IMAGE: ghcr.io/salekseev/gigaam-server
  UPSTREAM: https://github.com/EvilFreelancer/docker-gigaam-server.git

jobs:
  refresh:
    runs-on: ubuntu-latest
    timeout-minutes: 90
    env:
      REF: ${{ inputs.ref || 'vendor' }}
      PUBLISH: ${{ github.event_name == 'schedule' || (inputs.publish && (inputs.ref || 'vendor') == 'vendor') }}
      GH_TOKEN: ${{ github.token }}
      GH_REPO: ${{ github.repository }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          ref: ${{ env.REF }}
          fetch-depth: 0
          persist-credentials: false

      - name: Test the planner
        run: bash .github/vendor/plan_test.sh

      - name: Fetch upstream's releases
        run: git fetch --quiet --force --tags "$UPSTREAM"

      - name: Upstream releases
        id: tags
        run: .github/vendor/plan.sh tags "$REF" | tee -a "$GITHUB_OUTPUT"

      - name: Login to GHCR
        uses: docker/login-action@8aa5831fb8d48d8f76594c7ddde61ae58019f550 # v4.8.0
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Anything to do?
        id: plan
        env:
          EVENT: ${{ github.event_name }}
          LATEST: ${{ steps.tags.outputs.latest }}
          BASE: ${{ steps.tags.outputs.base }}
          HEAD: ${{ steps.tags.outputs.head }}
        run: |
          published=$(docker buildx imagetools inspect "$IMAGE:${BASE#v}-vendor" --format '{{json .Image}}' 2>/dev/null \
            | jq -r '.config.Labels["org.opencontainers.image.revision"] // empty' || true)
          PUBLISHED=$published .github/vendor/plan.sh decide | tee -a "$GITHUB_OUTPUT"

      - name: Rebase onto the newest release
        id: rebase
        if: steps.plan.outputs.build == 'true' && steps.tags.outputs.latest != steps.tags.outputs.base
        env:
          LATEST: ${{ steps.tags.outputs.latest }}
          BASE: ${{ steps.tags.outputs.base }}
        run: |
          git config user.name 'github-actions[bot]'
          git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
          if ! git rebase --onto "$LATEST" "$BASE" "$REF"; then
            echo "commit=$(git log -1 --format='%h %s' REBASE_HEAD 2>/dev/null || echo unknown)" >> "$GITHUB_OUTPUT"
            git rebase --abort
            exit 1
          fi
          git log --oneline "$LATEST..$REF"

      - name: The rebased head
        id: head
        if: steps.plan.outputs.build == 'true'
        run: echo "sha=$(git rev-parse HEAD)" >> "$GITHUB_OUTPUT"

      - uses: actions/setup-python@6d4fd22b20465ccc0f7354476588e8df7c9ca0e0 # v7.1.0
        if: steps.plan.outputs.build == 'true'
        with:
          python-version: '3.12'

      - name: Upstream's tests, with our patches
        if: steps.plan.outputs.build == 'true'
        run: |
          python -m pip install --quiet -r requirements-test.txt
          python -m unittest discover -s tests -v

      - name: Free disk space for the torch wheels
        if: steps.plan.outputs.build == 'true'
        run: sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL

      - uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1
        if: steps.plan.outputs.build == 'true'

      # Built into the local daemon only; it is pushed further down, once the checks and the branch token are through.
      # Upstream's CUDA Dockerfile as it is: CUDA 12.8 torch wheels, which also run on the CPU.
      - name: Build the server
        if: steps.plan.outputs.build == 'true'
        uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
        with:
          context: ./gigaam
          file: gigaam/Dockerfile
          platforms: linux/amd64
          provenance: false
          load: true
          push: false
          tags: ${{ env.IMAGE }}:${{ steps.tags.outputs.version }}-vendor
          labels: |
            org.opencontainers.image.source=https://github.com/${{ github.repository }}
            org.opencontainers.image.revision=${{ steps.head.outputs.sha }}
            org.opencontainers.image.version=${{ steps.tags.outputs.version }}-vendor
          cache-from: type=gha,scope=gigaam
          cache-to: type=gha,scope=gigaam,mode=max,ignore-error=true

      # The v4 checkpoint (~486 MB from Sber's CDN), keyed by its md5 in GigaAM.
      - name: The model for the smoke test
        if: steps.plan.outputs.build == 'true'
        uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: ${{ runner.temp }}/models
          key: gigaam-v4_rnnt-af1027b4fa8b306c7aa1974e4b740fe0

      - name: espeak-ng for the smoke test
        if: steps.plan.outputs.build == 'true'
        run: sudo apt-get update -q && sudo apt-get install -yq --no-install-recommends espeak-ng

      - name: Smoke test with the real model, on the CPU
        if: steps.plan.outputs.build == 'true'
        env:
          VERSION: ${{ steps.tags.outputs.version }}
        run: .github/vendor/smoke.sh "$IMAGE:$VERSION-vendor" "$RUNNER_TEMP/models"

      - name: Token to push the branch
        id: sts
        if: steps.plan.outputs.build == 'true' && env.PUBLISH == 'true'
        uses: octo-sts/action@f603d3be9d8dd9871a265776e625a27b00effe05 # v1.1.1
        with:
          scope: ${{ github.repository }}
          identity: vendor

      - name: Publish the image
        if: steps.plan.outputs.build == 'true' && env.PUBLISH == 'true'
        env:
          VERSION: ${{ steps.tags.outputs.version }}
        run: docker push "$IMAGE:$VERSION-vendor"

      - name: Push the branch
        if: steps.plan.outputs.build == 'true' && env.PUBLISH == 'true'
        env:
          TOKEN: ${{ steps.sts.outputs.token }}
          OLD: ${{ steps.tags.outputs.head }}
        run: git push --force-with-lease="refs/heads/$REF:$OLD" "https://x-access-token:${TOKEN}@github.com/${GH_REPO}.git" "$REF:refs/heads/$REF"

      - name: Keep upstream's workflows off
        if: env.PUBLISH == 'true'
        run: |
          gh workflow list --all --json path,state \
            --jq '.[] | select(.state == "active" and .path != ".github/workflows/vendor.yml") | .path' \
            | while read -r path; do gh workflow disable "$(basename "$path")"; done

      - name: Close the issue
        if: steps.plan.outputs.build == 'true' && env.PUBLISH == 'true'
        env:
          VERSION: ${{ steps.tags.outputs.version }}
          SHA: ${{ steps.head.outputs.sha }}
        run: |
          gh issue list --state open --search 'in:title "vendor:"' --json number --jq '.[].number' \
            | while read -r number; do
                gh issue close "$number" --comment "Refreshed: published $IMAGE:$VERSION-vendor from $SHA."
              done

      - name: Open the issue
        if: failure() && (steps.tags.outcome == 'failure' || steps.rebase.outcome == 'failure')
        env:
          LATEST: ${{ steps.tags.outputs.latest }}
          COMMIT: ${{ steps.rebase.outputs.commit }}
          RUN: ${{ github.server_url }}/${{ github.repository }}/actions/runs/${{ github.run_id }}
        run: |
          if [ -n "$COMMIT" ]; then
            title="vendor: patches do not apply to $LATEST"
            body="Rebasing \`$REF\` onto $LATEST stopped at $COMMIT. Nothing was published. Run: $RUN"
          else
            title="vendor: no upstream release found under $REF"
            body="No upstream release tag is an ancestor of \`$REF\`. Nothing was published. Run: $RUN"
          fi
          number=$(gh issue list --state open --search "in:title \"$title\"" --json number,title \
            --jq ".[] | select(.title == \"$title\") | .number" | head -n 1)
          if [ -n "$number" ]; then
            gh issue comment "$number" --body "$body"
          else
            gh issue create --title "$title" --body "$body"
          fi
```

Check: `diff <(git -C ~/src/github.com/salekseev/duowave show origin/vendor:.github/workflows/vendor.yml) .github/workflows/vendor.yml | grep -c '^[<>]'`
Expected: a non-zero count; read the diff once to confirm the only differences are the header, the cron, `IMAGE`,
`UPSTREAM`, `timeout-minutes`, the Python test steps replacing Rust's, the disk clean-up, the build's
context, file and cache scope (and no build arguments), and the cache, espeak-ng and smoke steps replacing the
version check.

- [ ] **Step 5: The token policy**

```bash
mkdir -p .github/chainguard
id=$(gh api repos/salekseev/docker-gigaam-server --jq .id)
gh api repos/salekseev/docker-gigaam-server/actions/oidc/customization/sub 2>/dev/null || true
cat > .github/chainguard/vendor.sts.yaml <<EOF
# octo-sts: a short-lived token for .github/workflows/vendor.yml to force-push the rebased \`vendor\`. The built-in
# GITHUB_TOKEN cannot push changes to workflow files. Only runs on \`vendor\` (the default branch) qualify.
# This repository was created after GitHub's July 2026 change, so its OIDC subject is the immutable form
# repo:OWNER@OWNER_ID/REPO@REPO_ID (GET /repos/salekseev/docker-gigaam-server/actions/oidc/customization/sub).
issuer: https://token.actions.githubusercontent.com
subject: repo:salekseev@100800/docker-gigaam-server@${id}:ref:refs/heads/vendor

permissions:
  contents: write
  workflows: write
  metadata: read
EOF
cat .github/chainguard/vendor.sts.yaml | grep subject
```
Expected: `subject: repo:salekseev@100800/docker-gigaam-server@<the id from Task 1>:ref:refs/heads/vendor`.

- [ ] **Step 6: Commit the pipeline, then put the patch on top**

The patch is the last commit, as in the DuoWave fork, so when upstream merges it the rebase drops it cleanly:

```bash
git add .github/workflows/vendor.yml .github/vendor/smoke.sh .github/vendor/long-ru.ssml .github/chainguard/vendor.sts.yaml
git commit -q -F - <<'EOF'
Refresh vendor onto each upstream release and publish the server.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git cherry-pick <the SHA from Task 2, Step 8>
git log --oneline v1.0.0..vendor
bash .github/vendor/plan_test.sh | grep -c '^ok'
/tmp/gigaam-venv/bin/python -m unittest discover -s tests 2>&1 | tail -3
```
Expected: the cherry-pick applies cleanly (on a conflict in `README.md`, keep both texts). `git log` (newest first):
`Serve GigaAM v4 checkpoints from their e2e head`, `Refresh vendor onto each upstream release and publish the
server.`, `Plan each vendor refresh from upstream's release tags.` — exactly three commits. Then `10`, `Ran 64 tests`,
`OK`.

### Task 5: Fork settings and the first push

- [ ] **Step 1: Issues on, Actions allowed**

```bash
gh repo edit salekseev/docker-gigaam-server --enable-issues
gh api repos/salekseev/docker-gigaam-server --jq .has_issues
gh api repos/salekseev/docker-gigaam-server/actions/permissions --jq .enabled
```
Expected: `true` and `true`. If Actions is `false`:
`gh api -X PUT repos/salekseev/docker-gigaam-server/actions/permissions -F enabled=true -f allowed_actions=all`.

- [ ] **Step 2: Push `vendor` and the PR branch; `vendor` becomes the default**

```bash
cd ~/src/github.com/salekseev/docker-gigaam-server
git push -q -u origin vendor feat/gigaam-v4
gh repo edit salekseev/docker-gigaam-server --default-branch vendor
gh api repos/salekseev/docker-gigaam-server --jq .default_branch
```
Expected: `vendor`

- [ ] **Step 3: Upstream's workflows off**

```bash
gh workflow list -R salekseev/docker-gigaam-server --all --json path,state \
  --jq '.[] | select(.state == "active" and .path != ".github/workflows/vendor.yml") | .path' \
  | while read -r wf; do gh workflow disable -R salekseev/docker-gigaam-server "$(basename "$wf")"; done   # not `path`: zsh ties it to PATH
gh workflow list -R salekseev/docker-gigaam-server --all --json name,state --jq '.[] | "\(.state) \(.name)"'
```
Expected: `active vendor`; `Build and push images` and `Build GigaAM CUDA 12.6` are `disabled_manually`. If `vendor`
is not listed yet, list again a minute later. If GitHub says workflows are disabled on this fork, **`[USER]`**: open
https://github.com/salekseev/docker-gigaam-server/actions and confirm "I understand my workflows, go ahead and enable
them", then disable the two upstream workflows again with the loop above.

### Task 6: First run: publish `1.0.0-vendor`

- [ ] **Step 1: Start it by hand**

```bash
gh workflow run vendor.yml -R salekseev/docker-gigaam-server --ref vendor
gh run list -R salekseev/docker-gigaam-server --workflow vendor.yml --limit 1 --json databaseId,status --jq '.[0]'
```
If the list is still empty, list again; take the `databaseId` as `run`.

- [ ] **Step 2: Wait for it** (background: `gh run watch "$run" -R salekseev/docker-gigaam-server --exit-status --interval 60`)

Expected: success in 20 to 45 minutes; the torch layer dominates. On failure:
`gh run view "$run" -R salekseev/docker-gigaam-server --log-failed | tail -60`, fix, push `vendor`, run again.
"Token to push the branch" failing means octo-sts is not installed for this repository or the subject is wrong
(Task 4, Step 5).

- [ ] **Step 3: The run did the real thing**

```bash
gh run view "$run" -R salekseev/docker-gigaam-server --log | cut -f3- \
  | grep -E 'ok   |reason=|Ran [0-9]+ tests| OK$|health:| ru: | en: | long: | stream: |smoke test passed' | tee /tmp/claude-scripts/gigaam/task06-first-run.txt
```
Expected: ten planner `ok   ` lines; `reason=no 1.0.0-vendor image is published`; `Ran 64 tests` and `OK`;
`health: … "device":"cpu"`; the `ru:`, `en:`, `long:` lines as in Task 4, Step 3; `smoke test passed`.

- [ ] **Step 4 `[USER]`: Make the package public**

Open https://github.com/users/salekseev/packages/container/gigaam-server/settings. Under **Danger Zone → Change
visibility**, choose **Public** and confirm with the package name. (If it is already public, skip.)

- [ ] **Step 5: The published image is what it says; record its digest**

```bash
t=$(curl -s "https://ghcr.io/token?scope=repository:salekseev/gigaam-server:pull" | jq -r .token)
curl -s -o /dev/null -w 'anonymous tags/list: %{http_code}\n' -H "Authorization: Bearer $t" https://ghcr.io/v2/salekseev/gigaam-server/tags/list
docker buildx imagetools inspect ghcr.io/salekseev/gigaam-server:1.0.0-vendor --format '{{json .Image}}' \
  | jq -r '.config.Labels["org.opencontainers.image.revision"]'
git -C ~/src/github.com/salekseev/docker-gigaam-server fetch --quiet origin
git -C ~/src/github.com/salekseev/docker-gigaam-server rev-parse origin/vendor
curl -sI -H "Authorization: Bearer $t" \
  -H 'Accept: application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json' \
  https://ghcr.io/v2/salekseev/gigaam-server/manifests/1.0.0-vendor | tr -d '\r' | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}' \
  | tee /tmp/claude-scripts/gigaam/digest.txt
```
Expected: `anonymous tags/list: 200`; two identical SHAs; a `sha256:` digest saved to `digest.txt`.

- [ ] **Step 6: Only `vendor.yml` is enabled**

Run: `gh workflow list -R salekseev/docker-gigaam-server --all --json name,state --jq '.[] | select(.state == "active") | .name'`
Expected: exactly `vendor`

---

## Part B — stacks PR A: the server and Hermes's settings

Work in `~/src/github.com/salekseev/stacks-gigaam-stt` (branch `feat/gigaam-shared-stt`).

### Task 7: `stacks/gigaam.yaml` (§4.1)

**Files:** Create `stacks/gigaam.yaml`.

- [ ] **Step 1: Write the stack file**

```yaml
# $schema: https://raw.githubusercontent.com/compose-spec/compose-spec/refs/heads/main/schema/compose-spec.json
#
# The shared speech recognizer: GigaAM v4 (Sber, MIT) behind an OpenAI-compatible
# POST /v1/audio/transcriptions, on silverstone's GPU. DuoWave (stacks/duowave.yaml)
# and Hermes (stacks/hermes.yaml) reach it as http://gigaam-server:8770/v1 on
# shared-services. Nothing is published on the host and there is no API key
# (GIGAAM_API_KEY turns one on).
#
# The image is our build of EvilFreelancer/docker-gigaam-server. The fork
# salekseev/docker-gigaam-server's default branch `vendor` is the newest upstream
# release plus our patches (today: GigaAM v4 support, offered upstream); its
# `vendor` workflow rebases them onto each release, runs upstream's tests and a
# smoke test with the real model, and publishes
# ghcr.io/salekseev/gigaam-server:<version>-vendor. Renovate brings each new
# image in a reviewed PR.
# Design: docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md
#
# v4_rnnt hears Russian and English and is served as gigaam-v4-rnnt, with the
# text of its punctuated head. Its weights (~486 MB) download from Sber's CDN
# into the models directory on the first start. Requests run one at a time;
# audio over 22 s is cut at pauses (silero-vad) and recognized GIGAAM_BATCH_SIZE
# pieces at a time. A batch of 2 keeps a long voice note's peak on the card
# small: the RTX A400 (4 GiB) is shared with Frigate, Hindsight and Plex, and v4
# itself takes about 600 MiB. Back to the CPU: GIGAAM_DEVICE cpu and no deploy
# block, same image.
#
# The models directory must exist before the first start:
#   install -d /mnt/spool/apps/data/gigaam/models

services:
  gigaam-server:
    image: ghcr.io/salekseev/gigaam-server:1.0.0-vendor@DIGEST_FROM_TASK_6
    container_name: gigaam-server
    restart: unless-stopped
    environment:
      GIGAAM_DEVICE: cuda
      GIGAAM_MODELS: v4_rnnt
      GIGAAM_CACHE_DIR: /models
      GIGAAM_BATCH_SIZE: "2"
      PYTORCH_CUDA_ALLOC_CONF: expandable_segments:True
    networks:
      - shared-services
    volumes:
      - /mnt/spool/apps/data/gigaam/models:/models
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:8770/health | grep -q '\"status\":\"ok\"' || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 10
      start_period: 180s
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: 1
              capabilities: [gpu]

networks:
  # Created out-of-band: `docker network create shared-services`.
  # DuoWave's gateway and hermes-gateway reach gigaam-server by name here.
  shared-services:
    external: true
```

- [ ] **Step 2: The digest**

```bash
digest=$(cat /tmp/claude-scripts/gigaam/digest.txt)
sed -i "s|@DIGEST_FROM_TASK_6|@${digest}|" stacks/gigaam.yaml
grep -n 'image:' stacks/gigaam.yaml
```
Expected: `image: ghcr.io/salekseev/gigaam-server:1.0.0-vendor@sha256:<64 hex>`

- [ ] **Step 3: Validate**

Run: `docker compose -f stacks/gigaam.yaml config -q && echo valid`
Expected: `valid`

- [ ] **Step 4: Commit**

```bash
git add stacks/gigaam.yaml
git commit -q -F - <<'EOF'
feat(gigaam): run the shared GigaAM v4 recognizer on the GPU

Our build of EvilFreelancer's docker-gigaam-server (salekseev/docker-gigaam-server,
v4 added), on shared-services with no host port, for DuoWave and Hermes.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 8: The Renovate rule (§4.4)

**Files:** Modify `renovate.json` (end of `packageRules`).

- [ ] **Step 1: Add the rule after the `duowave` rule**

Replace

```json
      "groupName": "duowave",
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    }
  ],
```

with

```json
      "groupName": "duowave",
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
    {
      "description": "Our GigaAM server, built by salekseev/docker-gigaam-server's vendor workflow and tagged <upstream version>-vendor (docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §4.4): each new image or digest is one reviewed PR, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker"],
      "matchPackageNames": ["ghcr.io/salekseev/gigaam-server"],
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    }
  ],
```

- [ ] **Step 2: Validate**

Run: `jq -e '.packageRules[-1].matchPackageNames == ["ghcr.io/salekseev/gigaam-server"]' renovate.json && npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -2`
Expected: `true`, then a line saying the config validated successfully.

- [ ] **Step 3: Commit**

```bash
git add renovate.json
git commit -q -F - <<'EOF'
chore(renovate): review every GigaAM server update by hand

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 9: Hermes's one-time settings in its header (§4.3)

**Files:** Modify `stacks/hermes.yaml` (header only).

- [ ] **Step 1: Insert after the line `# then pick one with \`hermes model\` (or \`/model\`). Model names come from each gateway's /v1/models.`**

```yaml
# Speech recognition (voice notes): the shared GigaAM server, stacks/gigaam.yaml, also on
# shared-services. Set once (docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §4.3):
#   docker exec hermes-gateway hermes config set stt.enabled true
#   docker exec hermes-gateway hermes config set stt.provider openai
#   docker exec hermes-gateway hermes config set stt.openai.base_url http://gigaam-server:8770/v1
#   docker exec hermes-gateway hermes config set stt.openai.model gigaam-v4-rnnt
#   docker exec hermes-gateway hermes config set stt.openai.api_key unused
# The server has no key and ignores this one, but Hermes wants one in config.yaml: a key from the
# environment is sent to OpenAI's own URL instead. Set no stt language; v4 hears Russian and English.
```

- [ ] **Step 2: Validate and commit**

```bash
docker compose -f stacks/hermes.yaml config -q && echo valid
git add stacks/hermes.yaml
git commit -q -F - <<'EOF'
docs(hermes): record the one-time settings for voice-note recognition

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```
Expected: `valid`.

### Task 10: PR A

- [ ] **Step 1: Commit the plan, push, open the PR**

```bash
git add docs/superpowers/plans/2026-11-28-gigaam-shared-stt.md
git commit -q -F - <<'EOF'
docs(gigaam): plan the shared GigaAM v4 recognizer

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git push -q -u origin feat/gigaam-shared-stt
```

Open the PR (title `feat(gigaam): shared GigaAM v4 recognizer on the GPU`) with this body, then link it:

```markdown
## Summary

- `stacks/gigaam.yaml`: the shared GigaAM v4 server, our build of EvilFreelancer's docker-gigaam-server
  (`salekseev/docker-gigaam-server`, v4 added), on `shared-services` with the GPU, no host port.
- Renovate: every `ghcr.io/salekseev/gigaam-server` update is a reviewed PR.
- `stacks/hermes.yaml`: the one-time `stt` settings in the header (no compose change).
- Spec and plan: `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md`,
  `docs/superpowers/plans/2026-11-28-gigaam-shared-stt.md`.

DuoWave moves to this server in a second PR, after this one is checked on silverstone.

## Deploying

New Portainer stack `gigaam` (Git, `stacks/gigaam.yaml`, GitOps auto-update), after
`install -d /mnt/spool/apps/data/gigaam/models`.

## Test plan

- [x] Fork: upstream's 63 tests plus ours pass; the smoke test with the real v4 model passes (CPU, CI and locally)
- [ ] silverstone: healthy, `/health` shows `gigaam-v4-rnnt` on `cuda`, latency and peak VRAM recorded
- [ ] Hermes transcribes a short Russian, a short English and a ~2-minute voice note

🤖 Generated with [Claude Code](https://claude.com/claude-code)
```

The PR touches `stacks/hermes.yaml`, so the `hermes-gateway` and `hermes-sandbox` image jobs run (they build, nothing
is pushed from a PR); that is expected.

- [ ] **Step 2: Wait for `ci`** (`watch_pull_request`), then **`[USER]`** merge. Unwatch afterwards.

---

## Part C — the server on silverstone

### Task 11: Deploy and measure the server (§8)

- [ ] **Step 1: The models directory, seeded from DuoWave's cache**

```bash
ssh silverstone.local 'sudo -n install -d /mnt/spool/apps/data/gigaam/models \
  && sudo -n cp /mnt/spool/apps/data/duowave/asr-cache/gigaam/v4_rnnt.ckpt /mnt/spool/apps/data/duowave/asr-cache/gigaam/v4_rnnt_e2e_tokenizer.model \
       /mnt/spool/apps/data/duowave/asr-cache/gigaam/v4_rnnt_raw_tokenizer.model /mnt/spool/apps/data/gigaam/models/ \
  && sudo -n md5sum /mnt/spool/apps/data/gigaam/models/v4_rnnt.ckpt && sudo -n ls /mnt/spool/apps/data/gigaam/models'
```
Expected: `af1027b4fa8b306c7aa1974e4b740fe0  /mnt/spool/apps/data/gigaam/models/v4_rnnt.ckpt`, then the three files.
(If DuoWave's cache does not have them, skip the copy; the server downloads them.)

- [ ] **Step 2 `[USER]`: Create the Portainer stack**

Portainer → Stacks → **Add stack**: name `gigaam`, **Repository**, URL `https://github.com/salekseev/stacks`,
reference `refs/heads/master`, compose path `stacks/gigaam.yaml`, **GitOps updates** on with the same mechanism and
interval as the other stacks (for example `hindsight`). **Deploy the stack**.

- [ ] **Step 3: Healthy, on the GPU**

```bash
ssh silverstone.local 'sudo -n docker inspect -f "{{.State.Health.Status}} restarts={{.RestartCount}}" gigaam-server; \
  sudo -n docker exec gigaam-server curl -fsS localhost:8770/health; echo; \
  nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv,noheader; \
  nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader'
```
Expected: `healthy restarts=0` (while `starting`, run it again a minute later; loading takes up to ~1 minute plus a
download if Step 1 skipped the copy); `{"status":"ok","models":["gigaam-v4-rnnt"],"device":"cuda"}`; a `python`
process of roughly 600 MiB; a total near 2.3 GiB of 4 GiB.

- [ ] **Step 4: Clips and a timing script on silverstone**

```bash
mkdir -p /tmp/claude-scripts/gigaam/clips && cd /tmp/claude-scripts/gigaam/clips
cp /tmp/claude-scripts/asr-bench/utt.wav ru.wav
espeak-ng -v en -s 150 -w en.wav 'Turn on the music.'
git -C ~/src/github.com/salekseev/docker-gigaam-server show origin/vendor:.github/vendor/long-ru.ssml > long-ru.ssml
espeak-ng -m -v ru -s 150 -w long.wav -f long-ru.ssml
ffmpeg -loglevel error -y -i long.wav -i long.wav -filter_complex '[0:a][1:a]concat=n=2:v=0:a=1' long2.wav
ffprobe -v error -show_entries format=duration -of csv=p=0 long2.wav
cat > time.sh <<'EOF'
#!/bin/sh
# Times recognitions from a container on shared-services. Usage: sh /w/time.sh
url=http://gigaam-server:8770/v1/audio/transcriptions
for i in 1 2 3 4 5 6 7 8 9 10; do
  curl -s -o /dev/null -w '%{time_total}\n' -F file=@/w/ru.wav -F model=gigaam-v4-rnnt "$url"
done
curl -s -F file=@/w/ru.wav -F model=gigaam-v4-rnnt "$url"; echo
curl -s -F file=@/w/en.wav -F model=gigaam-v4-rnnt "$url"; echo
curl -s -o /tmp/long2.json -w 'long2: %{time_total} s\n' -F file=@/w/long2.wav -F model=gigaam-v4-rnnt -F response_format=verbose_json "$url"
head -c 300 /tmp/long2.json; echo
EOF
ssh silverstone.local 'mkdir -p /tmp/gigaam-check' && scp -q ru.wav en.wav long2.wav time.sh silverstone.local:/tmp/gigaam-check/
```
Expected: a duration between 110 and 180 seconds.

- [ ] **Step 5: Time it, and watch the card during the long clip**

```bash
ssh silverstone.local 'nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits -lms 200 > /tmp/gigaam-check/vram.log & p=$!; \
  sudo -n docker run --rm --network shared-services -v /tmp/gigaam-check:/w:ro --entrypoint sh \
    ghcr.io/salekseev/gigaam-server:1.0.0-vendor /w/time.sh; \
  kill $p; echo "peak MiB on the card: $(sort -n /tmp/gigaam-check/vram.log | tail -1)"' \
  | tee /tmp/claude-scripts/gigaam/task11-server.txt
```
Expected:
- ten times in seconds; the first may be slower (warm-up), and the median of the other nine is well under 0.25 s
  (GPU recognition of this clip was 42 ms in the DuoWave benchmark);
- a `{"text": …}` containing `музык`, and one containing `music`;
- `long2:` a few seconds, then the start of a `verbose_json` with several segments;
- the peak on the card, which must leave room: under ~3,300 MiB of 4,094.

Append to the record: the Step 3 output, and `ssh silverstone.local 'sudo -n docker stats --no-stream --format "{{.Name}} {{.MemUsage}}" gigaam-server'`.

- [ ] **Step 6: Decide**

- If the median of requests 2–10 is **0.25 s or more**, a pool thread new to CUDA is paying the ~300 ms cost: do
  Task 12 before Task 13.
- If the peak is over ~3,300 MiB, set `GIGAAM_BATCH_SIZE` to `"1"` in a small stacks PR, redeploy (GitOps), and
  repeat Step 5.
- Otherwise skip Task 12.

### Task 12 (only if Task 11, Step 6 says so): One inference thread

**Files:** Modify `gigaam/main.py` (imports, `lifespan`); create `tests/test_inference_thread.py`. On a new fork branch
`fix/one-inference-thread` from `upstream/main`; cherry-picked onto `vendor` after the v4 commit.

- [ ] **Step 1: Branch, and write the failing test**

```bash
cd ~/src/github.com/salekseev/docker-gigaam-server
git switch -c fix/one-inference-thread upstream/main
```

Create `tests/test_inference_thread.py`:

```python
import threading
import unittest
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from tests._support import API, FakeEngine


class InferenceThreadTests(unittest.TestCase):
    def test_transcriptions_run_on_the_one_inference_thread(self):
        threads = []

        class RecordingEngine(FakeEngine):
            def transcribe(self, *args, **kwargs):
                threads.append(threading.current_thread().name)
                return super().transcribe(*args, **kwargs)

        engine = RecordingEngine()
        with patch.object(API, "AsrEngine", lambda **_kwargs: engine), patch.object(
            API, "_save_upload", new=AsyncMock(return_value="/tmp/sample.wav")
        ), patch.object(API.os, "unlink"):
            with TestClient(API.app) as client:
                for _ in range(2):
                    response = client.post(
                        "/v1/audio/transcriptions",
                        data={"model": "gigaam"},
                        files={"file": ("sample.wav", b"fake audio", "audio/wav")},
                    )
                    self.assertEqual(response.status_code, 200)
        self.assertEqual(len(threads), 2)
        self.assertTrue(all(name.startswith("gigaam") for name in threads), threads)
```

- [ ] **Step 2: See it fail**

Run: `/tmp/gigaam-venv/bin/python -m unittest tests.test_inference_thread -v 2>&1 | tail -6`
Expected: `FAIL` on the last assertion, listing names like `['asyncio_0', 'asyncio_0']`.

- [ ] **Step 3: The change in `gigaam/main.py`**

Add `from concurrent.futures import ThreadPoolExecutor` to the imports (after `from contextlib import
asynccontextmanager`), and make `lifespan` start with:

```python
@asynccontextmanager
async def lifespan(_: FastAPI):
    global engine
    # Every recognition runs on one thread: asyncio.to_thread uses the loop's default executor. On CUDA the first
    # recognition on a thread costs about 300 ms more (RTX A400, v4_rnnt: 44 ms on one thread, 343 ms on a new thread
    # each time); the engine serializes requests anyway, so one worker loses nothing.
    asyncio.get_running_loop().set_default_executor(
        ThreadPoolExecutor(max_workers=1, thread_name_prefix="gigaam")
    )
    engine = AsrEngine(
```

(the rest of `lifespan` unchanged).

- [ ] **Step 4: The test and the suite pass**

```bash
/tmp/gigaam-venv/bin/python -m unittest tests.test_inference_thread -v 2>&1 | tail -3
/tmp/gigaam-venv/bin/python -m unittest discover -s tests 2>&1 | tail -3
```
Expected: `OK`; `Ran 64 tests`, `OK` (63 upstream + this one; the v4 test is not on this branch).

- [ ] **Step 5: Commit, put it on `vendor`, publish**

```bash
git add gigaam/main.py tests/test_inference_thread.py
git commit -q -F - <<'EOF'
Run every recognition on one inference thread

On CUDA the first recognition on a thread costs about 300 ms more, and
asyncio.to_thread may pick any thread of the default executor's pool.
One worker loses nothing: the engine serializes requests anyway.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
fix=$(git rev-parse HEAD)
git switch -q vendor && git cherry-pick "$fix"
/tmp/gigaam-venv/bin/python -m unittest discover -s tests 2>&1 | tail -3
git push -q origin fix/one-inference-thread && git push -q --force-with-lease origin vendor
gh workflow run vendor.yml -R salekseev/docker-gigaam-server --ref vendor
```
Expected on `vendor`: `Ran 65 tests`, `OK`. Wait for the run as in Task 6, Step 2 (its `reason=` is
`vendor is at …, the image was built from …`). Take the new digest as in Task 6, Step 5; Renovate opens a digest PR
in stacks, or open one by hand changing only the digest in `stacks/gigaam.yaml`. **`[USER]`** merges it; GitOps
redeploys. Repeat Task 11, Step 5, and record both runs.

### Task 13: Hermes hears voice notes (§4.3)

- [ ] **Step 1: The `stt` section before**

Run: `ssh silverstone.local 'sudo -n docker exec hermes-gateway sh -c "sed -n \"/^stt:/,/^[^ ]/p\" /opt/data/config.yaml"'`
Expected: an `stt:` section with `enabled: true`, `local: model: base`, `openai: model: whisper-1`, and no
`provider`. Record it (it is the way back).

- [ ] **Step 2: Set it**

```bash
ssh silverstone.local 'for kv in "stt.enabled true" "stt.provider openai" "stt.openai.base_url http://gigaam-server:8770/v1" "stt.openai.model gigaam-v4-rnnt" "stt.openai.api_key unused"; do sudo -n docker exec hermes-gateway hermes config set $kv; done'
```
Then run Step 1's command again.
Expected: `provider: openai` and, under `openai:`, `base_url: http://gigaam-server:8770/v1`,
`model: gigaam-v4-rnnt`, `api_key: unused`. If `hermes config set` rejects a key name, read
`docker exec hermes-gateway hermes config --help` and the `stt` section to find the right one, and note it for PR B
(Task 14 fixes the header).

- [ ] **Step 3 `[USER]`: Three voice notes in Telegram**

Ask the user to send Hermes: a short Russian voice note, a short English one, and one of about two minutes. They
confirm Hermes answered each one's content.

- [ ] **Step 4: The server heard them**

```bash
ssh silverstone.local 'sudo -n docker logs gigaam-server --since 30m 2>&1 | grep -E "POST /v1/audio/transcriptions" | tail -5; \
  sudo -n docker logs hermes-gateway --since 30m 2>&1 | grep -i -E "transcri|stt" | tail -10' | tee /tmp/claude-scripts/gigaam/task13-hermes.txt
```
Expected: three `200` lines on the server. If Hermes still used its local model (no server lines), restart it once:
`ssh silverstone.local 'sudo -n docker restart hermes-gateway'`, wait until healthy, and repeat Step 3.

---

## Part D — DuoWave moves over (stacks PR B)

### Task 14: PR B (§4.2, §4.4, §4.5)

**Files:** Modify `stacks/duowave.yaml`, `renovate.json`, `.github/workflows/ci.yml`; delete
`scripts/check-duowave-versions.sh`.

- [ ] **Step 1: A worktree from the merged master**

```bash
cd ~/src/github.com/salekseev/stacks && git fetch -q origin
git worktree add -q -b feat/duowave-shared-stt ../stacks-duowave-stt origin/master
cd ../stacks-duowave-stt && git log -1 --oneline
```
Expected: master's head contains PR A.

- [ ] **Step 2: `stacks/duowave.yaml`**

Replace the header paragraph that starts `# The gateway is our build of DuoWave` through
`# Design: docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md` with:

```yaml
# The gateway is our build of DuoWave, not upstream's image. salekseev/duowave's
# default branch `vendor` is the newest upstream release plus our fixes; its
# `vendor` workflow rebases them onto each release, tests them, and publishes
# ghcr.io/salekseev/duowave-gateway:<version>-vendor. Today's fix is
# answer_without_approval (duowaveai/duowave#3): the station asks Yandex to
# wait for its approval, and without the fix every request the gateway relays
# to Yandex goes unanswered ("Яндекс не ответил"). Renovate brings each new
# gateway in a reviewed PR.
# Design: docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md
```

Replace the two paragraphs from `# The gateway image has no recognizer of its own.` through
`# reservation stays for that.` with:

```yaml
# Hearing is the shared GigaAM v4 server, gigaam-server (stacks/gigaam.yaml), on
# silverstone's GPU; Hermes uses it too. The gateway reaches it on
# shared-services and sends each utterance as a 16 kHz WAV. It serves one model,
# gigaam-v4-rnnt, which hears Russian and English, and takes one request at a
# time: a voice note ahead of a command costs the command a second or two at
# most, inside DuoWave's 8 s ASR timeout. Until this change the stack ran its
# own recognizer (service asr, upstream's asr-cuda image); git history has it,
# for going back.
# Design: docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md
```

Delete the whole `asr:` service (from `  asr:` through its `capabilities: [gpu]` line and the blank line after it).

In the gateway, replace the comment

```yaml
    # shared-services is how this service reaches codex-lb. The default
    # route stays on a bridge: the IoT router does not answer 192.168.99.10,
    # so forcing that gateway takes Yandex with it.
```

with

```yaml
    # shared-services is how this service reaches codex-lb and
    # gigaam-server. The default route stays on a bridge: the IoT router does
    # not answer 192.168.99.10, so forcing that gateway takes Yandex with it.
```

delete the line `      hear: {}`; and replace
`      ASR_BASE_URL: http://asr:8090/v1` with

```yaml
      ASR_BASE_URL: http://gigaam-server:8770/v1
      ASR_MODEL: gigaam-v4-rnnt
```

In `networks:`, delete the `hear` network and its comment:

```yaml
  # Gateway to the recognizer. Not the IoT VLAN and not shared-services.
  hear:
    driver: bridge
```

Check:

```bash
docker compose -f stacks/duowave.yaml config -q && echo valid
grep -n -E 'asr|hear|GIGAAM|gigaam' stacks/duowave.yaml
```
Expected: `valid`; the only matches are the header lines naming `gigaam-server`/`asr-cuda`/
`ASR timeout`, `ASR_BASE_URL: http://gigaam-server:8770/v1` and `ASR_MODEL: gigaam-v4-rnnt`. No `asr:` service,
no `hear`, no `GIGAAM_`.

- [ ] **Step 3: The version guard goes**

```bash
git rm -q scripts/check-duowave-versions.sh
```

In `.github/workflows/ci.yml`: delete the line `      duowave: ${{ steps.paths.outputs.duowave }}`; delete the
line that starts `          touched duowave '^(stacks/duowave`; delete the job block from
`  # Our DuoWave gateway and upstream's asr-cuda must be one release (scripts/check-duowave-versions.sh).` through
`        run: ./scripts/check-duowave-versions.sh` and the blank line after it; and change
`    needs: [changes, nod, codex-lb, hermes-sandbox, hermes-gateway, duowave]` to
`    needs: [changes, nod, codex-lb, hermes-sandbox, hermes-gateway]`.

Check: `grep -c duowave .github/workflows/ci.yml; git grep -n check-duowave-versions -- ':!docs/superpowers'`
Expected: `0`, and no output from the second command.

- [ ] **Step 4: Renovate's `duowave` rule keeps only the gateway**

Replace

```json
      "description": "DuoWave moves as one reviewed PR, never automerged (docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md §4.2): our gateway, built by salekseev/duowave's vendor workflow and tagged <upstream version>-vendor, and upstream's asr-cuda of the same release. The ci job `duowave` fails while their versions differ. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": [
        "docker"
      ],
      "matchPackageNames": [
        "ghcr.io/salekseev/duowave-gateway",
        "ghcr.io/duowaveai/duowave/asr-cuda"
      ],
      "groupName": "duowave",
      "automerge": false,
```

with

```json
      "description": "Our DuoWave gateway, built by salekseev/duowave's vendor workflow and tagged <upstream version>-vendor (docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md §4.2): each new image or digest is one reviewed PR, never automerged. Its recognizer is the shared GigaAM server now (docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §4.4). Placed after the patch/minor/major rules so it wins",
      "matchDatasources": [
        "docker"
      ],
      "matchPackageNames": [
        "ghcr.io/salekseev/duowave-gateway"
      ],
      "automerge": false,
```

Check: `jq -e '[.packageRules[] | .matchPackageNames // [] | .[]] | index("ghcr.io/duowaveai/duowave/asr-cuda") == null' renovate.json && npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -2`
Expected: `true` and a successful validation.

- [ ] **Step 5: If Task 13 found different Hermes key names**, fix them in `stacks/hermes.yaml`'s header here.

- [ ] **Step 6: Commit, push, PR**

```bash
git add stacks/duowave.yaml .github/workflows/ci.yml renovate.json stacks/hermes.yaml
git commit -q -F - <<'EOF'
feat(duowave): hear through the shared GigaAM v4 server

DuoWave's own recognizer (service asr, upstream's asr-cuda) goes; the
gateway sends its utterances to gigaam-server on shared-services. With no
asr-cuda left to keep in step, the version guard and its CI job go too.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git push -q -u origin feat/duowave-shared-stt
```

PR title `feat(duowave): hear through the shared GigaAM v4 server`; body:

```markdown
## Summary

- `stacks/duowave.yaml`: no `asr` service or `hear` network; the gateway uses
  `ASR_BASE_URL=http://gigaam-server:8770/v1`, `ASR_MODEL=gigaam-v4-rnnt` (the shared server from PR A; put its
  `#number` from Task 10 here).
- `scripts/check-duowave-versions.sh` and the `ci` job `duowave` are removed: no `asr-cuda` to keep in step.
- Renovate: the DuoWave rule keeps only our gateway.

Design: `docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md` §4.2.

## Deploying

Stack 36 (`duowave`) has no GitOps auto-update: **Pull and redeploy** it in Portainer after merging. The old
`duowave-asr` container and the `duowave_hear` network may be left behind; remove them.

## Test plan

- [x] `docker compose -f stacks/duowave.yaml config -q && echo valid`; Renovate config validates
- [ ] After redeploy: the three voice checks; recognition times recorded against the CPU numbers

🤖 Generated with [Claude Code](https://claude.com/claude-code)
```

Link it; wait for `ci` (`watch_pull_request`); unwatch.

### Task 15: Merge and redeploy

- [ ] **Step 1: The way back, recorded**

```bash
git -C ~/src/github.com/salekseev/stacks-duowave-stt show origin/master:stacks/duowave.yaml > /tmp/claude-scripts/gigaam/duowave-before.yaml
ssh silverstone.local 'sudo -n docker inspect duowave-asr --format "{{.Config.Image}} {{.State.Status}}"' | tee /tmp/claude-scripts/gigaam/task15-before.txt
```

- [ ] **Step 2 `[USER]`: Merge PR B, then Pull and redeploy `duowave`** in Portainer (stack 36, Git: **Pull and
  redeploy**).

- [ ] **Step 3: The gateway is up and the old recognizer is gone**

```bash
ssh silverstone.local 'sudo -n docker inspect -f "{{.Config.Image}} {{.State.Health.Status}} started={{.State.StartedAt}}" duowave-gateway; \
  sudo -n docker ps -a --filter name=duowave-asr --format "{{.Names}} {{.Status}}"; \
  sudo -n docker network ls --filter name=duowave_hear --format "{{.Name}}"'
```
Expected: the gateway `healthy` with a new start time. If `duowave-asr` or `duowave_hear` is still listed (compose
leaves removed services behind), remove them:
`ssh silverstone.local 'sudo -n docker rm -f duowave-asr; sudo -n docker network rm duowave_hear'`, and list again:
nothing.

- [ ] **Step 4: It found the server**

Run: `ssh silverstone.local 'sudo -n docker logs duowave-gateway --since 10m 2>&1 | grep -i -E "gigaam|asr|recogn" | tail -8'`
Expected: lines naming `gigaam-v4-rnnt via http://gigaam-server:8770/v1/audio/transcriptions` (or the probe of
`/v1/models`) and no recognition errors. If the station did not reconnect, check `sessions/` as in the vendor-images
rollout before going on.

### Task 16: Voice checks and measurement (§8)

```bash
# The last request's route and Yandex outcome, for the session the station is connected to now.
journal() {
  ssh silverstone.local 'f=$(sudo -n sh -c "ls -t /mnt/spool/apps/data/duowave/sessions/*/*/events.jsonl" | head -1); sudo -n tail -n 400 "$f"' \
    | jq -r 'select(.kind=="route" or .kind=="yandexAnswer" or .kind=="answerTimeline" or (.dir=="in" and .kind=="voiceInput")) | "\(.ts[11:23]) \(.kind) \((.summary // "") | .[0:150])"' | tail -n 8
}
```

- [ ] **Step 1 `[USER]`: "Алиса, включи музыку"**, then `journal`.
Expected: `route music → yandex`, `yandexAnswer … answered … audio_play`, music plays. Then "Алиса, стоп".

- [ ] **Step 2 `[USER]`: "Алиса, сколько будет семь умножить на восемь?"**, then `journal`.
Expected: the route goes to the model and an `answerTimeline … spoken "…56…"`.

- [ ] **Step 3 `[USER]`: a follow-up after DuoWave's own question** (an open request to play something; when it asks,
  name an artist), then `journal`.
Expected: a `voiceInput … activation` follow-up, `route music → yandex`, `yandexAnswer … answered` with `audio_play`.

- [ ] **Step 4: Recognition times since the redeploy**

```bash
since=$(ssh silverstone.local 'sudo -n docker inspect duowave-gateway --format "{{.State.StartedAt}}"' | cut -c1-19)
ssh silverstone.local 'sudo -n sh -c "cat /mnt/spool/apps/data/duowave/sessions/*/*/events.jsonl"' \
  | jq -r --arg since "$since" 'select(.kind=="voiceTimeline" and .ts >= $since) | .summary | capture("asr (?<asr>[0-9]+)ms")?.asr // empty' \
  | sort -n | awk '{a[NR]=$1} END {if (NR) printf "utterances=%d  asr ms: min=%d median=%d p90=%d max=%d\n", NR, a[1], a[int((NR+1)/2)], a[int(NR*0.9)], a[NR]; else print "no utterances yet"}' \
  | tee /tmp/claude-scripts/gigaam/task16-duowave.txt
```
Expected: at least nine utterances (add a few short commands if needed); the median well below the CPU baseline of
344 ms. If the median is 300 ms or more and Task 12 was skipped, do Task 12 now.

- [ ] **Step 5: Resources**

```bash
ssh silverstone.local 'nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader; \
  nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader; \
  sudo -n docker stats --no-stream --format "{{.Name}} {{.MemUsage}}" gigaam-server duowave-gateway; free -g | head -2' \
  | tee -a /tmp/claude-scripts/gigaam/task16-duowave.txt
```
Record; say whether Plex was transcoding at that moment.

---

## Part E — upstream and the record

### Task 17: The upstream PR (§6)

- [ ] **Step 1: `feat/gigaam-v4` on upstream's current main**

```bash
cd ~/src/github.com/salekseev/docker-gigaam-server
git fetch -q upstream && git switch -q feat/gigaam-v4 && git rebase -q upstream/main
/tmp/gigaam-venv/bin/python -m unittest discover -s tests 2>&1 | tail -3
git push -q --force-with-lease origin feat/gigaam-v4
```
Expected: `Ran 64 tests`, `OK` (more if upstream added tests).

- [ ] **Step 2: The PR text (Russian, like the README and upstream's PRs)**

Write `/tmp/claude-scripts/gigaam/upstream-pr.md`, filling the bracketed numbers from
`task06-first-run.txt` and `task11-server.txt` (real values only):

```markdown
GigaAM v4 (`v4_rnnt`, вышел 27.11) распознаёт русскую и английскую речь. У чекпойнта две головы:
`GigaAMDualASR._decode` возвращает словарь `{"e2e": [...], "raw": [...]}`, а `_decode_chunks` ждёт
список пар `(text, words)` и падает с `ValueError: too many values to unpack`.

Что изменено:

- `asr.py`: если `_decode` вернул словарь, текст берётся из головы `e2e`, с пунктуацией и заглавными
  буквами, как у `v3_e2e_rnnt`. Одноголовые модели не затронуты;
- `GIGAAM_REF` в `gigaam/Dockerfile` поднят до `e9bbf2e`: на `559d88d` чекпойнтов v4 нет. Внутренности,
  которыми пользуется `asr.py` (`load_model`, `AudioDataset` и `collate`, `forward`, `_decode`,
  `_device`/`_dtype`), на `e9bbf2e` те же;
- `gigaam/Dockerfile.xpu` оставлен на `559d88d`: начиная с `e9bbf2e` GigaAM переводит энкодер в fp16 и
  включает autocast только на CUDA (раньше на любом устройстве, кроме CPU), так что образ для Intel молча
  перешёл бы на fp32. Проверить на Arc мне не на чем, поэтому XPU не трогал;
- тест на модель с двумя головами в `tests/test_asr_streaming.py`;
- README: `v4_rnnt` в списке чекпойнтов.

Модель по умолчанию не менялась. Одно следствие нового коммита GigaAM: его короткие имена (`rnnt`,
`e2e_rnnt`, `ctc`, `e2e_ctc`, `ssl`) теперь означают v4, так что `GIGAAM_MODELS=e2e_rnnt` включит v4.
Полные имена, в том числе `v3_e2e_rnnt`, работают как раньше.

Проверено:

- `python -m unittest discover -s tests -v`: 64 теста, все проходят;
- образ CUDA на CPU (`GIGAAM_DEVICE=cpu`, `GIGAAM_MODELS=v4_rnnt`) с настоящим чекпойнтом: короткая
  русская фраза («[ru text]»), короткая английская («[en text]»), [long duration] с паузами — [N] сегментов,
  [W] слов, метки последних слов на общей шкале; `stream=true` доходит до `transcript.text.done`;
- `v3_e2e_rnnt` на новом коммите GigaAM, CPU: те же проверки, [v3 numbers];
- на RTX A400 (CUDA 13.0, драйвер 580): короткая команда за [median] с, [long2 duration] с аудио за
  [long2 time] с, пик памяти карты [peak] МиБ при `GIGAAM_BATCH_SIZE=2`;
- XPU не проверял.

Вопрос: нужен ли в матрице сборки образ для CPU (тот же Dockerfile с
`TORCH_INDEX=https://download.pytorch.org/whl/cpu`)? Если да, пришлю отдельным PR.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
```

- [ ] **Step 3 `[USER]`: Show the text** (send it with `send_to_user`) and wait for the user's go-ahead: it is
  published on someone else's repository.

- [ ] **Step 4: Open it and link it**

```bash
gh pr create -R EvilFreelancer/docker-gigaam-server --base main --head salekseev:feat/gigaam-v4 \
  --title "Поддержка чекпойнтов GigaAM v4" --body-file /tmp/claude-scripts/gigaam/upstream-pr.md
```
Then `link_pull_request` with the URL. If Task 12 ran, open the second PR the same way from
`fix/one-inference-thread` (title `Распознавание в одном потоке`, a short body with the before/after numbers from
Task 11), after the user's go-ahead.

### Task 18: Record the result (§8)

- [ ] **Step 1: A docs branch**

```bash
cd ~/src/github.com/salekseev/stacks && git fetch -q origin
git worktree add -q -b docs/gigaam-as-built ../stacks-gigaam-as-built origin/master
```

- [ ] **Step 2: Add `## 12. As built` to the spec** (`docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md`)

From the records in `/tmp/claude-scripts/gigaam/` (no secrets, no personal data), with these subsections, each a few
lines of facts:
- **Fork:** `vendor`'s three commits (SHAs), the first run's id, the image digest, the planner/tests/smoke lines.
- **Server:** `/health`, the ten timings (first, median of the rest), `long2` time, peak VRAM, RAM; whether Task 12
  ran and its before/after.
- **Hermes:** the three voice notes; any key names that differed.
- **DuoWave:** the voice checks, the recognition times against the CPU baseline, the removed container/network.
- **Upstream:** PR URL(s) and state.
- **Deviations from this spec**, if any.

Change the header's `Status:` to `Implemented <date>; as-built in §12.`

- [ ] **Step 3: Commit, push, PR, link; `[USER]` merges**

```bash
git add docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md
git commit -q -F - <<'EOF'
docs(gigaam): as-built for the shared GigaAM v4 recognizer

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git push -q -u origin docs/gigaam-as-built
```
PR title `docs(gigaam): as-built for the shared GigaAM v4 recognizer`, body: a short summary of §12 and the
`🤖 Generated with [Claude Code](https://claude.com/claude-code)` line.

- [ ] **Step 4: Clean up** the throwaway files on silverstone (`ssh silverstone.local 'rm -rf /tmp/gigaam-check'`)
  and the merged worktrees (`git worktree remove ../stacks-gigaam-stt ../stacks-duowave-stt ../stacks-gigaam-as-built`
  after their PRs merged). DuoWave's old cache `/mnt/spool/apps/data/duowave/asr-cache` (~935 MB) stays until the user
  decides; mention it.

---

## Rollback

| What | How |
|---|---|
| DuoWave | Revert PR B and **Pull and redeploy** `duowave`: its `asr` service returns (`duowave-before.yaml` is the reference) |
| The server's GPU use | `GIGAAM_DEVICE: cpu` and no `deploy` block in `stacks/gigaam.yaml`, same image; GitOps redeploys |
| A bad image | Revert the digest bump PR; the previous digest is still in GHCR |
| Hermes | `docker exec hermes-gateway hermes config set stt.provider local` (Task 13, Step 1 has the old section) |
| The whole server | Delete the Portainer stack `gigaam` after DuoWave and Hermes are rolled back |
