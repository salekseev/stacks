# DuoWave gateway from our fork, with CUDA recognition — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stacks runs a DuoWave gateway that our fork `salekseev/duowave` builds and refreshes onto every upstream
release by itself, next to upstream's CUDA recognizer, with one reviewed stacks PR per release.

**Architecture:** In the fork, the default branch `vendor` holds the latest upstream release plus the pipeline commits
and our fixes. A daily workflow `vendor.yml` rebases it onto each new release, tests it, builds upstream's
`Dockerfile.prod` and publishes `ghcr.io/salekseev/duowave-gateway:<version>-vendor`. In stacks,
`stacks/duowave.yaml` pins that image and upstream's `asr-cuda` by digest. A Renovate group moves both in one PR, and a
CI job fails while their versions differ.

**Tech Stack:** GitHub Actions (octo-sts, docker/build-push-action, dtolnay/rust-toolchain), Bash, Docker Compose,
Renovate, Rust (cargo, the DuoWave workspace), GHCR, Portainer on TrueNAS (silverstone), NVIDIA RTX A400.

**Spec:** `docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md`. Section numbers below (§) refer to it.

---

## Ground rules for whoever executes this

- **Two repositories:**
  - The fork's clone: `~/src/github.com/salekseev/duowave`, with remotes `origin` = `salekseev/duowave` and
    `upstream` = `duowaveai/duowave`.
  - The stacks worktree: `~/src/github.com/salekseev/stacks-duowave-vendor`, on branch `feat/duowave-vendor-images`,
    which already holds the spec commit.
- **silverstone** is reached as `ssh silverstone.local`, and `sudo -n` works there without a password. Never print
  secret files, `.env` contents or tokens.
- **`[USER]`** marks a step only the user can do: a GitHub settings page, a Portainer button, or speaking to the
  speaker. Stop and ask for it. Do not work around it.
