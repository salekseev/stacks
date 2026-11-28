# Hindsight Model Refresh (hs-rerank-1, hs-embed-1, CLIProxyAPI/Groq failover) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run `hindsight-ai/hs-rerank-1` and `hindsight-ai/hs-embed-1` on silverstone's A400, re-embed every stored vector, and replace the leto vLLM failover member with Groq `qwen/qwen3.8-27b` through CLIProxyAPI.

**Architecture:** Two PRs to `stacks/hindsight.yaml`.
- **PR 1** swaps the reranker, adds member 1's new route, makes `hindsight` wait for both TEIs, and adds a temporary `tei-embed-next` that serves hs-embed-1.
- **Re-embed:** with `hindsight` stopped, a one-off container runs `hindsight-admin reembed` against `tei-embed-next`.
- **PR 2** switches `tei-embed` itself to hs-embed-1 and removes `tei-embed-next`.

No application code changes. The work is Compose edits, host steps, and four small probe scripts that run inside the existing `hindsight` container.

**Tech Stack:** Docker Compose (compose-spec), Portainer git-backed stacks, `ghcr.io/vectorize-io/hindsight:1.3.0-slim`, `ghcr.io/huggingface/text-embeddings-inference:86-1.10.0`, CLIProxyAPI v8.1.8, PostgreSQL 18 + VectorChord.

**Spec:** `docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md`

**Branches:** PR 1 = `t3/hindsight-model-refresh` (holds the spec, its correction and this plan). PR 2 = `t3/hindsight-embed-switch`, cut from `master` after PR 1 merges.

---

## Environment notes for the implementer

- **Host:** `silverstone.local` (TrueNAS SCALE). The ssh user has passwordless `sudo` but is not in the `docker` group, so every docker command is `sudo docker ...`. The remote login shell is zsh. Multi-command remote steps here use `ssh silverstone.local 'sudo bash -s' <<'EOF' ... EOF`, so nothing is expanded locally.
- **Workstation:** Docker Compose v5 (`docker compose`), `jq`, `gh`. `docker-compose` (v1) is not installed, so `./scripts/validate-stack.sh` fails. Use `docker compose -f stacks/hindsight.yaml config` instead (it does not check that secret files exist). Its four `... not supported outside Swarm mode` warnings are expected.
- **Do not run container images on the workstation.** Every runtime check runs on silverstone.
- **The `hindsight` container** (checked 2026-11-28):
  - Python is `/app/api/.venv/bin/python` (3.11, with `asyncpg` 0.32 and `openai` 2.24.0). The CLI is `/app/api/.venv/bin/hindsight-admin`. There is no curl.
  - Secrets exist only after sourcing `/run/secrets/hindsight_env`, and `docker exec` does not run the entrypoint. So every exec that needs the DB URL or a key goes through `sh -c 'set -a; . /run/secrets/hindsight_env; set +a; exec ...'`. `$SCRATCH/hs-py.sh` (Task 0) does this.
  - It is on `hindsight_default` (both TEIs, the DB) and on `shared-services` (`cliproxyapi`).
- **psql:** `sudo docker exec hindsight-db psql -U postgres -d postgres -Atc "<sql>"`.
- **Deployment:** Portainer redeploys the stack from `master` after a merge. If it has not redeployed within a few minutes, the user presses **Pull and redeploy** on the `hindsight` stack.
- **Secrets hygiene:** never print `/mnt/spool/apps/config/hindsight/env`, keys or DB URLs; print variable names only (`sed 's/=.*//'`). The probe scripts print statistics only, never memory text: the database holds the user's private memories.
- **CPA forwards the client's User-Agent to Groq.** Cloudflare in front of Groq answers some agents (Python's `urllib` for one) with `403 error code: 1010`. Any upstream 403 makes CPA cool the Groq credential down for **30 minutes**, during which every call returns `503 auth_unavailable`. Call CPA's Groq models only with the OpenAI SDK (as `cpa_probe.py` does), never with curl or `urllib`.
- **Groq free tier:** about 30 requests/min, 1K/day, 8K tokens/min, 200K/day per model. `cpa_probe.py` makes six deliberate calls. Do not loop it.
- **The secret file already holds `HINDSIGHT_API_LLM_1_API_KEY`** (the CPA client key, added 2026-11-28). Until PR 1 deploys, member 1 is still leto's vLLM, and a `hindsight` restart would send it that key. Avoid restarting `hindsight` before PR 1.
- **Waiting:** some steps wait minutes, such as a TEI download or the re-embed. If your harness refuses a foreground `sleep` or a long command, run it in the background and wait for its notification.

## File Structure

| Path | Action | Responsibility |
|---|---|---|
| `stacks/hindsight.yaml` | Modify (PR 1, PR 2) | reranker model, member 1, `depends_on`, temporary `tei-embed-next`; then the embedder switch |
| `docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md` | Modify (Task 11) | as-built section |
| `docs/superpowers/plans/2026-11-28-hindsight-model-refresh.md` | Create | this plan |

Renovate needs no change: `tei-embed-next` uses the same TEI tag as its siblings.

Scratch files, created in Task 0 and never committed: `hs-py.sh`, `assert-hindsight.sh`, `cpa_probe.py`, `vector_check.py`, `embed_throughput.py`, `recall_check.py`, `prewarm.sh`.

Host only, never in git:

| Path | Holds |
|---|---|
| `/mnt/spool/apps/config/hindsight/env` | `hindsight_env` secret, now with `HINDSIGHT_API_LLM_1_API_KEY`; pre-change copy `env.bak-2026-11-28` |
| `/mnt/spool/apps/data/hindsight/tei/cache` | reranker HF cache (gains hs-rerank-1) |
| `/mnt/spool/apps/data/hindsight/tei-embed/cache` | embedder HF cache, shared by `tei-embed` and `tei-embed-next` (gains hs-embed-1) |
| `/mnt/spool/apps/data/hindsight/backups/pre-reembed-<date>.dump` | hard link to the Task 9 dump, kept out of rotation |
| `/root/hs-reembed.env` | one-off container env, Task 9 only, deleted after |

---

## Task 0: Scratch directory and helper files

**Files:** scratch only.

- [ ] **Step 1: Create the scratch directory**

```bash
SCRATCH=$(mktemp -d /tmp/hs-refresh.XXXXXX); echo "$SCRATCH"
```
Record the printed path. Every later `$SCRATCH` means that path; shell state does not carry between commands.

- [ ] **Step 2: Write `$SCRATCH/hs-py.sh`**

```bash
#!/usr/bin/env bash
# Run a local Python file inside the hindsight container on silverstone, with
# the secret env sourced. Usage: hs-py.sh <script.py> [args...]
set -euo pipefail
script=$1; shift
ssh silverstone.local "sudo docker exec -i hindsight sh -c 'set -a; . /run/secrets/hindsight_env; set +a; exec /app/api/.venv/bin/python -I - $*'" < "$script"
```

- [ ] **Step 3: Write `$SCRATCH/assert-hindsight.sh`**

Static checks for both PRs' end states, run from the repo root. Dry-run on 2026-11-28: on the unchanged file, 14 PR 1 checks fail (13 with `drop`); on the edited files, every check passes for PR 1 and PR 2, with `keep` and with `drop`.

