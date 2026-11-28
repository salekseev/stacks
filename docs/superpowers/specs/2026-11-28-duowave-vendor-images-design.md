# DuoWave gateway from our fork, with CUDA recognition — Design Spec

- **Date:** 2026-11-28
- **Status:** Approved 2026-11-28 (brainstormed section by section). Ready for implementation planning.
- **Stack file:** `stacks/duowave.yaml` (changed); new workflow in the fork `salekseev/duowave`
- **Author:** brainstormed with Claude Code
- **Host facts:** checked on silverstone on 2026-11-28 unless marked *(verify)*.

---

## 1. Goal & framing

Stacks runs DuoWave, the gateway for the Yandex Station Midi (`stacks/duowave.yaml`). Upstream's gateway left every
request it relayed to Yandex unanswered ("Яндекс не ответил"): the station asks Yandex to wait for its approval
(`UniproxyOptions.WaitClientApproval`), and the gateway re-sends the request under its own message id, which the
approval never names. The fix, `answer_without_approval`, was validated live on silverstone on 2026-11-28 (music played)
and sent upstream as [duowaveai/duowave#3](https://github.com/duowaveai/duowave/pull/3).

Goal: **stacks permanently runs a gateway built from our fork**, so a validated fix runs on the speaker without waiting
for upstream, and every upstream release reaches stacks with our patches re-applied, tested and built. In the same
change, recognition moves from the CPU `asr` image to upstream's `asr-cuda` on silverstone's GPU.

Decisions taken while brainstorming:

| Question | Decision |
|---|---|
| Bridge until upstream merges, or permanent? | **Permanent** own build, carrying our patches |
| Which images from the fork? | **Gateway only**; recognition stays upstream's image |
| Recognition | **`asr-cuda`, switched outright** (no trial phase) |
| Where a person reviews a refresh | **Only the stacks PR**; the fork refreshes and publishes by itself |
| How the fork carries patches | **A rebased `vendor` branch** |

## 2. The fork, `salekseev/duowave`

### 2.1 Branches

- **`vendor`** is the fork's **default branch**, because scheduled workflows run only from the default branch. Its
  history is the latest upstream release tag, then the commits that add this pipeline (§2.2, §2.4), then our fixes
  (today: `answer_without_approval`).
- **Upstream PR branches** (`fix/yandex-answer-without-approval`, …) stay based on upstream `main`. A fix runs on the
  speaker once it is cherry-picked onto `vendor`.
- `vendor` is force-pushed on every refresh. It is a build branch: nobody works on it directly except to add a patch.

### 2.2 `.github/workflows/vendor.yml`

Triggers: `schedule` (daily, 05:41 UTC) and `workflow_dispatch` with two inputs, `ref` (the branch to refresh, default
`vendor`) and `publish` (boolean, default `true`). Only a run on `vendor` publishes: a run by hand on another branch
builds and checks, nothing more. There is deliberately **no `push` trigger**: the workflow's own force-push would start
it again and publish a new digest each time (the build is not reproducible). `concurrency: vendor` keeps runs from
overlapping. Steps run under `bash -eo pipefail`, so a failing command piped into `tee` fails its step.

Steps:

1. Fetch `duowaveai/duowave` tags. *latest* is the highest `vX.Y.Z` tag (no pre-releases). *base* is the newest
   upstream release tag that is an ancestor of `ref`. Without a *base*, for example after upstream rewrites history,
   the run fails and opens the issue (step 4).
2. **Decide whether anything changed.** There is work if *latest* is newer than *base*, if no
   `<base version>-vendor` image is published yet, or if `ref`'s HEAD differs from that image's
   `org.opencontainers.image.revision` label (a patch was added since the last publish). A scheduled run with no work
   ends there. A run started by hand always builds.
3. If *latest* is newer: `git rebase --onto <latest> <base> <ref>`. Upstream squashes each release into one commit, so a
   fix it merged never matches ours by commit. Instead, a commit whose changes the new release already contains becomes
   empty during the rebase, and Git drops it (its default, `--empty=drop`).
4. **On a rebase conflict:** abort, then open the issue *"vendor: patches do not apply to vX.Y.Z"*, or comment on it if
   it is already open, naming the commit that failed. Nothing is published and the branch is not pushed, so stacks keeps
   running the current image.
5. **Test:** `cargo test -p duowave-ears --features yandex-station` (the crate our patches touch). The image build in the
   next step compiles everything else.
6. **Build and check** with upstream's `Dockerfile.prod`, target `production`, platform `linux/amd64`, as
   `ghcr.io/salekseev/duowave-gateway:<latest version>-vendor`, into the runner's daemon only (§3 has the build args).
   Labels: `org.opencontainers.image.revision` = the rebased HEAD, `org.opencontainers.image.version` = the tag,
   `org.opencontainers.image.source` = `https://github.com/salekseev/duowave`. Build cache: `type=gha`, whose export
   failing does not fail the build. The image's `duowave --version` must print the release.
7. **Publish, only after the checks:** mint the octo-sts token (§2.4), then push the image, then
   `git push --force-with-lease=<ref>:<old sha> origin <ref>`, then close the issue if one is open. A run that fails
   before the image push publishes nothing, so the next one does not republish a new digest every day. The branch
   therefore matches the published image.
8. **Disable every workflow except `vendor.yml`**, with `gh workflow disable` and the built-in token's
   `actions: write`, on every publishing run, whether it built or not. A rebase can bring new upstream workflow files.
   GitHub enables them by default and registers them only after they reach the default branch, sometimes a minute
   late, so the next day's run catches one this run missed. The workflow does not re-enable itself: that is not known
   to reset GitHub's 60-day inactivity timer, and a re-enabled schedule sends its failure emails to whoever re-enabled
   it, here the bot.

### 2.3 Upstream's workflows in the fork

`ci`, `mirror-check` (hourly), `release` (on `v*` tags), `station-emulator`, `warm-cache` (daily) and `yam-registry` are
disabled in the fork's Actions settings. That is a setting, not a file, so rebases do not undo it, and step 8 catches any
workflow upstream adds later. The pipeline never pushes `v*` tags. Issues are enabled on the fork (forks start with them
off) for step 4's issue.

### 2.4 Token

Pushing a rebased branch that changes files under `.github/workflows/` needs the `workflows` permission, and the
built-in `GITHUB_TOKEN` cannot have it. As in stacks (`.github/chainguard/renovate.sts.yaml`), **octo-sts** mints a
short-lived token, so no secret is stored:

- trust policy `.github/chainguard/vendor.sts.yaml` on `vendor`: issuer `https://token.actions.githubusercontent.com`,
  subject `repo:salekseev@100800/duowave@1473396004:ref:refs/heads/vendor`, permissions `contents: write`,
  `workflows: write`. The fork was created after GitHub's July 2026 change, so its OIDC subject names the owner and
  repository by name *and* ID (`GET /repos/salekseev/duowave/actions/oidc/customization/sub` returns
  `use_immutable_subject: true`); stacks is older and keeps the name-only form. octo-sts matches the subject exactly
  and reads the policy from the default branch;
- the octo-sts app is installed for all of `salekseev`'s repositories.

The built-in token covers everything else: `packages: write` (push), `issues: write`, `actions: write` (step 8).

## 3. The image

- **`ghcr.io/salekseev/duowave-gateway`**, named like our other own images (`codex-lb`, `hermes-gateway`, `nod-*`),
  and **public** like them: anonymous pulls of those return HTTP 200, so Portainer needs no registry credentials. A new
  GHCR package may start private: make it public once, after the first push *(verify)*.
- **One tag per upstream version: `<version>-vendor`**, for example `0.20.0-vendor`. A rebuild of the same version
  (a patch added) moves the tag to a new digest. Stacks pins the digest, so what runs is exact, and a rollback is the
  previous digest in git.
- The version is the upstream one without the `v` (`0.20.0`), matching upstream's own image tags.
- **Built from source, not from upstream's release binaries.** Upstream's `release.yml` builds its gateway image with
  `GATEWAY=prebuilt` from release binaries that carry the package catalog, the update feed, a signed station build and
  a demo feed. Ours passes the catalog as a build arg, `DUOWAVE_PACKAGES_FEED=https://packages.duowave.app/catalog.json`,
  so the panel lists the same packages. The update feed stays empty: Renovate, not the panel, brings new versions. The
  signed station build and the demo feed need upstream's signing key and secrets, and gateway mode does not use them:
  the hand-built test gateway of 2026-11-28 came from the same `Dockerfile.prod` and served the station.

## 4. Stacks

### 4.1 `stacks/duowave.yaml`

- **gateway:** `ghcr.io/salekseev/duowave-gateway:0.20.0-vendor@sha256:<digest>`. The rest is unchanged: networks, the
  IoT address `192.168.99.10`, the entrypoint, the secret and the data volume.
- **asr:** `ghcr.io/duowaveai/duowave/asr-cuda:0.20.0@sha256:<digest>` (§5).
- The header comment is corrected: image names, where the gateway is built, the GigaAM CDN note (its certificate is valid
  again, §5), and links to this spec and its plan.

### 4.2 Renovate (`renovate.json`)

One package rule, placed after the patch/minor/major rules so that it wins, as the `cliproxyapi` group is:

- `matchDatasources: ["docker"]`, `matchPackageNames: ["ghcr.io/salekseev/duowave-gateway", "ghcr.io/duowaveai/duowave/asr-cuda"]`;
- `groupName: "duowave"`, `automerge: false`. Without it, the global "automerge patch updates" rule would merge DuoWave
  patch releases unreviewed. **This group PR is the one review per release.**

Renovate's docker versioning treats `-vendor` as a compatibility suffix, so it proposes only other `-vendor` tags for
the gateway. Rebuilds of the same tag arrive as digest updates in the same group.

### 4.3 CI version guard (`.github/workflows/ci.yml`)

Upstream's `asr-cuda` tag exists as soon as a release is out. Our gateway tag exists only after the fork's next daily
run and build, up to about a day later. A Renovate group PR can therefore briefly carry the recognizer bump alone.

A `duowave` job runs when `stacks/duowave.yaml` changes. It reads the version of `duowave-gateway:<v>-vendor` and of
`asr-cuda:<v>` from the file and fails, saying it is waiting for the vendor build, when they differ. It joins the final
`ci` job's `needs`. When the gateway tag appears, Renovate adds it to the same PR (it updates existing PRs outside its
Monday schedule) and the check passes.