- **Commits** end with the trailer `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. PR bodies end with
  `🤖 Generated with [Claude Code](https://claude.com/claude-code)`.
- **Starting state (2026-11-28):**
  - The speaker runs a hand-built test gateway, `localhost/duowave-gateway:0.19.2-approval-582a9e9`, started outside
    Portainer from `/root/dw-test/duowave-test.yaml`.
  - Upstream PR [duowaveai/duowave#3](https://github.com/duowaveai/duowave/pull/3) (commit `e34f9ba`, branch
    `fix/yandex-answer-without-approval`) is open.
  - `/root/dw-test/duowave-deployed.yaml` is the file Portainer deployed (stacks `a9d96fa`), the way back from the test
    container.

## File map

| Repository | File | Responsibility |
|---|---|---|
| fork | `.github/vendor/plan.sh` (create) | Pure planning: which release is newest, which one `vendor` is on, whether to build |
| fork | `.github/vendor/plan_test.sh` (create) | Tests for `plan.sh` in a throwaway git repo |
| fork | `.github/workflows/vendor.yml` (create) | The refresh: rebase, test, build, publish, push, keep other workflows off, issues |
| fork | `.github/chainguard/vendor.sts.yaml` (create) | octo-sts trust policy: `contents` + `workflows` write for `vendor.yml` on `vendor` |
| stacks | `scripts/check-duowave-versions.sh` (create) | Fails unless the gateway and `asr-cuda` in `stacks/duowave.yaml` are one release |
| stacks | `.github/workflows/ci.yml` (modify) | Runs that check when `stacks/duowave.yaml` changes |
| stacks | `renovate.json` (modify) | The `duowave` group: both images, one PR, no automerge |
| stacks | `stacks/duowave.yaml` (modify) | Our gateway image, `asr-cuda` on the GPU, the corrected header |
| stacks | `docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md` (modify, last task) | As-built record |

---

## Part A — the fork

### Task 1: Start `vendor` and the release planner

**Files:**
- Create: `~/src/github.com/salekseev/duowave/.github/vendor/plan_test.sh`
- Create: `~/src/github.com/salekseev/duowave/.github/vendor/plan.sh`

- [ ] **Step 1: Create the branch on v0.19.2**

```bash
cd ~/src/github.com/salekseev/duowave
git status --short            # expected: no output (clean)
git fetch --quiet upstream --tags
git switch -c vendor v0.19.2
git log --oneline -1          # expected: 5ed024b DuoWave 0.19.2: Alice answers after our questions
```

- [ ] **Step 2: Write the failing test**

Create `.github/vendor/plan_test.sh`:

```bash
#!/usr/bin/env bash
# Tests for plan.sh. Run: bash .github/vendor/plan_test.sh
set -euo pipefail

plan=$(cd "$(dirname "$0")" && pwd)/plan.sh
failed=0

check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    failed=1
  fi
}

repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT
cd "$repo"
git init -q -b main
git config user.email test@example.invalid
git config user.name test
commit() { git commit -q --allow-empty -m "$1"; }

commit one && git tag v0.9.0
commit two && git tag v0.19.2
commit three && git tag v0.20.0
commit four && git tag v0.21.0-rc.1
git switch -q -c vendor v0.19.2
commit pipeline
commit fix

# tags: the newest release (version order, not text order; no pre-releases), and the newest release under the branch.
out=$("$plan" tags vendor)
check "latest is the highest release" "latest=v0.20.0" "$(grep '^latest=' <<<"$out")"
check "base is the newest release under the branch" "base=v0.19.2" "$(grep '^base=' <<<"$out")"
check "version is latest without the v" "version=0.20.0" "$(grep '^version=' <<<"$out")"
check "head is the branch tip" "head=$(git rev-parse vendor)" "$(grep '^head=' <<<"$out")"

# tags: a branch with no release under it fails.
git switch -q --orphan stray
commit stray
if "$plan" tags stray >/dev/null 2>&1; then check "no base fails" "exit 1" "exit 0"; else check "no base fails" "exit 1" "exit 1"; fi

# decide: whether to build.
decide() { EVENT=$1 LATEST=$2 BASE=$3 HEAD=$4 PUBLISHED=$5 "$plan" decide | grep '^build='; }
check "new release builds" "build=true" "$(decide schedule v0.20.0 v0.19.2 abc abc)"
check "nothing published builds" "build=true" "$(decide schedule v0.20.0 v0.20.0 abc '')"
check "a new patch builds" "build=true" "$(decide schedule v0.20.0 v0.20.0 abc def)"
check "up to date on schedule does nothing" "build=false" "$(decide schedule v0.20.0 v0.20.0 abc abc)"
check "by hand always builds" "build=true" "$(decide workflow_dispatch v0.20.0 v0.20.0 abc abc)"

exit "$failed"
```

- [ ] **Step 3: Run it and watch it fail**

Run: `chmod +x .github/vendor/plan_test.sh && bash .github/vendor/plan_test.sh; echo "exit=$?"`
Expected: `.../.github/vendor/plan.sh: No such file or directory` and `exit=127`.

- [ ] **Step 4: Write the planner**

Create `.github/vendor/plan.sh`:

```bash
#!/usr/bin/env bash
# What the vendor workflow (.github/workflows/vendor.yml) has to do.
#
#   plan.sh tags <branch>   latest=, base=, version=, head=
#     latest: the highest upstream release tag vX.Y.Z (no pre-releases); fetch upstream's tags first.
#     base:   the newest release tag that is an ancestor of <branch>; none fails.
#   plan.sh decide          build=, reason=   from EVENT, LATEST, BASE, HEAD and PUBLISHED
#     PUBLISHED: the org.opencontainers.image.revision of the published <base version>-vendor image, empty if none.
#
# Design: salekseev/stacks, docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md §2.2.
set -euo pipefail

releases() {
  git tag -l 'v*' --sort=-version:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true
}

tags() {
  local branch=$1 latest base="" tag
  latest=$(releases | head -n 1)
  if [ -z "$latest" ]; then
    echo "no upstream release tags: fetch them first" >&2
    exit 1
  fi
  for tag in $(releases); do
    if git merge-base --is-ancestor "$tag" "$branch"; then
      base=$tag
      break
    fi
  done
  if [ -z "$base" ]; then
    echo "no upstream release is an ancestor of $branch" >&2
    exit 1
  fi
  echo "latest=$latest"
  echo "base=$base"
  echo "version=${latest#v}"
  echo "head=$(git rev-parse "$branch")"
}

decide() {
  : "${EVENT:?}" "${LATEST:?}" "${BASE:?}" "${HEAD:?}"
  local published=${PUBLISHED:-} reason
  if [ "$LATEST" != "$BASE" ]; then
    reason="upstream released $LATEST; vendor is on $BASE"
  elif [ -z "$published" ]; then
    reason="no ${BASE#v}-vendor image is published"
  elif [ "$published" != "$HEAD" ]; then
    reason="vendor is at $HEAD, the image was built from $published"
  elif [ "$EVENT" = workflow_dispatch ]; then
    reason="started by hand"
  else
    echo "build=false"
    echo "reason=${BASE#v}-vendor is up to date with $HEAD"
    return
  fi
  echo "build=true"
  echo "reason=$reason"
}

case "${1:-}" in
  tags) tags "${2:?usage: plan.sh tags <branch>}" ;;
  decide) decide ;;
  *)
    echo "usage: plan.sh tags <branch> | plan.sh decide" >&2
    exit 2
    ;;
esac
```

- [ ] **Step 5: Run the test and watch it pass**

Run: `chmod +x .github/vendor/plan.sh && bash .github/vendor/plan_test.sh; echo "exit=$?"`
Expected: ten lines starting `ok   ` (from `latest is the highest release` to `by hand always builds`) and `exit=0`.

Run: `docker run --rm -v "$PWD:/mnt" -w /mnt docker.io/koalaman/shellcheck:v0.10.0 .github/vendor/plan.sh .github/vendor/plan_test.sh; echo "exit=$?"`
Expected: no findings, `exit=0`.

- [ ] **Step 6: Commit**

```bash
git add .github/vendor/plan.sh .github/vendor/plan_test.sh
git commit -F - <<'EOF'
Plan each vendor refresh from upstream's release tags.

plan.sh tags finds the newest upstream release and the release vendor is
on; plan.sh decide says whether a run builds: a new release, no image yet,
or vendor ahead of the published image, and always when started by hand.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 2: The refresh workflow and its token policy

**Files:**
- Create: `~/src/github.com/salekseev/duowave/.github/workflows/vendor.yml`
- Create: `~/src/github.com/salekseev/duowave/.github/chainguard/vendor.sts.yaml`

- [ ] **Step 1: Write the workflow**

Create `.github/workflows/vendor.yml`:

```yaml
# Keeps `vendor` (this fork's default branch) on the newest upstream DuoWave release with our patches on top, tests
# them, and publishes the gateway as ghcr.io/salekseev/duowave-gateway:<version>-vendor for salekseev/stacks.
#
# vendor = the newest upstream release + the commits that add this pipeline + our fixes. A scheduled run builds only
# when upstream released, when nothing is published for the current version yet, or when `vendor` moved past the
# published image (a patch was added); a run started by hand always builds. There is no push trigger: this workflow's
# own force-push would start it again and publish a new digest each time.
#
# The image is pushed only after it passed its checks and the branch token was granted, so a failed run publishes
# nothing. A patch that no longer applies opens an issue here; stacks keeps running the current image.
# Upstream's own workflows stay disabled in this fork: every publishing run disables any new one a rebase brings, and
# re-enables this one, so GitHub's 60-day inactivity rule does not stop the schedule.
#
# Design: salekseev/stacks, docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md
name: vendor

on:
  schedule:
    - cron: '41 5 * * *'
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
  IMAGE: ghcr.io/salekseev/duowave-gateway
  UPSTREAM: https://github.com/duowaveai/duowave.git

jobs:
  refresh:
    runs-on: ubuntu-latest
    timeout-minutes: 120
    env:
      REF: ${{ inputs.ref || 'vendor' }}
      PUBLISH: ${{ github.event_name == 'schedule' || (inputs.publish && inputs.ref == 'vendor') }}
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

      - uses: dtolnay/rust-toolchain@b725eda525362e7cf34af9a7243cac1e3f01a7ec # stable, 10.11.2026
        if: steps.plan.outputs.build == 'true'

      - uses: swatinem/rust-cache@d1527c8f67ef9af357290475d4af4b0fab8f12e0 # v2.9.3
        if: steps.plan.outputs.build == 'true'

      - name: Test our patches
        if: steps.plan.outputs.build == 'true'
        run: cargo test -p duowave-ears --features yandex-station

      - uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1
        if: steps.plan.outputs.build == 'true'

      # Built into the local daemon only; it is pushed further down, once the checks and the branch token are through.
      # DUOWAVE_PACKAGES_FEED is the catalog upstream's release builds in. The update feed stays empty: Renovate brings
      # new versions to stacks.
      - name: Build the gateway
        if: steps.plan.outputs.build == 'true'
        uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
        with:
          context: .
          file: Dockerfile.prod
          target: production
          platforms: linux/amd64
          provenance: false
          load: true
          push: false
          build-args: |
            DUOWAVE_PACKAGES_FEED=https://packages.duowave.app/catalog.json
          tags: ${{ env.IMAGE }}:${{ steps.tags.outputs.version }}-vendor
          labels: |
            org.opencontainers.image.source=https://github.com/${{ github.repository }}
            org.opencontainers.image.revision=${{ steps.head.outputs.sha }}
            org.opencontainers.image.version=${{ steps.tags.outputs.version }}-vendor
          cache-from: type=gha,scope=gateway
          cache-to: type=gha,scope=gateway,mode=max,ignore-error=true

      - name: The image is the version it says
        if: steps.plan.outputs.build == 'true'
        env:
          VERSION: ${{ steps.tags.outputs.version }}
        run: docker run --rm --entrypoint duowave "$IMAGE:$VERSION-vendor" --version | grep -Fx "duowave $VERSION"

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

      - name: Keep upstream's workflows off, and this one on
        if: env.PUBLISH == 'true'
        run: |
          gh workflow list --all --json path,state \
            --jq '.[] | select(.state == "active" and .path != ".github/workflows/vendor.yml") | .path' \
            | while read -r path; do gh workflow disable "$(basename "$path")"; done
          gh workflow enable vendor.yml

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

- [ ] **Step 2: Write the trust policy**

Create `.github/chainguard/vendor.sts.yaml`:

```yaml
# octo-sts: a short-lived token for .github/workflows/vendor.yml to force-push the rebased `vendor`. The built-in
# GITHUB_TOKEN cannot push changes to workflow files. Only runs on `vendor` (the default branch) qualify.
# This repository was created after GitHub's July 2026 change, so its OIDC subject is the immutable form
# repo:OWNER@OWNER_ID/REPO@REPO_ID (GET /repos/salekseev/duowave/actions/oidc/customization/sub).
issuer: https://token.actions.githubusercontent.com
subject: repo:salekseev@100800/duowave@1473396004:ref:refs/heads/vendor

permissions:
  contents: write
  workflows: write
  metadata: read
```

- [ ] **Step 3: Lint**

Run: `docker run --rm -v "$PWD:/repo" -w /repo docker.io/rhysd/actionlint:1.7.7 -no-color -oneline .github/workflows/vendor.yml; echo "exit=$?"`
Expected: no findings, `exit=0`. The image includes shellcheck, so the `run:` scripts are checked too.

- [ ] **Step 4: Commit**

```bash
git add .github/workflows/vendor.yml .github/chainguard/vendor.sts.yaml
git commit -F - <<'EOF'
Refresh vendor onto each upstream release and publish the gateway.

Daily and on demand: rebase onto the newest release, test duowave-ears,
build Dockerfile.prod with upstream's packages catalog and check it, then
take an octo-sts token, publish ghcr.io/salekseev/duowave-gateway:<version>-vendor
and force-push vendor. Every publishing run keeps upstream's workflows
disabled and this one enabled. A patch that no longer applies opens an
issue and publishes nothing.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 3: Put the fix on `vendor`

**Files:** none new. This cherry-picks PR #3's commit exactly as it went upstream (§6, step 1).

- [ ] **Step 1: Cherry-pick**

```bash
git cherry-pick e34f9ba
git log --oneline v0.19.2..vendor
```
Expected: no conflict, and three commits: `Let Yandex answer the requests we send it, without the station's wait.`,
`Refresh vendor onto each upstream release and publish the gateway.` and `Plan each vendor refresh from upstream's
release tags.`

- [ ] **Step 2: The fix still passes on 0.19.2**

Run: `cargo fmt --all --check && cargo test -p duowave-ears --all-targets --features yandex-station 2>&1 | grep -E "lets_yandex_answer|test result"`
Expected: `... lets_yandex_answer_a_request_the_station_asked_it_to_hold ... ok` and
`test result: ok. 198 passed; 0 failed`.

### Task 4: Fork settings and the first push

- [ ] **Step 1 `[USER]`: Install octo-sts on the fork**

Open https://github.com/apps/octo-sts, choose **Configure** for the `salekseev` account, and add the repository
`salekseev/duowave`. It is already installed for `salekseev/stacks`. Without it, Task 5 fails at
"Token to push the branch".

- [ ] **Step 2: Turn on issues** (forks start with them off)

```bash
gh repo edit salekseev/duowave --enable-issues
gh api repos/salekseev/duowave --jq .has_issues
```
Expected: `true`

- [ ] **Step 3: Push `vendor` and make it the default branch**

```bash
git push -u origin vendor
gh repo edit salekseev/duowave --default-branch vendor
gh api repos/salekseev/duowave --jq .default_branch
```
Expected: `vendor`

- [ ] **Step 4: Disable upstream's workflows**

```bash
gh workflow list -R salekseev/duowave --all --json path,state \
  --jq '.[] | select(.state == "active" and .path != ".github/workflows/vendor.yml") | .path' \
  | while read -r path; do gh workflow disable -R salekseev/duowave "$(basename "$path")"; done
gh workflow list -R salekseev/duowave --all --json name,state --jq '.[] | "\(.state) \(.name)"'
```
Expected: `active vendor`, and every other line `disabled_manually` (ci, mirror-check, release, station emulator,
warm-cache, yam-registry, plus any others listed). GitHub registers `vendor.yml` shortly after the push. If it is not
listed yet, wait a minute and list again before going on.

### Task 5: First run: rebase onto v0.20.0 and publish

- [ ] **Step 1: Start it by hand**

```bash
gh workflow run vendor.yml -R salekseev/duowave --ref vendor
sleep 5
run=$(gh run list -R salekseev/duowave --workflow vendor.yml --limit 1 --json databaseId --jq '.[0].databaseId')
echo "$run"
```

- [ ] **Step 2: Wait for it**

Run: `gh run watch "$run" -R salekseev/duowave --exit-status --interval 60`
Expected: success, in 20 to 60 minutes; the Rust release build dominates. On failure, read
`gh run view "$run" -R salekseev/duowave --log-failed` and fix the cause before going on.

- [ ] **Step 3: The run did the real refresh**

Run: `gh run view "$run" -R salekseev/duowave --log | cut -f3- | grep -E "ok   |reason=|lets_yandex_answer|test result:" | head -20`
Expected:
- ten `ok   ` planner lines;
- `reason=upstream released v0.20.0; vendor is on v0.19.2`;
- `lets_yandex_answer_a_request_the_station_asked_it_to_hold ... ok`;
- every `test result:` line is `ok` with `0 failed`, and the library's says `200 passed`. Doc tests add their own
  lines.

- [ ] **Step 4: `vendor` is on v0.20.0 with our three commits**

```bash
git fetch --quiet origin
git merge-base --is-ancestor v0.20.0 origin/vendor && echo "on v0.20.0"
git log --oneline v0.20.0..origin/vendor
```
Expected: `on v0.20.0`, then the same three commit subjects as Task 3, Step 1.

- [ ] **Step 5 `[USER]`: Make the package public**

Open https://github.com/users/salekseev/packages/container/duowave-gateway/settings. Under **Danger Zone →
Change visibility**, choose **Public** and confirm with the package name.

- [ ] **Step 6: The published image is what it says**

```bash
t=$(curl -s "https://ghcr.io/token?scope=repository:salekseev/duowave-gateway:pull" | jq -r .token)
curl -s -o /dev/null -w 'anonymous tags/list: %{http_code}\n' -H "Authorization: Bearer $t" https://ghcr.io/v2/salekseev/duowave-gateway/tags/list
docker buildx imagetools inspect ghcr.io/salekseev/duowave-gateway:0.20.0-vendor --format '{{json .Image}}' \
  | jq -r '.config.Labels["org.opencontainers.image.revision"]'
git rev-parse origin/vendor
docker run --rm --entrypoint duowave ghcr.io/salekseev/duowave-gateway:0.20.0-vendor --version
docker run --rm --entrypoint sh ghcr.io/salekseev/duowave-gateway:0.20.0-vendor -c 'grep -c packages.duowave.app/catalog.json "$(command -v duowave)"'
```
Expected: `anonymous tags/list: 200`, two identical SHAs, `duowave 0.20.0`, and `1` (the package catalog is built
in; the hand-built test gateway of 2026-11-28 had `0`).

- [ ] **Step 7: Only `vendor.yml` is enabled**

Run: `gh workflow list -R salekseev/duowave --all --json name,state --jq '.[] | select(.state == "active") | .name'`
Expected: exactly `vendor`

### Task 6: Prove the conflict path once

- [ ] **Step 1: A scratch branch that cannot rebase**

It starts from the pre-rebase `vendor` (still the local branch `vendor`), so it carries the pipeline. The workspace
version line changed between v0.19.2 and v0.20.0, so editing it conflicts for sure.

```bash
cd ~/src/github.com/salekseev/duowave
git switch -c vendor-conflict-test vendor
sed -i '12s/^version = "0.19.2"$/version = "0.19.2-conflict-test"/' Cargo.toml
git diff --stat          # expected: Cargo.toml | 2 +-
git commit -qam "Conflict-path test for the vendor workflow (delete me)."
git push -u origin vendor-conflict-test
before=$(docker buildx imagetools inspect ghcr.io/salekseev/duowave-gateway:0.20.0-vendor --format '{{json .Manifest}}' | jq -r .digest)
```

- [ ] **Step 2: Run it without publishing**

```bash
gh workflow run vendor.yml -R salekseev/duowave --ref vendor -f ref=vendor-conflict-test -f publish=false
sleep 5
run=$(gh run list -R salekseev/duowave --workflow vendor.yml --limit 1 --json databaseId --jq '.[0].databaseId')
gh run watch "$run" -R salekseev/duowave --interval 30 || true
gh run view "$run" -R salekseev/duowave --json conclusion --jq .conclusion
gh issue list -R salekseev/duowave --state open --json number,title --jq '.[] | "\(.number) \(.title)"'
after=$(docker buildx imagetools inspect ghcr.io/salekseev/duowave-gateway:0.20.0-vendor --format '{{json .Manifest}}' | jq -r .digest)
[ "$before" = "$after" ] && echo "nothing published"
```
Expected: conclusion `failure`; one issue `<n> vendor: patches do not apply to v0.20.0`, whose body names
`Conflict-path test for the vendor workflow (delete me).`; and `nothing published`.

- [ ] **Step 3: Clean up**

```bash
n=$(gh issue list -R salekseev/duowave --state open --search 'in:title "vendor: patches do not apply"' --json number --jq '.[0].number')
gh issue close "$n" -R salekseev/duowave --comment "Conflict-path test of the vendor workflow; it behaved."
git push origin --delete vendor-conflict-test
git switch vendor && git branch -D vendor-conflict-test
git reset --hard origin/vendor     # the local vendor follows the rebased one from here on
git log --oneline -1
```
Expected: the last line is the fix commit, now on v0.20.0.

---

## Part B — stacks

All of Part B runs in `~/src/github.com/salekseev/stacks-duowave-vendor` (branch `feat/duowave-vendor-images`).

### Task 7: The version guard

**Files:**
- Create: `scripts/check-duowave-versions.sh`

- [ ] **Step 1: Write the checks first and watch them fail**

```bash
cd ~/src/github.com/salekseev/stacks-duowave-vendor
d=$(printf 'a%.0s' {1..64}); t=$(mktemp -d)
printf '    image: ghcr.io/salekseev/duowave-gateway:0.20.0-vendor@sha256:%s\n    image: ghcr.io/duowaveai/duowave/asr-cuda:0.20.0@sha256:%s\n' "$d" "$d" > "$t/match.yaml"
printf '    image: ghcr.io/salekseev/duowave-gateway:0.20.0-vendor@sha256:%s\n    image: ghcr.io/duowaveai/duowave/asr-cuda:0.21.0@sha256:%s\n' "$d" "$d" > "$t/mismatch.yaml"
printf '    image: ghcr.io/duowaveai/duowave/gateway:0.20.0\n    image: ghcr.io/duowaveai/duowave/asr-cuda:0.20.0\n' > "$t/upstream.yaml"
for f in match mismatch upstream; do ./scripts/check-duowave-versions.sh "$t/$f.yaml"; echo "  → $f exit=$?"; done
```
Expected: three `No such file or directory` errors (exit 127).

- [ ] **Step 2: Write the script**

Create `scripts/check-duowave-versions.sh`:

```bash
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
```

- [ ] **Step 3: Run the checks again**

Run: `chmod +x scripts/check-duowave-versions.sh && for f in match mismatch upstream; do ./scripts/check-duowave-versions.sh "$t/$f.yaml"; echo "  → $f exit=$?"; done; rm -rf "$t"`
Expected:
```
duowave: the gateway and asr-cuda are both 0.20.0
  → match exit=0
::error file=/tmp/.../mismatch.yaml::the gateway is 0.20.0-vendor but asr-cuda is 0.21.0: waiting for the vendor build of 0.21.0 (salekseev/duowave, workflow vendor)
  → mismatch exit=1
::error file=/tmp/.../upstream.yaml::expected an image ghcr.io/salekseev/duowave-gateway:<version>-vendor and an image ghcr.io/duowaveai/duowave/asr-cuda:<version>
  → upstream exit=1
```
Run: `docker run --rm -v "$PWD:/mnt" -w /mnt docker.io/koalaman/shellcheck:v0.10.0 scripts/check-duowave-versions.sh; echo "exit=$?"`
Expected: `exit=0`

- [ ] **Step 4: Commit**

```bash
git add scripts/check-duowave-versions.sh
git commit -F - <<'EOF'
feat(duowave): check that the gateway and asr-cuda are one release

The gateway is our vendor build and arrives up to a day after upstream's
asr-cuda of the same release; this fails a stack file that pairs them
across releases.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 8: Run the guard in CI

**Files:**
- Modify: `.github/workflows/ci.yml`

- [ ] **Step 1: Add the output and its paths to `changes`**

In `.github/workflows/ci.yml`, replace:
```yaml
      hermes-gateway: ${{ steps.paths.outputs.hermes-gateway }}
    steps:
```
with:
```yaml
      hermes-gateway: ${{ steps.paths.outputs.hermes-gateway }}
      duowave: ${{ steps.paths.outputs.duowave }}
    steps:
```
and replace:
```yaml
          touched hermes-sandbox '^(stacks/hermes-sandbox/|stacks/hermes\.yaml$|\.github/workflows/(hermes-sandbox-image|ci)\.yml$)'
```
with:
```yaml
          touched hermes-sandbox '^(stacks/hermes-sandbox/|stacks/hermes\.yaml$|\.github/workflows/(hermes-sandbox-image|ci)\.yml$)'
          touched duowave '^(stacks/duowave\.yaml$|scripts/check-duowave-versions\.sh$|\.github/workflows/ci\.yml$)'
```

- [ ] **Step 2: Add the job and require it**

Replace:
```yaml
  ci:
    needs: [changes, nod, codex-lb, hermes-sandbox, hermes-gateway]
```
with:
```yaml
  # Our DuoWave gateway and upstream's asr-cuda must be one release (scripts/check-duowave-versions.sh).
  duowave:
    needs: changes
    if: needs.changes.outputs.duowave == 'true'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - name: The gateway and asr-cuda are one release
        run: ./scripts/check-duowave-versions.sh

  ci:
    needs: [changes, nod, codex-lb, hermes-sandbox, hermes-gateway, duowave]
```

- [ ] **Step 3: Lint**

Run: `docker run --rm -v "$PWD:/repo" -w /repo docker.io/rhysd/actionlint:1.7.7 -no-color -oneline .github/workflows/ci.yml; echo "exit=$?"`
Expected: `exit=0`

- [ ] **Step 4: Commit**

```bash
git add .github/workflows/ci.yml
git commit -F - <<'EOF'
ci(duowave): fail a PR whose gateway and asr-cuda versions differ

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 9: The Renovate group

**Files:**
- Modify: `renovate.json` (a new last entry of `packageRules`, after the `cliproxyapi` group)

- [ ] **Step 1: Add the rule**

In `renovate.json`, replace:
```json
      "groupName": "cliproxyapi",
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
      "groupName": "cliproxyapi",
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
    {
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
      "labels": [
        "dependencies",
        "renovate"
      ]
    }
  ],
```

- [ ] **Step 2: Validate**

Run: `jq -e '.packageRules[-1].groupName == "duowave"' renovate.json && npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -2`
Expected: `true`, then `INFO: Config validated successfully against 1 file(s)`.

- [ ] **Step 3: Commit**

```bash
git add renovate.json
git commit -F - <<'EOF'
chore(renovate): move our DuoWave gateway and asr-cuda together, no automerge

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 10: Switch `stacks/duowave.yaml`

**Files:**
- Modify: `stacks/duowave.yaml`: the header (lines 20–34), the `asr` service (lines 37–46), and the gateway image
  (line 49)

- [ ] **Step 1: Read both digests**

```bash
gateway_digest=$(docker buildx imagetools inspect ghcr.io/salekseev/duowave-gateway:0.20.0-vendor --format '{{json .Manifest}}' | jq -r .digest)
asr_digest=$(docker buildx imagetools inspect ghcr.io/duowaveai/duowave/asr-cuda:0.20.0 --format '{{json .Manifest}}' | jq -r .digest)
echo "$gateway_digest $asr_digest"
```
Expected: two `sha256:` digests. On 2026-11-28 the `asr-cuda:0.20.0` index was
`sha256:96641cf2e15482c8994b7e77c29239234d18807e66156b3387692ade07567228`; if it differs now, use the one printed.

- [ ] **Step 2: Correct the header**

Replace lines 20–34 (from `# The published gateway image has no local recognizer.` through
`#         ghcr.io/duowaveai/duowave/asr:0.19.2`) with the text below. The old `Images:` lines are dropped: Renovate
never updates comments, so they went stale (they said 0.19.2 while asr ran 0.20.0).