```bash
#!/usr/bin/env bash
# Static checks for stacks/hindsight.yaml at each stage of the model refresh.
# Usage (from the repo root): assert-hindsight.sh <pr1|pr2> <keep|drop>
#   pr1|pr2   which PR's end state to check
#   keep|drop whether HINDSIGHT_API_LLM_1_EXTRA_BODY stays (decided by Task 2)
set -uo pipefail
phase=${1:?pr1 or pr2}; extra=${2:?keep or drop}
json=$(docker compose -f stacks/hindsight.yaml config --format json 2>/dev/null) || { echo "FAIL  docker compose config"; exit 1; }
fail=0
check() {  # $1 description, $2 jq expression that must evaluate to true
  if [ "$(jq -r "$2" <<<"$json")" = "true" ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}
arg() { echo "((.services[\"$1\"].command // []) | any(.[]; . == \"$2\"))"; }
env='.services.hindsight.environment'

check "reranker runs hs-rerank-1"            "$(arg tei-reranker --model-id=hindsight-ai/hs-rerank-1)"
check "reranker max-batch-tokens 8192"       "$(arg tei-reranker --max-batch-tokens=8192)"
check "member 1 provider openai"             "$env.HINDSIGHT_API_LLM_1_PROVIDER == \"openai\""
check "member 1 via CLIProxyAPI"             "$env.HINDSIGHT_API_LLM_1_BASE_URL == \"http://cliproxyapi:8317/v1\""
check "member 1 model qwen/qwen3.8-27b"      "$env.HINDSIGHT_API_LLM_1_MODEL == \"qwen/qwen3.8-27b\""
check "member 1 reasoning effort none"       "$env.HINDSIGHT_API_LLM_1_REASONING_EFFORT == \"none\""
check "member 1 key not set in YAML"         "($env | has(\"HINDSIGHT_API_LLM_1_API_KEY\")) | not"
if [ "$extra" = keep ]; then
  check "member 1 sends reasoning_format hidden" "$env.HINDSIGHT_API_LLM_1_EXTRA_BODY == \"{\\\"reasoning_format\\\":\\\"hidden\\\"}\""
else
  check "member 1 has no EXTRA_BODY"         "($env | has(\"HINDSIGHT_API_LLM_1_EXTRA_BODY\")) | not"
fi
check "JSON mode still false"                "$env.HINDSIGHT_API_LLM_OPENAI_COMPATIBLE_JSON_MODE == \"false\""
check "hindsight waits for tei-embed"        ".services.hindsight.depends_on[\"tei-embed\"].condition == \"service_healthy\""
check "hindsight waits for tei-reranker"     ".services.hindsight.depends_on[\"tei-reranker\"].condition == \"service_healthy\""
check "hindsight still waits for the db"     ".services.hindsight.depends_on[\"hindsight-db\"].condition == \"service_healthy\""
check "embeddings URL unchanged"             "$env.HINDSIGHT_API_EMBEDDINGS_TEI_URL == \"http://hindsight-tei-embed:80\""
check "tei-embed cache unchanged"            ".services[\"tei-embed\"].volumes[0].source == \"/mnt/spool/apps/data/hindsight/tei-embed/cache\""
check "tei-embed max-batch-tokens 8192 (pr2) / 4096 (pr1)" \
  "$(arg tei-embed --max-batch-tokens=$([ "$phase" = pr2 ] && echo 8192 || echo 4096))"
check "tei-reranker start_period 300s"       ".services[\"tei-reranker\"].healthcheck.start_period == \"5m0s\""
if [ "$phase" = pr1 ]; then
  check "tei-embed still on bge-small"       "$(arg tei-embed --model-id=BAAI/bge-small-en-v1.5)"
  check "tei-embed-next container name"      ".services[\"tei-embed-next\"].container_name == \"hindsight-tei-embed-next\""
  check "tei-embed-next runs hs-embed-1"     "$(arg tei-embed-next --model-id=hindsight-ai/hs-embed-1)"
  check "tei-embed-next max-batch-tokens 8192" "$(arg tei-embed-next --max-batch-tokens=8192)"
  check "tei-embed-next shares tei-embed's cache" \
    ".services[\"tei-embed-next\"].volumes[0].source == \"/mnt/spool/apps/data/hindsight/tei-embed/cache\""
  check "tei-embed-next has a GPU"           ".services[\"tei-embed-next\"].deploy.resources.reservations.devices[0].driver == \"nvidia\""
  check "tei-embed-next pinned to 241c31f"     "$(arg tei-embed-next --revision=241c31fa81801ed1fedc5370a008b89d8ccba025)"
  check "tei-embed-next start_period 300s"   ".services[\"tei-embed-next\"].healthcheck.start_period == \"5m0s\""
else
  check "tei-embed runs hs-embed-1"          "$(arg tei-embed --model-id=hindsight-ai/hs-embed-1)"
  check "tei-embed pinned to 241c31f"          "$(arg tei-embed --revision=241c31fa81801ed1fedc5370a008b89d8ccba025)"
  check "tei-embed start_period 300s"        ".services[\"tei-embed\"].healthcheck.start_period == \"5m0s\""
  check "tei-embed-next removed"             ".services | has(\"tei-embed-next\") | not"
fi
if grep -nE '192\.168\.1\.147|gemma|vLLM' stacks/hindsight.yaml; then echo "FAIL  stale leto/vLLM/gemma references (above)"; fail=1
else echo "PASS  no leto/vLLM/gemma references"; fi
exit $fail
```

- [ ] **Step 4: Write `$SCRATCH/cpa_probe.py`**

```python
"""CLIProxyAPI -> Groq probes for hindsight failover member 1.

Runs inside the hindsight container with the secret env sourced, so
HINDSIGHT_API_LLM_1_API_KEY is set. Uses the image's own openai SDK
(AsyncOpenAI, like Hindsight's openai provider), because CPA forwards the
client's User-Agent to Groq and Cloudflare in front of Groq refuses some
(error 1010, which CPA answers by cooling the credential down for 30 minutes).
Six deliberate requests, no retries. Prints status, timing and verdicts, never
the key.
"""

import asyncio
import json
import os
import re
import time

import openai

MODEL = "qwen/qwen3.8-27b"
SCHEMA = {
    "type": "object",
    "properties": {
        "facts": {"type": "array", "items": {"type": "string"}},
        "count": {"type": "integer"},
    },
    "required": ["facts", "count"],
    "additionalProperties": False,
}
TEXT = "Alice moved to Lisbon in March 2026 and started a job at a bakery. Bob, her brother, visited her in May."
SOFT_SYSTEM = "Extract the facts from the user's text. Respond with JSON only, matching this schema:\n" + json.dumps(SCHEMA)
STRICT_SYSTEM = "Extract the facts from the user's text."
STRICT_FORMAT = {"type": "json_schema", "json_schema": {"name": "response", "strict": True, "schema": SCHEMA}}
HIDDEN = {"reasoning_format": "hidden"}

client = openai.AsyncOpenAI(
    base_url="http://cliproxyapi:8317/v1",
    api_key=os.environ["HINDSIGHT_API_LLM_1_API_KEY"],
    max_retries=0,
    timeout=180,
)


def messages(system, user=TEXT):
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def verdict(content):
    text = content.strip()
    fenced = text.startswith("```")
    if fenced:
        text = text.strip("`").removeprefix("json").strip()
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        return "NOT JSON"
    ok = isinstance(parsed, dict) and isinstance(parsed.get("facts"), list) and isinstance(parsed.get("count"), int)
    shape = "schema-valid JSON" if ok else "JSON, wrong shape"
    return shape + (" (in a code fence)" if fenced else "")


async def call(name, *, messages, extra_body=None, **kwargs):
    start = time.monotonic()
    try:
        response = await client.chat.completions.create(
            model=MODEL, messages=messages, reasoning_effort="none", extra_body=extra_body, **kwargs
        )
    except openai.APIStatusError as error:
        text = re.sub(r"org_[A-Za-z0-9]+", "org_<redacted>", error.response.text)
        print(f"{name}: HTTP {error.status_code} in {time.monotonic() - start:.1f}s: {text[:300]}")
        return error.status_code
    except openai.APIConnectionError as error:
        print(f"{name}: no response ({error})")
        return None
    seconds = time.monotonic() - start
    choice = response.choices[0]
    content = choice.message.content or ""
    usage = response.usage
    tokens = f"{usage.prompt_tokens}/{usage.completion_tokens}" if usage else "?"
    print(
        f"{name}: HTTP 200 in {seconds:.1f}s, finish={choice.finish_reason}, {verdict(content)}, "
        f"think_tag={'<think>' in content}, tokens in/out={tokens}, head={content[:80]!r}"
    )
    return 200


async def main():
    print(f"User-Agent sent: {client.user_agent}")
    if await call("P1a soft schema, reasoning_format hidden", messages=messages(SOFT_SYSTEM), extra_body=HIDDEN) == 403:
        print("Stopping: CPA now cools the Groq credential down for 30 minutes, so every later call would be a 503.")
        return
    await call("P1b soft schema, no reasoning_format", messages=messages(SOFT_SYSTEM))
    await call(
        "P2a strict json_schema, reasoning_format hidden",
        messages=messages(STRICT_SYSTEM),
        response_format=STRICT_FORMAT,
        extra_body=HIDDEN,
    )
    await call("P2b strict json_schema, no reasoning_format", messages=messages(STRICT_SYSTEM), response_format=STRICT_FORMAT)
    await call("P3a short input, max_tokens 64000", messages=messages(SOFT_SYSTEM), max_tokens=64000, extra_body=HIDDEN)
    # Let the per-minute token budget refill before the large request.
    await asyncio.sleep(65)
    await call("P3b ~10K input tokens, no cap", messages=messages(SOFT_SYSTEM, " ".join([TEXT] * 400)), extra_body=HIDDEN)