## 5. CUDA recognition

Silverstone, as found on 2026-11-28:

| | |
|---|---|
| GPU | NVIDIA RTX A400, 4094 MiB, compute capability 8.6, driver 580.173.02 (CUDA 13.0) |
| In use already | ~1.4 GiB: Frigate (~1 GiB with ffmpeg), Hindsight TEI embed and reranker (~0.3 GiB), Plex/Scrypted/go2rtc on demand |
| Recognition today | `asr` 0.19.2 on the CPU (Xeon W-2235, 6 cores), model `v3_e2e_rnnt`; **median 344 ms**, p90 655 ms, max 1503 ms over 53 utterances |

Upstream's `asr-cuda` is built with `TORCH=cu126` for amd64 (`release.yml`), which driver 580 supports. It is about
3.8 GiB compressed. Changes to the `asr` service:

- `image: ghcr.io/duowaveai/duowave/asr-cuda:0.20.0@sha256:<digest>`;
- the GPU reservation from `stacks/hindsight.yaml`: `deploy.resources.reservations.devices` with `driver: nvidia`,
  `count: 1`, `capabilities: [gpu]`;
- `GIGAAM_DEVICE: cuda`;
- **`GIGAAM_MODEL: v4_rnnt`, pinned.** It is upstream's default from 0.20.0 on. A fresh container no longer remembers the
  model chosen before: that is kept in a file inside the image, not in the cache. Pinned, a model that fails to load
  stops the server visibly, with no silent fallback. The first start downloads about 490 MB into
  `/mnt/spool/apps/data/duowave/asr-cache`. The CDN (`cdn.chatwm.opensmodel.sberdevices.ru/GigaAM/`) answers HTTP 200
  over valid TLS again, and the `v3_e2e_rnnt` checkpoint (449 MB) stays in the cache for rollback.