```yaml
# The gateway is our build of DuoWave, not upstream's image. salekseev/duowave's
# default branch `vendor` is the newest upstream release plus our fixes; its
# `vendor` workflow rebases them onto each release, tests them, and publishes
# ghcr.io/salekseev/duowave-gateway:<version>-vendor. Today's fix is
# answer_without_approval (duowaveai/duowave#3): the station asks Yandex to
# wait for its approval, and without the fix every request the gateway relays
# to Yandex goes unanswered ("Яндекс не ответил"). Renovate moves the gateway
# and asr-cuda together in one reviewed PR; the ci job `duowave` fails while
# their versions differ.
# Design: docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md
#
# The gateway image has no recognizer of its own. Hearing is upstream's GigaAM
# image, its CUDA build, on silverstone's RTX A400 (4 GiB, shared with Frigate,
# Hindsight and Plex). GIGAAM_MODEL is pinned: a new container does not
# remember a model chosen before, and a pinned model that fails to load stops
# the server instead of falling back. The weights stay in the cache: v4_rnnt
# (~490 MB, fetched at the first start) and the earlier v3_e2e_rnnt, kept for
# going back. Back to the CPU: image ghcr.io/duowaveai/duowave/asr:<version>,
# GIGAAM_DEVICE cpu, no deploy block. The recognizer is not published on the
# host. This file has no build: key: Portainer Git deploy builds whenever
# build: is present, and that build cannot write inside the Portainer
# container.
#
# LLM_API_KEY is taken at start from OPENAI_API_KEY in the existing host file,
# mounted by the daemon. Portainer does not open that file. The data directory
# must exist and be writable by uid 1000 before the first start:
#   install -d -o 1000 -g 1000 /mnt/spool/apps/data/duowave
```