asyncio.run(main())
```

- [ ] **Step 5: Write `$SCRATCH/vector_check.py`**

Spec V5. It compares stored vectors with a fresh embedding of each row's current text, built by the same functions `hindsight-admin reembed` uses.

```python
"""Compare stored vectors with a fresh embedding of each row's current text.

Runs inside the hindsight container with the secret env sourced (for
HINDSIGHT_API_DATABASE_URL). Builds each row's text with the same functions
`hindsight-admin reembed` uses, embeds it with the TEI given as argv[1] and
prints cosine statistics only, never memory text.

Usage: python -I - <tei_url> [created_after_iso]
  With created_after_iso, samples only memory_units written after that time
  and skips mental_models.
"""

import asyncio
import json
import os
import statistics
import sys
import urllib.request
from datetime import datetime

import asyncpg
from hindsight_api.admin.reembed import fact_embedding_text, mental_model_embedding_text

TEI = sys.argv[1].rstrip("/")
SINCE = datetime.fromisoformat(sys.argv[2]) if len(sys.argv) > 2 else None
UNITS, MODELS, BATCH = 400, 50, 32

UNITS_SQL = """
WITH sample AS (
    SELECT id FROM public.memory_units
    WHERE embedding IS NOT NULL {since}
    ORDER BY random() LIMIT $1
)
SELECT x.fact_type, x.text, x.occurred_start, x.occurred_end, x.mentioned_at, x.embedding::text AS stored,
       ARRAY(SELECT e.canonical_name FROM public.unit_entities ue
             JOIN public.entities e ON e.id = ue.entity_id WHERE ue.unit_id = x.id) AS entities
FROM public.memory_units x JOIN sample USING (id)
"""
MODELS_SQL = """
SELECT name, content, embedding::text AS stored FROM public.mental_models
WHERE embedding IS NOT NULL ORDER BY random() LIMIT $1
"""


def embed(texts):
    vectors = []
    for i in range(0, len(texts), BATCH):
        request = urllib.request.Request(
            f"{TEI}/embed",
            data=json.dumps({"inputs": texts[i : i + BATCH]}).encode(),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=120) as response:
            vectors.extend(json.loads(response.read()))
    return vectors


def cosine(a, b):
    dot = sum(x * y for x, y in zip(a, b))
    return dot / ((sum(x * x for x in a) ** 0.5) * (sum(y * y for y in b) ** 0.5))


def report(label, texts, stored):
    if len(texts) < 2:
        print(f"{label}: {len(texts)} rows, too few to report")
        return
    values = sorted(cosine(s, f) for s, f in zip(stored, embed(texts)))
    p05 = statistics.quantiles(values, n=20)[0]
    print(
        f"{label}: n={len(values)} min={values[0]:.4f} p05={p05:.4f} "
        f"median={statistics.median(values):.4f} max={values[-1]:.4f}"
    )


async def main():
    conn = await asyncpg.connect(os.environ["HINDSIGHT_API_DATABASE_URL"])
    try:
        if SINCE:
            units = await conn.fetch(UNITS_SQL.format(since="AND created_at > $2"), UNITS, SINCE)
        else:
            units = await conn.fetch(UNITS_SQL.format(since=""), UNITS)
        models = [] if SINCE else await conn.fetch(MODELS_SQL, MODELS)
    finally:
        await conn.close()
    print(f"TEI {TEI}")
    report(
        "memory_units",
        [
            fact_embedding_text(
                fact_type=r["fact_type"],
                text=r["text"],
                entities=list(r["entities"]),
                occurred_start=r["occurred_start"],
                occurred_end=r["occurred_end"],
                mentioned_at=r["mentioned_at"],
            )
            for r in units
        ],
        [json.loads(r["stored"]) for r in units],
    )
    if not SINCE:
        report(
            "mental_models",
            [mental_model_embedding_text(r["name"], r["content"]) for r in models],
            [json.loads(r["stored"]) for r in models],
        )


asyncio.run(main())
```

- [ ] **Step 6: Write `$SCRATCH/embed_throughput.py`**

```python
"""Time a TEI on real memory texts the way `hindsight-admin reembed` sends them.

Runs inside the hindsight container with the secret env sourced. Samples 1,024
memory_units, builds their texts with reembed's own function, and sends them in
32-text requests, 4 at a time (Hindsight's TEI batch size x reembed's default
concurrency). Prints timings only, never memory text.

Usage: python -I - <tei_url>
"""

import asyncio
import json
import os
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import asyncpg
from hindsight_api.admin.reembed import fact_embedding_text

TEI = sys.argv[1].rstrip("/")
SAMPLE, BATCH, CONCURRENCY = 1024, 32, 4

SQL = """
WITH sample AS (SELECT id FROM public.memory_units ORDER BY random() LIMIT $1)
SELECT x.fact_type, x.text, x.occurred_start, x.occurred_end, x.mentioned_at,
       ARRAY(SELECT e.canonical_name FROM public.unit_entities ue
             JOIN public.entities e ON e.id = ue.entity_id WHERE ue.unit_id = x.id) AS entities
FROM public.memory_units x JOIN sample USING (id)
"""


async def fetch():
    conn = await asyncpg.connect(os.environ["HINDSIGHT_API_DATABASE_URL"])
    try:
        rows = await conn.fetch(SQL, SAMPLE)
        total = await conn.fetchval(
            "SELECT (SELECT count(*) FROM public.memory_units) + (SELECT count(*) FROM public.mental_models)"
        )
    finally:
        await conn.close()
    texts = [
        fact_embedding_text(
            fact_type=r["fact_type"],
            text=r["text"],
            entities=list(r["entities"]),
            occurred_start=r["occurred_start"],
            occurred_end=r["occurred_end"],
            mentioned_at=r["mentioned_at"],
        )
        for r in rows
    ]
    return texts, total


def post(batch):
    request = urllib.request.Request(
        f"{TEI}/embed", data=json.dumps({"inputs": batch}).encode(), headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=300) as response:
        return len(json.loads(response.read()))


texts, total = asyncio.run(fetch())
batches = [texts[i : i + BATCH] for i in range(0, len(texts), BATCH)]
post(batches[0])  # warm-up, not timed
start = time.monotonic()
with ThreadPoolExecutor(CONCURRENCY) as pool:
    embedded = sum(pool.map(post, batches))
seconds = time.monotonic() - start
rate = embedded / seconds
print(f"TEI {TEI}: {embedded} texts in {seconds:.1f}s = {rate:.0f} texts/s, mean {sum(map(len, texts)) / len(texts):.0f} chars")
print(f"{total} rows to re-embed -> about {total / rate / 60:.0f} min of embedding, before DB writes and index builds")
```

- [ ] **Step 7: Write `$SCRATCH/recall_check.py`**

```python
"""One recall through hindsight's own API, in the most recently written bank.

Runs inside the hindsight container with the secret env sourced (for
HINDSIGHT_API_TENANT_API_KEY). Prints the bank id, timing and result types,
never memory text.
"""

import collections
import json
import os
import time
import urllib.parse
import urllib.request

BASE = "http://localhost:8888/api/v1/default"
HEADERS = {
    "Authorization": f"Bearer {os.environ['HINDSIGHT_API_TENANT_API_KEY']}",
    "Content-Type": "application/json",
}


def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(BASE + path, data=data, method=method, headers=HEADERS)
    with urllib.request.urlopen(request, timeout=180) as response:
        return json.loads(response.read())