Accepted risk: the recognizer, Plex transcodes and Frigate share 4 GiB. If their use spikes during a request,
recognition can fail with a CUDA out-of-memory error. VRAM use and latency are measured after the switch and recorded
(§7), but they do not gate it. The way back is one image line plus `GIGAAM_DEVICE: cpu` and removing the reservation.

## 6. Cutover & rollback

Current state: since 2026-11-28 the gateway runs a hand-built test image, `localhost/duowave-gateway:0.19.2-approval-582a9e9`.
It was started outside Portainer from `/root/dw-test/duowave-test.yaml`, a copy of the deployed stack file with only the
image changed. Any Portainer redeploy returns the stock 0.19.2 gateway, and the bug with it.

Order:

1. **The fork pipeline goes live.** `vendor` starts on `v0.19.2` with the pipeline commit and the fix exactly as sent
   upstream: PR #3's commit `e34f9ba`, cherry-picked onto `v0.19.2`. It differs from the live-validated `582a9e9` only in
   comments, and matching the upstream PR lets the commit drop out once upstream releases it unchanged (§2.2, step 3).
   The first run, started by hand, finds `v0.20.0` newer and takes the real refresh path (§7), then publishes
   `0.20.0-vendor`. Nothing changes on silverstone.
2. **One stacks PR** contains §4.1–§4.3 and §5, this spec and its plan.
3. **Merge, then redeploy the `duowave` stack from Portainer.** This replaces the test container, and the speaker keeps
   the fix throughout.
4. **Clean up** `/root/dw-test` and the local test image on silverstone.