(The old lines 28–31, the `LLM_API_KEY …` paragraph, are part of the replaced range and come back unchanged as its
last four lines.)

- [ ] **Step 3: Switch the recognizer to CUDA**

Replace the `asr` service:
```yaml
  asr:
    image: ghcr.io/duowaveai/duowave/asr:0.20.0@sha256:a3bab52e9893d1a39118b780e1ee68caec2a3541e839384bb95bb7512d0856bb
    container_name: duowave-asr
    restart: unless-stopped
    environment:
      GIGAAM_DEVICE: cpu
    networks:
      - hear
    volumes:
      - /mnt/spool/apps/data/duowave/asr-cache:/cache
```
with:
```yaml
  asr:
    image: ghcr.io/duowaveai/duowave/asr-cuda:0.20.0@ASR_DIGEST
    container_name: duowave-asr
    restart: unless-stopped
    environment:
      GIGAAM_DEVICE: cuda
      GIGAAM_MODEL: v4_rnnt
    networks:
      - hear
    volumes:
      - /mnt/spool/apps/data/duowave/asr-cache:/cache
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: 1
              capabilities: [gpu]
```

- [ ] **Step 4: Switch the gateway**

Replace:
```yaml
    image: ghcr.io/duowaveai/duowave/gateway:0.19.2@sha256:c1d4ef389eff3fb2d6769cb208dc9246443df2c8c2f4dca9295e3e22eeb34834
```
with:
```yaml
    image: ghcr.io/salekseev/duowave-gateway:0.20.0-vendor@GATEWAY_DIGEST
```
Then fill in both digests from Step 1 and make sure no marker is left:
```bash
sed -i -e "s#@ASR_DIGEST#@${asr_digest}#" -e "s#@GATEWAY_DIGEST#@${gateway_digest}#" stacks/duowave.yaml
grep -c -E 'ASR_DIGEST|GATEWAY_DIGEST' stacks/duowave.yaml    # expected: 0
```