bank = call("GET", "/banks?limit=1")["banks"][0]["bank_id"]
start = time.monotonic()
result = call(
    "POST",
    f"/banks/{urllib.parse.quote(bank, safe='')}/memories/recall",
    {"query": "What has the user been working on recently?", "budget": "mid", "max_tokens": 2048},
)
seconds = time.monotonic() - start
types = collections.Counter(r.get("type") for r in result["results"])
print(f"bank {bank}: {len(result['results'])} results in {seconds:.1f}s, types {dict(types)}")
```

- [ ] **Step 8: Write `$SCRATCH/prewarm.sh`**

For Task 3. It runs on silverstone as root.

```bash
#!/usr/bin/env bash
# Download a model into its TEI cache and smoke-test it on the A400. Runs on
# silverstone as root; one throwaway container at a time.
set -euo pipefail
IMG=ghcr.io/huggingface/text-embeddings-inference:86-1.10.0
run_one() {  # $1 model, $2 cache dir, $3 endpoint, $4 request JSON, $5 jq summary of the reply
  docker rm -f hs-prewarm >/dev/null 2>&1 || true
  docker run -d --name hs-prewarm --user 568:568 --gpus 1 -e HF_HOME=/data -v "$2:/data" \
    --health-cmd "curl -fsS http://localhost:80/health" --health-interval 5s --health-retries 3 \
    "$IMG" --model-id="$1" --port=80 --max-batch-tokens=8192 --max-client-batch-size=64 --auto-truncate >/dev/null
  if ! timeout 900 bash -c 'until [ "$(docker inspect -f "{{.State.Health.Status}}" hs-prewarm)" = healthy ]; do
         [ "$(docker inspect -f "{{.State.Running}}" hs-prewarm)" = true ] || exit 1; sleep 5; done'; then
    echo "FAIL $1: not healthy"; docker logs --tail 40 hs-prewarm; docker rm -f hs-prewarm >/dev/null; return 1
  fi
  echo "== $1"
  docker exec hs-prewarm curl -fsS http://localhost:80/info | jq -c '{model_id, model_type, max_input_length, max_batch_tokens, max_client_batch_size}'
  docker exec hs-prewarm curl -fsS -H 'Content-Type: application/json' -d "$4" "http://localhost:80/$3" | jq -c "$5"
  pids=$(docker top hs-prewarm -eo pid | tail -n +2 | paste -sd '|')
  nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader | grep -E "^($pids)," || echo "(no GPU process found for the container)"
  docker rm -f hs-prewarm >/dev/null
}
run_one hindsight-ai/hs-rerank-1 /mnt/spool/apps/data/hindsight/tei/cache rerank \
  '{"query":"What is the capital of France?","texts":["Bananas are yellow.","Paris is the capital of France.","The Eiffel Tower is in Paris."]}' \
  '[.[] | {index, score: (.score * 1000 | round / 1000)}]'
run_one hindsight-ai/hs-embed-1 /mnt/spool/apps/data/hindsight/tei-embed/cache embed \
  '{"inputs":["Paris is the capital of France.","What is the capital of France?"]}' \
  '{n: length, dim: (.[0] | length), norm: ([.[0][] | . * .] | add | sqrt * 1000 | round / 1000), cos: ([range(0; .[0] | length) as $i | .[0][$i] * .[1][$i]] | add * 1000 | round / 1000)}'
```

- [ ] **Step 9: Make the shell helpers executable and syntax-check everything**

```bash
chmod +x "$SCRATCH"/*.sh && (cd "$SCRATCH" && for f in *.sh; do bash -n "$f" || exit 1; done; for f in *.py; do python3 -I -m py_compile "$f" || exit 1; done; rm -rf __pycache__) && echo OK
```
Expected: `OK`.

---

## Task 1: Preflight on silverstone (read-only)

**Files:** none.

- [ ] **Step 1: Containers, GPU, secret names, data**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
docker ps -a --filter name=hindsight --filter name=cliproxyapi --format '{{.Names}}\t{{.Status}}'
nvidia-smi --query-gpu=name,memory.used,memory.total --format=csv,noheader
sed 's/=.*//' /mnt/spool/apps/config/hindsight/env | grep -E '^[A-Z]' | sort
docker exec hindsight-db psql -U postgres -d postgres -Atc "select (select count(*) from public.memory_units), (select count(*) from public.mental_models), (select count(*) from information_schema.columns where column_name = 'embedding_next')"
EOF
```
Expected:
- `hindsight`, `hindsight-db`, `hindsight-db-backup`, `hindsight-cloudflared` `Up`. `hindsight-tei-embed`, `hindsight-tei-reranker` and `cliproxyapi` `(healthy)`.
- `NVIDIA RTX A400`, used memory well under the 4,094 MiB total (330 MiB on 2026-11-28).
- Secret names: `DATABASE_URL`, `HINDSIGHT_API_DATABASE_URL`, `HINDSIGHT_API_LLM_1_API_KEY`, `HINDSIGHT_API_LLM_API_KEY`, `HINDSIGHT_API_TENANT_API_KEY`, `HINDSIGHT_CP_DATAPLANE_API_KEY`. No other `HINDSIGHT_API_LLM_*` name, since anything else there would silently override the YAML.
- About `183000|490|0`. The last `0` means no `embedding_next` column is left over from an earlier run. If it is not 0, stop and report.

---

## Task 2: Probe CLIProxyAPI → Groq (spec V4) and decide `EXTRA_BODY`

**Files:** none. Runs from the current `hindsight` container, which is on `shared-services` and already sees the new key in its secret mount.

- [ ] **Step 1: Run the probe once**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/cpa_probe.py"
```
It takes about 90 s, because of the 65 s pause before P3b. The first line must read `User-Agent sent: AsyncOpenAI/Python 2.24.0`.

**If P1a returns `403 ... error code: 1010`:** Cloudflare refuses the SDK's agent too, and the script stops. Wait 30 minutes for CPA's cooldown. Add `HINDSIGHT_API_LLM_1_DEFAULT_HEADERS: '{"User-Agent": "hindsight/1.3.0"}'` to the plan's member-1 block in Task 4, and change `client` in `cpa_probe.py` to pass `default_headers={"User-Agent": "hindsight/1.3.0"}`. Then re-run this step once. A second 1010 means Groq behind CPA is unusable from silverstone: stop and report to the user.

- [ ] **Step 2: Decide**

"Pass" means HTTP 200, schema-valid JSON (a code fence is acceptable for P1 only) and `think_tag=False`.

| Result | Decision | Task 4 uses |
|---|---|---|
| P1b and P2b pass | `reasoning_format` not needed | `drop` |
| P1a and P2a pass, P1b or P2b fails | `reasoning_format: hidden` needed | `keep` |
| P1a or P2a fails, P1b and P2b pass | CPA or Groq rejects the field | `drop` |
| Anything else | member 1 cannot serve Hindsight | stop, report to the user |

P3a and P3b are information, not a gate. Write down each status: 200, 413 (token budget) or 400 (output cap).

**Result (2026-11-28, 16:54):**
- An earlier probe with Python's `urllib` got `403 error code: 1010` and a 30-minute CPA cooldown. With the SDK (`AsyncOpenAI/Python 2.24.0`) Cloudflare let it through, so no User-Agent override is needed.
- P1a, P1b, P2a, P2b: all `200`, schema-valid JSON, `think_tag=False` (79–142 tokens in). **Decision: `drop`.** The commit after Task 4 removes `EXTRA_BODY`.
- P3a: `400`, ``max_tokens` must be less than or equal to `16384``. Retain sends 64000, so it never fails over to Groq.
- P3b: `413`, `input tokens per minute (ITPM): Limit 7000, Requested 11713`.
- From 72 h of `slow llm call` lines (biased toward large calls), the share under 7K input tokens: consolidation 16%, reflect 3%, reflect tool turns 2%, mental-model delta 1%, mental-model retraction 76%.

**Follow-up (2026-11-28, about 17:10):** CPA's Groq provider had two keys from two Groq accounts. The Developer-tier key (500K tokens a minute, 500K requests a day) had `weight: 0`, which CPA v8.1.8 excludes from routing (`internal/credentialweight`). The free key (8K a minute, 1K a day) took all traffic. At the user's request, the free key was removed through `/v8/management/config/api-keys/openai-compatibility`, after a backup to `config.yaml.bak-2026-11-28-groq`, and the Developer key set to `weight: 1`. Through CPA, the 11.7K-token request then returned 200 (11,653 tokens in). The context window is 131,072 on both tiers, and `max_tokens` is capped at 16,384 on both, so retain still never fails over to Groq.

- [ ] **Step 3: Groq limits `[USER]` (optional)**