**The only one-way step:** the 0.20.0 gateway applies database migrations 0018–0020 on its first start. It first saves a
consistent copy (`VACUUM INTO`) under its data directory's `backups/` *(verify the exact path)*.

Rollback:

- Revert the stacks PR and redeploy from Portainer.
- If the 0.19.2 gateway refuses the migrated database, stop it and put back the copy taken before migration (the plan
  spells out the exact commands).
- Recognition alone rolls back as described in §5.

## 7. Verification

**Fork pipeline.**

- The first run (§6, step 1) rebases `v0.19.2` onto `v0.20.0` and passes its tests, including
  `lets_yandex_answer_a_request_the_station_asked_it_to_hold`. It publishes `0.20.0-vendor`, whose `duowave --version`
  prints `0.20.0` and whose revision label is the rebased `vendor` HEAD.
- A scheduled run with nothing new does nothing (§2.2, step 2).
- **Conflict path, tested once:** a scratch branch with a commit that conflicts with `v0.20.0`, run with `ref` set to
  it and `publish: false`, must open the issue and publish nothing. Then close the issue and delete the branch.
- After the first run, no workflow other than `vendor.yml` is enabled in the fork.

**Stacks change.**

- `./scripts/validate-stack.sh duowave` and `docker compose -f stacks/duowave.yaml config`.
- Renovate's config validator on `renovate.json`.
- The guard is run locally both ways: mismatched versions fail, matched versions pass.

**After deploying.**

- The gateway is healthy, `backups/` holds the pre-migration copy, and the station reconnects with a Yandex session.
- Live: "Алиса, включи музыку" plays. One of DuoWave's own answers works. **A follow-up after DuoWave's own question,
  routed to Yandex, is answered** (the case PR #3 left untested).
- The recognizer's `/health` reports `model: v4_rnnt`, `device: cuda`. `nvidia-smi` shows its VRAM beside Frigate's and
  Hindsight's. The median recognition time over the next utterances is compared with **344 ms**. Both numbers go into
  the as-built section, which the plan adds after deployment.

## 8. Risks

| Risk | Handling |
|---|---|
| A rebase applies cleanly but a patch no longer fits a refactored upstream | Step 5 tests catch what they cover; the stacks PR, deployed and tried by voice, is the gate |
| Upstream changes `Dockerfile.prod` or the build | The run fails and nothing is published; the failed run is the signal |
| Upstream rewrites history (no ancestor tag) | Step 1 fails and opens the issue |
| A new upstream workflow runs in the fork | Step 8 disables it, on every daily run |
| GitHub keeps a fork's schedules off | The plan checks that the first scheduled run happened, and toggles the workflow off and on by hand if not |
| GitHub stops the schedule after 60 days without activity | Accepted: upstream tagged 35 releases from 2026-11-09 to 2026-11-27, and each refresh push is activity. GitHub emails before it disables; re-enable by hand |
| The rebuilt image differs on every build | Only a new release or a new patch triggers a build (§2.2, step 2) |
| VRAM contention on the 4 GiB A400 | Accepted (§5); measured after the switch; CPU rollback is one image line |
| 0.20.0 migrations are one-way | Pre-migration copy in `backups/`; the restore is in the plan |

## 9. Rejected alternatives

- **Patch files** applied to the upstream tag, like `stacks/codex-lb` but with a source build: clumsy to write and
  refresh for Rust changes that are also sent upstream.
- **Merging each release into `vendor`:** merges pile up, and a fix upstream took in modified form does not drop out.
- **Building in stacks** (the `nod` pattern, with patches kept in stacks): our patches are source changes developed
  beside upstream PRs, so they belong in the fork.
- **Renovate in the fork with a fork PR to review:** two reviews per release for no extra safety; the stacks PR is the
  deploy gate.
- **A manual-only refresh:** releases would wait for someone to remember.
- **Building `asr` in the fork:** a heavy Python/ML image rebuilt for no change of ours.
- **A measured CUDA trial before switching:** declined; the switch is outright, measured afterwards.
- **The fork starting Renovate in stacks after each build:** it would save up to a day of lag but needs a cross-repo
  token.
- **A `push` trigger on `vendor`:** it loops on the workflow's own push and republishes new digests.

## 10. Follow-ups (explicitly out of scope)

- Once upstream releases PR #3 unchanged, the rebase drops our commit by itself (it becomes empty). If upstream changed
  it, the conflict issue says so and the commit is removed by hand.
- Other upstream images (`tts`) and other targets (arm64, the station's YAM package) are not built.
- If the up-to-a-day lag between an upstream release and our gateway tag ever matters, add the cross-repo trigger
  rejected in §9.