- [ ] **Step 5: Validate**

`scripts/validate-stack.sh` calls Compose v1 (`docker-compose`), which is not installed here, so validate with v2:

```bash
docker compose -f stacks/duowave.yaml config --quiet && echo "compose: ok"
./scripts/check-duowave-versions.sh
docker compose -f stacks/duowave.yaml config --format json | jq -c '{gateway: .services.gateway.image, asr: .services.asr.image, env: .services.asr.environment, gpu: .services.asr.deploy.resources.reservations.devices}'
git diff --check && echo "whitespace: ok"
```
Expected:
- `compose: ok`;
- `duowave: the gateway and asr-cuda are both 0.20.0`;
- one JSON line with the two digest-pinned images, `{"GIGAAM_DEVICE":"cuda","GIGAAM_MODEL":"v4_rnnt"}` and
  `[{"capabilities":["gpu"],"count":1,"driver":"nvidia"}]`;
- `whitespace: ok`.

- [ ] **Step 6: Commit**

```bash
git add stacks/duowave.yaml
git commit -F - <<'EOF'
feat(duowave): run our gateway build and CUDA recognition

The gateway comes from salekseev/duowave's vendor workflow (the newest
release plus answer_without_approval, duowaveai/duowave#3), and the
recognizer is upstream's asr-cuda on the A400 with GIGAAM_MODEL pinned
to v4_rnnt. The header no longer names versions Renovate cannot update,
and the GigaAM CDN note is current.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

### Task 11: The stacks PR

- [ ] **Step 1: Push and open it**

```bash
git push -u origin feat/duowave-vendor-images
gh pr create --base master --title "feat(duowave): run the gateway from our fork's vendor build, recognition on CUDA" --body-file - <<'EOF'
## Summary
- `stacks/duowave.yaml` runs `ghcr.io/salekseev/duowave-gateway:0.20.0-vendor`: upstream 0.20.0 plus `answer_without_approval` (duowaveai/duowave#3), built and refreshed onto each upstream release by salekseev/duowave's `vendor` workflow. Without the fix, every request the gateway relays to Yandex goes unanswered.
- Recognition moves to upstream's `asr-cuda:0.20.0` on the RTX A400, with `GIGAAM_MODEL: v4_rnnt` pinned.
- A Renovate `duowave` group moves both images in one PR, never automerged. The new CI job `duowave` fails while their versions differ.
- Design: `docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md`. Plan: `docs/superpowers/plans/2026-11-28-duowave-vendor-images.md`.

## Deploying
The 0.20.0 gateway migrates its database on first start (0018–0020) and saves a copy to `/mnt/spool/apps/data/duowave/state/backups/` first. The plan's rollback section has the restore. Redeploy the `duowave` stack from Portainer after merging. That replaces the hand-built test gateway running since 2026-11-28.

## Test plan
- [ ] `ci` passes, including the new `duowave` job
- [ ] After the redeploy: gateway healthy, station reconnects, music plays from a voice request
- [ ] A follow-up after DuoWave's own question, routed to Yandex, is answered
- [ ] `asr` reports `device: cuda`, `model: v4_rnnt`; its VRAM and latency are recorded in the as-built section

🤖 Generated with [Claude Code](https://claude.com/claude-code)
EOF
```
Link the PR to the thread (T3: `link_pull_request` with its URL).

- [ ] **Step 2: CI**

Wait for the checks with the thread's PR watcher (T3: `watch_pull_request`), not a polling loop. Then read them once:
`gh pr checks` (from the worktree).
Expected: `ci` and `duowave` pass. The image jobs are skipped.

---

## Part C — deploy and record

### Task 12: Before merging, note the way back

- [ ] **Step 1: Record the pre-merge state on silverstone**

```bash
ssh silverstone.local 'sudo -n docker ps --filter name=duowave --format "{{.Names}} {{.Image}} {{.Status}}"; sudo -n ls -la /mnt/spool/apps/data/duowave/state/backups; nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader'
```
Expected:
- `duowave-gateway localhost/duowave-gateway:0.19.2-approval-582a9e9 Up … (healthy)` and `duowave-asr …asr:0.19.2… (healthy)`;
- one backup from 2026-11-22;
- GPU memory about 1.4 GiB of 4 GiB.

Keep this output for the as-built section.

### Task 13: Merge and redeploy

- [ ] **Step 1 `[USER]`: Merge the stacks PR**, then in Portainer open stack **duowave** → **Pull and redeploy**
  (Git), with "re-pull image" on.

- [ ] **Step 2: Both containers came up on the new images**

```bash
ssh silverstone.local 'for i in $(seq 1 30); do s=$(sudo -n docker inspect duowave-asr --format "{{.State.Health.Status}}" 2>/dev/null); [ "$s" = healthy ] && break; sleep 20; done; sudo -n docker ps --filter name=duowave --format "{{.Names}} {{.Image}} {{.Status}}"'
```
Expected:
- `duowave-gateway ghcr.io/salekseev/duowave-gateway:0.20.0-vendor@sha256:… Up … (healthy)`;
- `duowave-asr ghcr.io/duowaveai/duowave/asr-cuda:0.20.0@sha256:… Up … (healthy)`.

The recognizer can take minutes on first start while it downloads v4_rnnt.

- [ ] **Step 3: The migration kept its copy, and the station is back**

```bash
ssh silverstone.local 'sudo -n ls -la /mnt/spool/apps/data/duowave/state/backups; sudo -n docker logs --since 15m duowave-gateway 2>&1 | grep -E -i "migrat|Session .* (connected|yandexConnected)|ERROR" | cut -c1-180 | tail -8'
```
Expected: a new `duowave-2026-…sqlite` from the deploy time beside the 2026-11-22 one, and `connected: from
192.168.99.109` followed by `yandexConnected`. No `ERROR`.

- [ ] **Step 4: The recognizer is on the GPU with v4**

```bash
ssh silverstone.local 'sudo -n docker exec duowave-asr python -c "import json,urllib.request;print(json.load(urllib.request.urlopen(\"http://127.0.0.1:8090/health\")))"; nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv; nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader'
```
Expected: `'model': 'v4_rnnt', 'device': 'cuda'` with `'error': None`, a `python` compute process with its MiB, and
total GPU memory still under 4096 MiB.

### Task 14: Voice checks

Each check: the user speaks, then read the journal of the current session for that request.

```bash
# Prints the last request's route and Yandex outcome, for the session the station is connected to now.
journal() {
  ssh silverstone.local 'f=$(sudo -n sh -c "ls -t /mnt/spool/apps/data/duowave/sessions/*/*/events.jsonl" | head -1); sudo -n tail -n 400 "$f"' \
    | jq -r 'select(.kind=="route" or .kind=="yandexAnswer" or .kind=="answerTimeline" or (.dir=="in" and .kind=="voiceInput")) | "\(.ts[11:23]) \(.kind) \((.summary // "") | .[0:150])"' | tail -n 8
}
```

- [ ] **Step 1 `[USER]`: "Алиса, включи музыку"**, then run `journal`.
Expected: `route music → yandex`, then `yandexAnswer … answered "Включаю." … directives=…audio_play…`, and the user
hears music. Then "Алиса, стоп".

- [ ] **Step 2 `[USER]`: one of DuoWave's own answers**: "Алиса, сколько будет семь умножить на восемь?", then
  `journal`.
Expected: the route goes to the model (`route the model …`), and an `answerTimeline … spoken "…56…"`.

- [ ] **Step 3 `[USER]`: a follow-up after DuoWave's own question, routed to Yandex.** Ask something open that
  DuoWave answers with a question. On 2026-11-26, «Что включить?» came after an open request to play something. When it
  asks, name an artist. Then run `journal`.
Expected: a `voiceInput … activation` follow-up, then `route music → yandex` and `yandexAnswer … answered` with
`audio_play`. This is the case PR #3 left untested. If DuoWave does not ask a question back, try another open request.
Do not mark the step done until one follow-up is answered.

### Task 15: Measure recognition

- [ ] **Step 1: Latency since the deploy, against 344 ms on the CPU**

```bash
since=$(ssh silverstone.local 'sudo -n docker inspect duowave-asr --format "{{.State.StartedAt}}"' | cut -c1-19)
ssh silverstone.local 'sudo -n sh -c "cat /mnt/spool/apps/data/duowave/sessions/*/*/events.jsonl"' \
  | jq -r --arg since "$since" 'select(.kind=="voiceTimeline" and .ts >= $since) | .summary | capture("asr (?<asr>[0-9]+)ms")?.asr // empty' \
  | sort -n | awk '{a[NR]=$1} END {if (NR) printf "utterances=%d  asr ms: min=%d median=%d p90=%d max=%d\n", NR, a[1], a[int((NR+1)/2)], a[int(NR*0.9)], a[NR]; else print "no utterances yet"}'
```
Expected: one line. Use at least the utterances from Task 14, and more if a day of normal use has passed.

- [ ] **Step 2: VRAM beside the others**

Run: `ssh silverstone.local 'nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader; nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader'`
Record the recognizer's MiB and the total. If Plex is transcoding at that moment, say so in the record.

### Task 16: Clean up the test setup

- [ ] **Step 1: Remove the hand-built test files and image from silverstone**

```bash
ssh silverstone.local 'sudo -n rm -rf /root/dw-test && sudo -n docker image rm localhost/duowave-gateway:0.19.2-approval-582a9e9; sudo -n test -e /root/dw-test && echo "still there" || echo "dw-test removed"; sudo -n docker image ls localhost/duowave-gateway --format "{{.Repository}}:{{.Tag}}"'
```
Expected: `Untagged: localhost/duowave-gateway:0.19.2-approval-582a9e9` and `dw-test removed`, and no image listed.

- [ ] **Step 2: The next scheduled fork run does nothing** (check the day after Task 5)

Run: `gh run list -R salekseev/duowave --workflow vendor.yml --event schedule --limit 1 --json databaseId,conclusion --jq '.[0] | "\(.databaseId) \(.conclusion)"'`
Then run `gh run view <id> -R salekseev/duowave --log | grep -E "reason=|build="`.
Expected: `success`, `build=false` and `reason=0.20.0-vendor is up to date with <sha>`. If upstream released in the
meantime, the run builds instead; record that.

If no scheduled run is listed a day after Task 5, GitHub has kept the fork's schedule off. Turn it off and on, then
check again the next day:
```bash
gh workflow disable vendor.yml -R salekseev/duowave && gh workflow enable vendor.yml -R salekseev/duowave
gh workflow list -R salekseev/duowave --all --json name,state --jq '.[] | select(.name == "vendor") | .state'
```
Expected: `active`. Record in the as-built section whether this was needed.

### Task 17: Record the result

**Files:**
- Modify: `docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md` (append §11)

- [ ] **Step 1: A branch for the record**

```bash
cd ~/src/github.com/salekseev/stacks-duowave-vendor
git fetch --quiet origin
git switch -c docs/duowave-vendor-as-built origin/master
```

- [ ] **Step 2: Append the as-built section**

Append `## 11. As-built (<date of Task 13>)` to the spec, with these facts, each with the command output it came from:
- fork: the URL of the first `vendor` run and its rebase reason; the URL and closed issue number of the conflict
  test; the scheduled no-op run's id (Task 16, Step 2);
- the published gateway digest and its revision label;
- the deployed images (Task 13, Step 2) and the new backup file name (Task 13, Step 3);
- recognition: the model, device and VRAM (Task 13, Step 4 and Task 15, Step 2); the latency line next to the CPU
  baseline of median 344 ms, p90 655 ms (Task 15, Step 1);
- the three voice checks (Task 14), with each one's journal lines;
- anything that differed from this plan, and why.

- [ ] **Step 3: Commit and open the PR**

```bash
git add docs/superpowers/specs/2026-11-28-duowave-vendor-images-design.md
git commit -F - <<'EOF'
docs(duowave): as-built for the vendor gateway and CUDA recognition

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git push -u origin docs/duowave-vendor-as-built
gh pr create --base master --title "docs(duowave): as-built for the vendor gateway and CUDA recognition" --body "Records the first vendor runs, the deployed images, recognition on CUDA (VRAM, latency against the CPU baseline) and the voice checks.

🤖 Generated with [Claude Code](https://claude.com/claude-code)"
```
Link the PR to the thread.

---

## Rollback

**The gateway (after the 0.20.0 migration):**
1. Revert the stacks PR's merge commit on master, then **Pull and redeploy** `duowave` in Portainer. Stacks is then
   back on upstream `gateway:0.19.2`, which has the relay bug.
2. If the 0.19.2 gateway will not start on the migrated database (its log names the schema), restore the copy from
   Task 13, Step 3. That is the newest file in `backups/`, as long as no later migration has run. The commands print
   its name so you can check it against the Task 13 record:
   ```bash
   ssh silverstone.local 'set -e; d=/mnt/spool/apps/data/duowave/state; \
     copy=$(sudo -n sh -c "ls -t $d/backups/duowave-*.sqlite | head -n 1"); echo "restoring $copy"; \
     sudo -n docker stop duowave-gateway; stamp=$(date -u +%Y%m%dT%H%M%SZ); \
     sudo -n install -d -o 1000 -g 1000 -m 700 "$d/migrated-$stamp"; \
     for f in duowave.sqlite duowave.sqlite-wal duowave.sqlite-shm; do sudo -n sh -c "[ ! -e $d/$f ] || mv $d/$f $d/migrated-$stamp/"; done; \
     sudo -n install -o 1000 -g 1000 -m 700 "$copy" "$d/duowave.sqlite"; \
     sudo -n docker start duowave-gateway'
   ```
   `secrets.key` stays where it is: the copy holds ciphertext for that key.

**Recognition only:** in `stacks/duowave.yaml`, set the `asr` image back to
`ghcr.io/duowaveai/duowave/asr:<same version>@<its digest>`, set `GIGAAM_DEVICE: cpu`, and remove the `deploy:` block
(`GIGAAM_MODEL` can stay; v4_rnnt also runs on the CPU). Open the PR, merge, and redeploy.

**The fork pipeline:** disable `vendor.yml` in the fork's Actions settings. Stacks keeps running the last published
digest.