Ask the user to open the Groq console's limits page and read off qwen3.8-27b's RPM, RPD, TPM and TPD. The spec's figures (§6) are Groq's published base-plan table. Record what the page shows for Task 11.

---

## Task 3: Pre-download both models and smoke-test them on the A400

A TEI that downloads during its first deploy can run past the healthcheck's start period and turn `unhealthy`. With PR 1's new `depends_on`, `hindsight` would then not start. Filling the caches first removes that risk, and it tests the `86-` (Ampere) build on the real GPU.

**Files:** host caches only.

- [ ] **Step 1: Run the pre-warm script**

```bash
ssh silverstone.local 'cat > /tmp/hs-prewarm.sh' < "$SCRATCH/prewarm.sh" && ssh silverstone.local 'sudo bash /tmp/hs-prewarm.sh; rc=$?; rm -f /tmp/hs-prewarm.sh; exit $rc'
```
Expected, within a few minutes, two blocks:
- `== hindsight-ai/hs-rerank-1`: `/info` with `"model_id":"hindsight-ai/hs-rerank-1"`, `"max_input_length":8192`, `"max_batch_tokens":8192`. Rerank results with index `1` first and a score near 1, index `0` last near 0. One `pid, NNN MiB` line.
- `== hindsight-ai/hs-embed-1`: `/info` with `"model_id":"hindsight-ai/hs-embed-1"`, `"max_input_length":8192`. Then `{"n":2,"dim":384,"norm":1,"cos":<about 0.7>}` and one `pid, NNN MiB` line.

Record both MiB figures (spec V2). If either is `FAIL ... not healthy`, read the 40 log lines it prints and stop: do not open PR 1.

- [ ] **Step 2: Cache ownership**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
for d in /mnt/spool/apps/data/hindsight/tei/cache /mnt/spool/apps/data/hindsight/tei-embed/cache; do
  ls -ln "$d" | grep -E 'hindsight-ai' | awk '{print $3":"$4, $NF}'
done
EOF
```
Expected: `568:568 models--hindsight-ai--hs-rerank-1` and `568:568 models--hindsight-ai--hs-embed-1`. TEI stores models directly under `HF_HOME` (`/data`), with no `hub/` level, next to the existing `models--BAAI--bge-small-en-v1.5` and `models--cross-encoder--ms-marco-MiniLM-L-6-v2`.

---

## Task 4: PR 1 — stack changes

**Files:**
- Modify: `stacks/hindsight.yaml`: secret-file comment, JSON-mode comment, member 1 block, max-concurrency and reasoning-effort comments, `hindsight.depends_on`, new `tei-embed-next` service, `tei-reranker` command.

Below, `<X>` is `keep` or `drop` from Task 2. Run everything from the repo root, on branch `t3/hindsight-model-refresh`.

- [ ] **Step 1: Run the checks and watch them fail**

```bash
"$SCRATCH/assert-hindsight.sh" pr1 <X>
```
Expected: exit 1. With `keep`, 14 `FAIL` lines: reranker ×2, base URL, model, key, EXTRA_BODY, both `depends_on`, `tei-embed-next` ×5 and the stale references (which also lists lines 76–98). With `drop`, the EXTRA_BODY check passes and 13 fail.

- [ ] **Step 2: Secret-file comment**

Replace:
```yaml
      # HINDSIGHT_API_LLM_API_KEY = this stack's codex-lb key. It lives in
      # /run/secrets/hindsight_env: the ONE LLM var allowed there. Routing and
      # tuning stay here as the single source of truth.
```
with:
```yaml
      # HINDSIGHT_API_LLM_API_KEY = this stack's codex-lb key and
      # HINDSIGHT_API_LLM_1_API_KEY = its CLIProxyAPI client key. Both live in
      # /run/secrets/hindsight_env, the only LLM vars allowed there. Routing and
      # tuning stay here as the single source of truth.
```

- [ ] **Step 3: JSON-mode comment and member 1**

Replace:
```yaml
      # Structured output without response_format on chat/completions members.
      # Member 1's server rejects response_format ("no constrained decoding"),
      # which failed every reflect after failover. false = schema in the prompt
      # only. Global, but read only by the openai provider (member 1 here); the
      # openai-responses primary keeps native text.format.
      HINDSIGHT_API_LLM_OPENAI_COMPATIBLE_JSON_MODE: "false"
      # Member 1: local vLLM on the 192.168.1.147 box (that host is NOT
      # silverstone). REASONING_EFFORT=none because gemma-4 otherwise emits a
      # thinking block that burns tokens on fact extraction.
      HINDSIGHT_API_LLM_1_PROVIDER: openai
      HINDSIGHT_API_LLM_1_BASE_URL: http://192.168.1.147:8080/v1
      HINDSIGHT_API_LLM_1_MODEL: gemma-4-12b
      HINDSIGHT_API_LLM_1_API_KEY: none
      HINDSIGHT_API_LLM_1_REASONING_EFFORT: none
```
with this for `keep`:
```yaml
      # Soft-schema calls (retain, consolidation) on chat/completions members
      # send the schema in the prompt only, with no response_format. Reflect's
      # tool turns still send a strict json_schema
      # (HINDSIGHT_API_LLM_STRICT_SCHEMA_REFLECT defaults to true). Global, but
      # read only by the openai provider (member 1 here); the openai-responses
      # primary keeps native text.format.
      HINDSIGHT_API_LLM_OPENAI_COMPATIBLE_JSON_MODE: "false"
      # Member 1: Groq qwen/qwen3.8-27b (free tier) through the CLIProxyAPI
      # stack (stacks/cliproxyapi.yaml) over shared-services. It is a separate
      # gateway from codex-lb, so failover still has somewhere to go when
      # codex-lb is down. Its key, HINDSIGHT_API_LLM_1_API_KEY, is in the secret
      # file: members do not inherit the primary's key. REASONING_EFFORT=none
      # spends no thinking tokens on bulk work. reasoning_format=hidden: without
      # it, the strict json_schema request that reflect's tool turns send
      # failed (probe P2, 2026-11-28). The free tier allows 8K tokens a minute,
      # so calls larger than that fail here with 413.
      # See docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md
      HINDSIGHT_API_LLM_1_PROVIDER: openai
      HINDSIGHT_API_LLM_1_BASE_URL: http://cliproxyapi:8317/v1
      HINDSIGHT_API_LLM_1_MODEL: qwen/qwen3.8-27b
      HINDSIGHT_API_LLM_1_REASONING_EFFORT: none
      HINDSIGHT_API_LLM_1_EXTRA_BODY: '{"reasoning_format":"hidden"}'
```
For `drop`, use the same block without the `EXTRA_BODY` line, and with these two lines in place of the four lines from `spends no thinking tokens` to `fail here with 413.`:
```yaml
      # spends no thinking tokens on bulk work. The free tier allows 8K tokens a
      # minute, so calls larger than that fail here with 413.
```
If Task 2 needed the User-Agent override, add `HINDSIGHT_API_LLM_1_DEFAULT_HEADERS: '{"User-Agent": "hindsight/1.3.0"}'` after the `REASONING_EFFORT` line. Add this comment line before the `# See docs/...` line: `# User-Agent: Cloudflare in front of Groq refused the SDK's own (error 1010).`

- [ ] **Step 4: Max-concurrency comment**

Replace:
```yaml
      # Was 1, tuned for llama.cpp --parallel 1. vLLM batches continuously and
      # the primary is a remote API, so serial calls were leaving both idle.
```
with:
```yaml
      # Was 1, tuned for llama.cpp --parallel 1. Both members are remote APIs,
      # so serial calls only left them idle.
```

- [ ] **Step 5: Reasoning-effort comment**

Replace:
```yaml
      # Member 1 keeps its own explicit `none`, so raising these never
      # re-enables gemma-4's thinking block.
```
with:
```yaml
      # Member 1 keeps its own explicit `none`, so raising these never turns
      # on qwen3.8's thinking.
```

- [ ] **Step 6: `hindsight` waits for both TEIs**

In the `hindsight` service, the block directly above `# Phase-2: also join ...`, replace:
```yaml
    depends_on:
      hindsight-db:
        condition: service_healthy
    restart: unless-stopped
    # Phase-2:
```
with:
```yaml
    depends_on:
      hindsight-db:
        condition: service_healthy
      # Wait until each TEI serves its model: a deploy that changes a model
      # restarts that TEI, and hindsight should not start against it mid-load.
      tei-embed:
        condition: service_healthy
      tei-reranker:
        condition: service_healthy
    restart: unless-stopped
    # Phase-2:
```
`hindsight-db-backup` has the same three `depends_on` lines. Make sure the edit lands in `hindsight`.

- [ ] **Step 7: Add `tei-embed-next`**

Between `tei-embed` and `tei-reranker`, replace:
```yaml
    restart: unless-stopped

  tei-reranker:
```
with:
```yaml
    restart: unless-stopped

  # Temporary: serves hs-embed-1 next to tei-embed for the one-off re-embed
  # (docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md §4),
  # then goes away when tei-embed itself switches. Hindsight does not call it.
  # It shares tei-embed's cache, so that switch downloads nothing.
  tei-embed-next:
    image: ghcr.io/huggingface/text-embeddings-inference:86-1.10.0
    container_name: hindsight-tei-embed-next
    user: "568:568"
    command:
      - "--model-id=hindsight-ai/hs-embed-1"
      - "--port=80"
      - "--max-concurrent-requests=256"
      - "--max-batch-tokens=8192"
      - "--auto-truncate"
      - "--max-client-batch-size=64"
    environment:
      HF_HOME: /data
    volumes:
      - /mnt/spool/apps/data/hindsight/tei-embed/cache:/data
    expose:
      - "80"
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: 1
              capabilities: [gpu]
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:80/health"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 60s
    restart: unless-stopped

  tei-reranker:
```

- [ ] **Step 8: Reranker model**

Replace:
```yaml
      - "--model-id=cross-encoder/ms-marco-MiniLM-L-6-v2"
      - "--port=80"
      - "--max-concurrent-requests=256"
      - "--max-batch-tokens=4096"
```
with:
```yaml
      - "--model-id=hindsight-ai/hs-rerank-1"
      - "--port=80"
      - "--max-concurrent-requests=256"
      - "--max-batch-tokens=8192"
```

- [ ] **Step 9: Run the checks and watch them pass**

```bash
"$SCRATCH/assert-hindsight.sh" pr1 <X> && git diff --check && echo GREEN
```
Expected: every line `PASS`, then `GREEN`.

- [ ] **Step 10: Read the diff once**

```bash
git diff --stat; git diff stacks/hindsight.yaml | head -200
```
Expected: only `stacks/hindsight.yaml`, roughly +70/−20. No changes outside the eight edits above.

- [ ] **Step 11: Commit**

```bash
git add stacks/hindsight.yaml
git commit -F - <<'EOF'
feat(hindsight): hs-rerank-1, CLIProxyAPI/Groq failover, stage hs-embed-1

- tei-reranker: hindsight-ai/hs-rerank-1, max-batch-tokens 8192.
- Failover member 1: Groq qwen/qwen3.8-27b through CLIProxyAPI, replacing
  vLLM on leto, which is often off. The key lives in the secret file.
- hindsight waits for both TEIs to report healthy.
- New temporary tei-embed-next serving hindsight-ai/hs-embed-1 for the
  re-embed; hindsight does not use it yet.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

- [x] **Step 12: Review follow-ups (2026-11-28)**

The quality review of the Task 4 commit led to a second commit on the same branch:
- `tei-embed-next` gets `--revision=241c31fa81801ed1fedc5370a008b89d8ccba025` (the snapshot in its cache), with a comment on why.
- `tei-embed-next` and `tei-reranker` move to `start_period: 300s`, with a sentence in the `depends_on` comment.
- `stacks/cliproxyapi.yaml`'s header names hindsight as its first consumer.

`tei-embed` changes in PR 2 (Task 8), so PR 1 does not restart the bge TEI. The assertion script above checks the new values.

---

## Task 5: Push and open PR 1

- [ ] **Step 1: Write the PR body**

Write `$SCRATCH/pr1.md`, filling the two bracketed lines with Task 2's and Task 3's results:
```markdown
## Summary

First of two PRs that move hindsight onto Hindsight AI's own retrieval models and off the leto box.

- **Reranker:** `cross-encoder/ms-marco-MiniLM-L-6-v2` → `hindsight-ai/hs-rerank-1` on the A400, `--max-batch-tokens=8192`. It is ahead on every benchmark on its model card, and the reranker holds no state.
- **Failover member 1:** vLLM `gemma-4-12b` on 192.168.1.147 → Groq `qwen/qwen3.8-27b` through the CLIProxyAPI stack. CLIProxyAPI is a gateway separate from codex-lb, so failover still works when codex-lb is down. The CLIProxyAPI client key is already in the secret file as `HINDSIGHT_API_LLM_1_API_KEY`.
- **`depends_on`:** `hindsight` now waits for `tei-embed` and `tei-reranker` to report healthy.
- **`tei-embed-next`** (temporary): serves `hindsight-ai/hs-embed-1` for the one-off re-embed. Hindsight does not call it. PR 2 switches `tei-embed` and removes it.

Probe results (CPA → Groq, from the hindsight container): [P1a/P1b/P2a/P2b/P3a/P3b statuses, and keep or drop for EXTRA_BODY]
A400 smoke test: [hs-rerank-1 and hs-embed-1 MiB, rerank and embed results]

Design: `docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md`
Plan: `docs/superpowers/plans/2026-11-28-hindsight-model-refresh.md`

## Merge timing

Merging recreates `hindsight` and `tei-reranker`: about a minute of hindsight downtime. Both models are already in the TEI caches on silverstone.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
```

- [ ] **Step 2: Push and create**

```bash
git push -u origin t3/hindsight-model-refresh
gh pr create --base master --title "feat(hindsight): hs-rerank-1, CLIProxyAPI/Groq failover, stage hs-embed-1" --body-file "$SCRATCH/pr1.md"
```
Expected: a PR URL. Link it in the thread.

---

## Task 6: Merge and deploy PR 1, then verify (spec V1–V3) `[USER]` for the merge

- [ ] **Step 1: Merge `[USER]`**

The user merges PR 1. Portainer redeploys the stack.

- [ ] **Step 2: Containers and models (V1)**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
docker ps -a --filter name=hindsight --format '{{.Names}}\t{{.Status}}'
for c in hindsight-tei-reranker hindsight-tei-embed-next hindsight-tei-embed; do
  printf '%s\t' "$c"; docker exec "$c" curl -fsS http://localhost:80/info | jq -c '{model_id, max_input_length, max_batch_tokens}'
done
EOF
```
Expected:
- `hindsight` `Up` less than a few minutes. The three TEIs `(healthy)`.
- `hindsight-tei-reranker` serving `hindsight-ai/hs-rerank-1` with 8192 and 8192.
- `hindsight-tei-embed-next` serving `hindsight-ai/hs-embed-1` with 8192 and 8192.
- `hindsight-tei-embed` still `BAAI/bge-small-en-v1.5` (512, 4096).

If `hindsight` is `Created` or `Exited`, a TEI did not turn healthy: read `sudo docker logs --tail 50` of the unhealthy one.

- [ ] **Step 3: GPU (V2)**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader
for c in hindsight-tei-embed hindsight-tei-embed-next hindsight-tei-reranker; do
  pids=$(docker top "$c" -eo pid | tail -n +2 | paste -sd '|')
  printf '%s\t' "$c"; nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader | grep -E "^($pids)," | tr '\n' ' '; echo
done
EOF
```
Expected: one GPU line per TEI, and total used memory well under 4,094 MiB. Record the numbers.

- [ ] **Step 4: Hindsight startup and recall (V3)**

```bash
ssh silverstone.local 'sudo docker logs --since 20m hindsight 2>&1 | grep -iE "rerank|qwen|failover|verification|traceback|error" | cut -c1-240 | tail -25'
"$SCRATCH/hs-py.sh" "$SCRATCH/recall_check.py"
```
Expected:
- The log names the TEI reranker at `hindsight-tei-reranker` and member 1 as `qwen/qwen3.8-27b`.
- **No** `Failover LLM member ... failed connection verification`. Startup soft-verifies member 1 with the configured `EXTRA_BODY`; that warning means Groq through CPA is failing from Hindsight's own client.
- No tracebacks.
- `bank <id>: N results in X s` with N > 0. The baseline on 2026-11-28 was 50 results in 1.6 s.

---

## Task 7: Vector-space baseline and throughput probe

**Files:** none.

- [ ] **Step 1: Baseline against bge (validates the check)**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/vector_check.py" http://hindsight-tei-embed:80
```
Expected, close to the 2026-11-28 dry run: `memory_units` median about 0.998 and p05 about 0.97; `mental_models` median about 1.000. Rows whose entity names or content changed after they were embedded sit lower, which is why p05 is below 1.

- [ ] **Step 2: Against hs-embed-1 (shows the spaces differ)**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/vector_check.py" http://hindsight-tei-embed-next:80
```
Expected: medians far below Step 1's, typically under 0.5. If they are close to 1, `tei-embed-next` is not serving hs-embed-1: stop.

- [ ] **Step 3: Throughput**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/embed_throughput.py" http://hindsight-tei-embed-next:80
```
Expected: `... texts/s` and `about M min of embedding`. Reference: bge did 933 texts/s (about 3 min) on 2026-11-28.

- [ ] **Step 4: Choose the window `[USER]`**

Estimate the outage as M × 1.5 + 15 minutes. The 15 minutes cover the backup (about 1 GB), the index builds, the swap and the PR 2 deploy. Tell the user the estimate and agree a start time. The window must avoid Sunday night before Monday 04:00, when Renovate automerges. Nothing else may merge to `master` between Task 9 Step 2 and Task 10 Step 1.

---

## Task 8: Prepare PR 2 (before the window, opened as a draft)

**Files:**
- Modify: `stacks/hindsight.yaml`: embeddings comment, `tei-embed` command, remove `tei-embed-next`.

- [ ] **Step 1: Branch from `master` with PR 1 in it**

```bash
git fetch origin && git switch -c t3/hindsight-embed-switch origin/master && grep -c 'hindsight-tei-embed-next' stacks/hindsight.yaml
```
Expected: `1` (PR 1 is in `master`).

- [ ] **Step 2: Run the PR 2 checks and watch them fail**

```bash
"$SCRATCH/assert-hindsight.sh" pr2 <X>
```
Expected: exit 1, with exactly five `FAIL` lines: `tei-embed max-batch-tokens`, `tei-embed runs hs-embed-1`, `tei-embed pinned`, `tei-embed start_period 300s` and `tei-embed-next removed`.

- [ ] **Step 3: Embeddings comment**

Replace:
```yaml
      # API: embeddings via local TEI (BAAI/bge-small-en-v1.5, 384d)
```
with:
```yaml
      # API: embeddings via local TEI (hindsight-ai/hs-embed-1, 384d, pinned
      # to a revision in tei-embed's command).
      # Changing the model or its revision means re-embedding every stored
      # vector with hindsight stopped: Hindsight 1.3.0 names every TEI model
      # tei::384, so the write guard of `hindsight-admin reembed` cannot tell two
      # of them apart.
      # Procedure: docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md §4
```

- [ ] **Step 4: `tei-embed` model**

Replace:
```yaml
      - "--model-id=BAAI/bge-small-en-v1.5"
      - "--port=80"
      - "--max-concurrent-requests=256"
      - "--max-batch-tokens=4096"
```
with:
```yaml
      - "--model-id=hindsight-ai/hs-embed-1"
      - "--revision=241c31fa81801ed1fedc5370a008b89d8ccba025"
      - "--port=80"
      - "--max-concurrent-requests=256"
      - "--max-batch-tokens=8192"
```

Then, in `tei-embed`'s healthcheck (the only `start_period: 60s` left in the file), replace:
```yaml
      start_period: 60s
```
with:
```yaml
      start_period: 300s
```

- [ ] **Step 5: Remove `tei-embed-next`**

Delete the whole block Task 4 Step 7 added. It runs from the line `  # Temporary: serves hs-embed-1 next to tei-embed for the one-off re-embed` through that service's `    restart: unless-stopped` and the blank line after it. `  tei-reranker:` must directly follow `tei-embed`'s blank line again.

- [ ] **Step 6: Run the checks and watch them pass**

```bash
"$SCRATCH/assert-hindsight.sh" pr2 <X> && git diff --check && echo GREEN
```
Expected: every line `PASS`, then `GREEN`.

- [ ] **Step 7: Commit, push, open as draft**

```bash
git add stacks/hindsight.yaml
git commit -F - <<'EOF'
feat(hindsight): switch embeddings to hs-embed-1

tei-embed now serves hindsight-ai/hs-embed-1 (384d, max-batch-tokens 8192).
The temporary tei-embed-next is gone. Every stored vector was re-embedded
with hs-embed-1 while hindsight was stopped, before this merged.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
git push -u origin t3/hindsight-embed-switch
gh pr create --draft --base master --title "feat(hindsight): switch embeddings to hs-embed-1" --body-file "$SCRATCH/pr2.md"
```
First write `$SCRATCH/pr2.md`:
```markdown
## Summary

Second of two PRs: `tei-embed` → `hindsight-ai/hs-embed-1`, and the temporary `tei-embed-next` is removed.

**Merge only after `hindsight-admin reembed` has reported `public: swapped`** (plan Task 9) while `hindsight` is stopped. Merging starts `hindsight` again on the new model. Hindsight 1.3.0 names every TEI model `tei::384`, so the re-embed's write guard cannot keep a bge server out. That is why hindsight stays stopped until this deploys.

Re-embed: [rows embedded, duration]

Design: `docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md` §4

🤖 Generated with [Claude Code](https://claude.com/claude-code)
```
Expected: a draft PR URL. Link it in the thread. Fill in the re-embed line in Task 10 Step 1.

---

## Task 9: The outage window: stop, back up, re-embed

**Files:** host only. Start at the agreed time.

- [ ] **Step 1: Nothing else is about to merge**

```bash
gh pr list --state open --json number,title,labels --jq '.[] | "\(.number) \(.title) \([.labels[].name] | join(","))"'
```
Expected: no PR with an `automerge` label other than this work. Otherwise wait, or ask the user to hold it.

- [ ] **Step 2: Stop hindsight**

```bash
ssh silverstone.local 'sudo docker stop -t 60 hindsight && sudo docker ps -a --filter "name=^hindsight$" --format "{{.Names}} {{.Status}}"; date -Iseconds'
```
Expected: `hindsight Exited (...)`. Record the time: the outage starts here. It covers the API, worker and dashboard; MCP and retain clients fail until Task 10.

- [ ] **Step 3: Back up, and keep that dump out of rotation**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
set -euo pipefail
docker exec hindsight-db-backup /backup.sh 2>&1 | tail -3
f=$(ls -t /mnt/spool/apps/data/hindsight/backups/last/postgres-[0-9]*.sql.gz | head -1)
ln "$f" "/mnt/spool/apps/data/hindsight/backups/pre-reembed-$(date +%Y%m%d).dump"
ls -l "$f" /mnt/spool/apps/data/hindsight/backups/pre-reembed-*.dump
EOF
```
Expected: a `postgres-<today>-<time>.sql.gz` of about 1 GB (980 MB on 2026-11-28), hard-linked as `pre-reembed-<today>.dump`. The file is a `pg_dump --format=custom` despite its suffix. The `[0-9]` in the glob skips `postgres-latest.sql.gz`: that is a symlink, and hard-linking a symlink would keep only the link.

- [ ] **Step 4: Env for the one-off container**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
set -euo pipefail
umask 077
docker inspect hindsight --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -v '^$' \
  | sed 's#^HINDSIGHT_API_EMBEDDINGS_TEI_URL=.*#HINDSIGHT_API_EMBEDDINGS_TEI_URL=http://hindsight-tei-embed-next:80#' > /root/hs-reembed.env
grep '^HINDSIGHT_API_EMBEDDINGS_' /root/hs-reembed.env
sed 's/=.*//' /root/hs-reembed.env | grep -ciE 'key|password|secret|token' || true
EOF
```
Expected: `HINDSIGHT_API_EMBEDDINGS_PROVIDER=tei` and `HINDSIGHT_API_EMBEDDINGS_TEI_URL=http://hindsight-tei-embed-next:80`, then `0`. The container's own env holds no secrets: they come from the secret file, which the next step mounts.

- [ ] **Step 5: Start the re-embed**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
set -euo pipefail
docker rm hindsight-reembed >/dev/null 2>&1 || true
docker run -d --name hindsight-reembed --network hindsight_default --user 568:568 \
  --env-file /root/hs-reembed.env \
  -v /mnt/spool/apps/config/hindsight/env:/run/secrets/hindsight_env:ro \
  --entrypoint sh ghcr.io/vectorize-io/hindsight:1.3.0-slim \
  -c 'set -a; . /run/secrets/hindsight_env; set +a; exec /app/api/.venv/bin/hindsight-admin reembed --all-schemas'
EOF
```
Expected: a container ID.

- [ ] **Step 6: Watch it**

Start this in the background and wait for its notification:
```bash
ssh silverstone.local 'sudo docker wait hindsight-reembed'
```
Meanwhile, check progress every few minutes:
```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
docker logs hindsight-reembed 2>&1 | tail -4 | cut -c1-200
docker exec hindsight-db psql -U postgres -d postgres -Atc "select count(*) filter (where embedding_next is not null), count(*) from public.memory_units" 2>&1 | tail -1
EOF
```
Expected: the log starts with `New embedding model: tei::384` and `Re-embedding schema 'public'...`. The first count climbs toward the second. Once the swap has happened, the query reports that `embedding_next` does not exist.

- [ ] **Step 7: Result**

```bash
ssh silverstone.local 'sudo docker inspect -f "{{.State.ExitCode}}" hindsight-reembed; sudo docker logs hindsight-reembed 2>&1 | tail -6' | tee "$SCRATCH/reembed-tail.log"
```
Expected: `0`, then `public: swapped, N rows embedded` and `Next: restart every server with the new model ...`.

**If the exit code is not 0:** read the log. The run is resumable, so run Step 5 again once. If it fails a second time, do not merge PR 2; follow **Rollback**, "before the swap".

- [ ] **Step 8: Clean up the one-off**

```bash
ssh silverstone.local 'sudo docker rm hindsight-reembed && sudo rm -f /root/hs-reembed.env && echo CLEAN'
```
Expected: `hindsight-reembed` and `CLEAN`. **Do not start `hindsight` by hand:** on bge it would write the wrong vectors into the swapped column.

---

## Task 10: Deploy PR 2, finish, verify (spec V5) `[USER]` for the merge

- [ ] **Step 1: Mark ready and merge `[USER]`**

```bash
gh pr ready <PR 2 number>
```
Fill in PR 2's `Re-embed:` line from `$SCRATCH/reembed-tail.log` and the Task 9 times. Then the user merges. Portainer recreates `tei-embed` on hs-embed-1 and starts `hindsight` once it is healthy.

- [ ] **Step 2: Containers**

```bash
ssh silverstone.local 'sudo bash -s' <<'EOF'
docker ps -a --filter name=hindsight --format '{{.Names}}\t{{.Status}}'
docker exec hindsight-tei-embed curl -fsS http://localhost:80/info | jq -c '{model_id, max_input_length, max_batch_tokens}'
date -Iseconds
EOF
```
Expected:
- `hindsight` `Up`. `hindsight-tei-embed` `(healthy)` serving `hindsight-ai/hs-embed-1` (8192, 8192). No `hindsight-tei-embed-next`.
- If `hindsight-tei-embed-next` is still listed, Portainer did not remove the orphan: `ssh silverstone.local 'sudo docker rm -f hindsight-tei-embed-next'`.
- If `hindsight` is still `Exited` and `tei-embed` serves hs-embed-1: `ssh silverstone.local 'sudo docker start hindsight'`.

Record the printed time as `SWAPPED_AT`. The outage ends here.

- [ ] **Step 3: Remove the write guard**

```bash
ssh silverstone.local "sudo docker exec hindsight sh -c 'set -a; . /run/secrets/hindsight_env; set +a; exec /app/api/.venv/bin/hindsight-admin reembed --all-schemas --finish'"
```
Expected: `public: finished`.

- [ ] **Step 4: Stored vectors are in hs-embed-1's space**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/vector_check.py" http://hindsight-tei-embed:80
```
Expected: `memory_units` p05 ≥ 0.99 and median about 1.000; `mental_models` median ≥ 0.99. Every row was just embedded from its current text, so this beats Task 7 Step 1's baseline.

- [ ] **Step 5: Recall and logs**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/recall_check.py"
ssh silverstone.local 'sudo docker logs --since 15m hindsight 2>&1 | grep -iE "reembed|guard|embedding_model|traceback|error" | cut -c1-240 | tail -15'
```
Expected: N > 0 results, and no guard, 503 or traceback lines.

- [ ] **Step 6: New writes (an hour or more later)**

```bash
"$SCRATCH/hs-py.sh" "$SCRATCH/vector_check.py" http://hindsight-tei-embed:80 <SWAPPED_AT>
```
Expected: `memory_units` written since the restart, p05 ≥ 0.99. If it reports too few rows, run it again later. New memories come from normal use, such as session-end retains.

---

## Task 11: Record the result

**Files:**
- Modify: `docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md` (append `## 8. As-built (<date>)`)

- [ ] **Step 1: Write the as-built section**

Record:
- Task 2's probe results and the `EXTRA_BODY` decision (plus the User-Agent override, if one was needed), and Task 2 Step 3's Groq limits.
- Task 3 and Task 6's VRAM figures.
- Task 7's baselines and throughput.
- The re-embed's rows, duration and outage, and Task 10's checks.
- Any deviation from this plan and why.

- [ ] **Step 2: Commit and PR**

```bash
git switch -c t3/hindsight-model-refresh-as-built origin/master
git add docs/superpowers/specs/2026-11-28-hindsight-model-refresh-design.md
git commit -m "docs(hindsight): as-built for the model refresh" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
git push -u origin t3/hindsight-model-refresh-as-built
gh pr create --base master --title "docs(hindsight): as-built for the model refresh" --body "As-built record for the hs-rerank-1 / hs-embed-1 / CLIProxyAPI-Groq change.

🤖 Generated with [Claude Code](https://claude.com/claude-code)"
```

- [ ] **Step 3: Follow-ups to raise with the user**

- Delete `/mnt/spool/apps/config/hindsight/env.bak-2026-11-28` and, after a few weeks, `pre-reembed-<date>.dump`, or keep them.
- File the TEI identity issue upstream (spec §6): only with the user's OK, since it publishes to an external tracker.
- The `hs-decide-1-flash` sizing (spec §7).

---

## Rollback

| Situation | Do this |
|---|---|
| PR 1 misbehaves (reranker, member 1, a TEI) | Revert PR 1 (`gh pr create` with `git revert <merge commit>`) and merge. Member 1 returns to leto. The key stays in the secret file (unused, but sent to leto's vLLM on every member-1 call), so also remove the `HINDSIGHT_API_LLM_1_API_KEY` line from `/mnt/spool/apps/config/hindsight/env` (copy at `env.bak-2026-11-28`). |
| Re-embed fails before the swap | `sudo docker start hindsight` (still bge, unharmed). The run dropped the old vector indexes, so rebuild them: `ssh silverstone.local "sudo docker exec hindsight sh -c 'set -a; . /run/secrets/hindsight_env; set +a; exec /app/api/.venv/bin/hindsight-admin repair-bank --all'"`. `mental_models` (485 rows) works without its index. The leftover `embedding_next` column, fill trigger and partial index do no harm, and a later run resumes from them. Leave PR 2 in draft. |
| Swapped, but PR 2 must not ship | Keep `hindsight` stopped. Go back to bge: recreate `/root/hs-reembed.env` (Task 9 Step 4) with `HINDSIGHT_API_EMBEDDINGS_TEI_URL=http://hindsight-tei-embed:80` (bge). Run the Task 9 Step 5 container once with `reembed --all-schemas --finish`, then once as written. Then `docker start hindsight`, then `--finish` again (Task 10 Step 3). `--finish` comes first because, with both models named `tei::384`, a run would otherwise stop at `already swapped`. |
| After PR 2, go back | The same in reverse: a PR that brings back a temporary TEI on bge, `--finish`, the one-off run against it with `hindsight` stopped, then a PR that reverts PR 2. Last resort: with `hindsight` stopped, `sudo docker exec hindsight-db-backup sh -c 'PGPASSWORD=$(cat /run/secrets/hindsight_db_password) pg_restore -h hindsight-db -U postgres -d postgres --clean --if-exists --single-transaction /backups/pre-reembed-<date>.dump'`. This also drops every memory written since the dump. |
