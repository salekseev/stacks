# Hindsight model refresh: hs-rerank-1, hs-embed-1, CLIProxyAPI/Groq failover — Design Spec

- **Date:** 2026-11-28
- **Status:** Design approved 2026-11-28. Corrected the same day against the Hindsight 1.3.0 source and silverstone, while writing the plan (`docs/superpowers/plans/2026-11-28-hindsight-model-refresh.md`).
- **Stack file:** `stacks/hindsight.yaml`, changed in two PRs (§4)
- **Author:** brainstormed with Claude Code
- **Host facts:** checked on silverstone 2026-11-28 unless marked *(verify)*; the plan checks every *(verify)* item.

---

## 1. Goal & framing

Move hindsight onto Hindsight AI's own retrieval models and make the stack depend only on silverstone:

1. Reranker `cross-encoder/ms-marco-MiniLM-L-6-v2` → `hindsight-ai/hs-rerank-1`, on the GPU.
2. Embedder `BAAI/bge-small-en-v1.5` → `hindsight-ai/hs-embed-1`, on the GPU, with every stored vector re-embedded.
3. Failover member 1: vLLM `gemma-4-12b` on `192.168.1.147` (leto, often off) → Groq `qwen/qwen3.8-27b` through the CLIProxyAPI stack. Member 0 stays `gpt-6-luna` via codex-lb.

Not goals:

- The `hs-decide-1-flash` decision model. Deferred until the A400's headroom is known under real load (§7).
- A Hindsight version bump. The stack already runs `1.3.0-slim`, which has everything used here.
- Changing the primary LLM, its reasoning efforts, or the CLIProxyAPI stack.

## 2. Decisions and evidence

### 2.1 Reranker: hs-rerank-1

114M-parameter multilingual cross-encoder (ModernBERT, `ModernBertForSequenceClassification`), 8,192-token context, MIT. Scores from its model card (nDCG@10, vendor-run):

| Benchmark | hs-rerank-1 | ms-marco-MiniLM-L-6-v2 (current) |
|---|---|---|
| NanoBEIR (BM25 top 100) | **0.713** | 0.654 |
| BRIGHT | **0.151** | 0.121 |
| KnowMeBench | **0.523** | 0.474 |
| MemBench | **0.771** | 0.746 |
| ConvoMem | **0.667** | 0.619 |

It wins every row against the current model. The reranker holds no state, so rollback is a revert.

### 2.2 Embedder: hs-embed-1

112M parameters, 384 dimensions (same as today), 8,192-token context, no query or passage prefixes, MIT. From its model card:

| Benchmark | hs-embed-1 | bge-small-en-v1.5 (current) |
|---|---|---|
| NanoBEIR | 0.613 | **0.626** |
| MTEB English v2 retrieval | 0.508 | **0.539** |
| LMEB (memory retrieval) | **0.523** | 0.495 |
| BEAM 100K, Hindsight-sized chunks | **46.5** | 44.1 |
| BEAM 1M, Hindsight-sized chunks | **32.7** | 30.6 |
| LongEmbed needle/passkey | **0.751** | 0.239 |
| MIRACL (7 languages) | **0.520** | 0.196 |

Accepted trade-off: slightly worse on general English retrieval, better on memory retrieval, long inputs and non-English text. Neither model covers Russian.

**A re-embed is required.** The vector format is compatible (384-d, normalized, cosine), so Hindsight would start without complaint, but the two models' vector spaces are unrelated. Mixing them silently turns recall's semantic leg into noise for every old memory.

### 2.3 Both models on the GPU

Smoke-tested locally on 2026-11-28 with `text-embeddings-inference:89-1.10.0` (the Ada build of the same release silverstone runs as `86-1.10.0`) on an RTX 4080 SUPER:

| | Backend | VRAM, `--max-batch-tokens` 4096 | VRAM at 8192 | Output |
|---|---|---|---|---|
| hs-rerank-1 | `FlashModernBert`, CUDA | 522 MiB | 522 MiB | `/rerank` ranked the relevant text 0.995 vs ~1e-5 for the others |
| hs-embed-1 | `FlashModernBert`, CUDA, mean pooling | 490 MiB | 490 MiB | 384-d, norm 1.0; cos(doc, matching query) 0.70 vs 0.30 unrelated |

At 4096, TEI warns and truncates any input longer than 4,096 tokens. At 8192 the warning goes away and idle VRAM does not change, so both services move to `--max-batch-tokens=8192`.

silverstone snapshot (2026-11-28): RTX A400, 330 of 4,094 MiB used, all by the two current TEI processes (158 MiB each). Frigate had restarted 12 minutes earlier and held no GPU memory. Plex, scrypted and go2rtc also have the GPU and use it on demand. This is a snapshot, not a peak.

### 2.4 Failover: Groq qwen/qwen3.8-27b via CLIProxyAPI

| Option | Verdict |
|---|---|
| Keep leto vLLM | Rejected: the box is often off, so failover often has nowhere to go |
| Groq via codex-lb model sources | Rejected: fails together with the primary whenever codex-lb is down |
| Gemini via CPA's Antigravity accounts | Rejected: bulk unattended traffic on accounts in a low-volume ToS trial |
| **Groq via CPA's openai-compatibility provider** | **Chosen**: separate gateway from codex-lb; the traffic goes to Groq, not the trial accounts |

Model: `qwen/qwen3.8-27b` (the user's choice), the only one of the three Groq models with a Hindsight reflect leaderboard score: 85.8, against 89.3 for gpt-6-luna and 86.2 for gemma-4-26b. Groq supports tool calling and strict structured output for it. It accepts `reasoning_effort` `none`, which spends no thinking tokens, matching how member 1 runs today.

Groq rule that matters here: for non-GPT-OSS models, `reasoning_format` must be `parsed` or `hidden` when a request uses tool calling or JSON mode, and the default `raw` returns 400. Hindsight 1.3.0 never sends native `tools` to any provider (`engine/providers/tools_via_schema.py`). Reflect's tool turns go out as a strict `json_schema` `response_format`, because `HINDSIGHT_API_LLM_STRICT_SCHEMA_REFLECT` defaults to true, and that applies whatever `OPENAI_COMPATIBLE_JSON_MODE` says. So member 1 sends `reasoning_format: hidden` through `EXTRA_BODY`. CPA's model page does not list `reasoning_format` among supported parameters, so pass-through is unverified (P2 in §5).

What member 1 receives from Hindsight 1.3.0 (`openai_compatible_llm.py`): `reasoning_effort: none` (an explicit setting is always sent), the `EXTRA_BODY` fields, and `max_tokens` rather than `max_completion_tokens` (provider `openai` with a custom base URL). Retain sets it to 64000 (`HINDSIGHT_API_RETAIN_MAX_COMPLETION_TOKENS` default); reflect and consolidation send no cap. At startup Hindsight soft-verifies every failover member and only logs a warning if one fails (`multi_llm.py` `verify_connection`).

Key: a dedicated CPA client key, created 2026-11-28 through CPA's management API. It is the fourth entry in `access.api-keys` (saved to `config.yaml`) and is stored on silverstone as `HINDSIGHT_API_LLM_1_API_KEY` in `/mnt/spool/apps/config/hindsight/env`. The pre-change file is kept as `env.bak-2026-11-28`. With that key, `/v1/models` returned 200 and listed `qwen/qwen3.8-27b`.

## 3. Changes to `stacks/hindsight.yaml`

### 3.1 PR 1 (Deploy 1)

**`tei-reranker`:** `--model-id=hindsight-ai/hs-rerank-1`, `--max-batch-tokens=8192`. Same image, cache volume, flags and `HINDSIGHT_API_RERANKER_*` env.

**New `tei-embed-next`** (temporary, removed in PR 2): a copy of `tei-embed` with `container_name: hindsight-tei-embed-next`, `--model-id=hindsight-ai/hs-embed-1` and `--max-batch-tokens=8192`, pinned with `--revision=241c31fa81801ed1fedc5370a008b89d8ccba025` (the snapshot pre-downloaded on 2026-11-28). With every TEI model named `tei::384`, new upstream weights would otherwise silently stop matching the stored vectors. `tei-embed-next` and `tei-reranker` get `start_period: 300s`: now that `hindsight` depends on their health, a slow model download must not turn them unhealthy. It mounts the **same** cache directory as `tei-embed` (`/mnt/spool/apps/data/hindsight/tei-embed/cache`), so PR 2 starts without a download. The two processes load different models, so they never write the same cache entry. Hindsight does not use it yet.

**`hindsight` environment, member 1:**

```yaml
HINDSIGHT_API_LLM_1_PROVIDER: openai
HINDSIGHT_API_LLM_1_BASE_URL: http://cliproxyapi:8317/v1
HINDSIGHT_API_LLM_1_MODEL: qwen/qwen3.8-27b
HINDSIGHT_API_LLM_1_REASONING_EFFORT: none
HINDSIGHT_API_LLM_1_EXTRA_BODY: '{"reasoning_format":"hidden"}'
```

- Remove `HINDSIGHT_API_LLM_1_API_KEY: none`. The key comes from the secret file, which is sourced after `environment:`. Members do not inherit the primary's key (Hindsight `config.py` `_parse_llm_members`).
- Keep `HINDSIGHT_API_LLM_OPENAI_COMPATIBLE_JSON_MODE: "false"`. It only governs soft-schema calls (retain, consolidation), which then send the schema in the prompt with no `response_format`. That is the path member 1 already ran on. Reflect's strict tool turns are unaffected (§2.4).
- Comments: the secret-file rule becomes "LLM keys only: the codex-lb key and the CPA key". Rewrite the member-1, JSON-mode, max-concurrency and reasoning-effort comments that name vLLM, gemma-4 or `192.168.1.147`. `MAX_RETRIES`, `TIMEOUT`, `MAX_CONCURRENT` and the strategy stay as they are.
- `hindsight` gains `depends_on` on `tei-embed` and `tei-reranker` with `condition: service_healthy`. Both healthchecks report `healthy` on silverstone today. This keeps hindsight from initializing against a TEI that is still loading a new model, which happens in both deploys.

`cliproxyapi` is already on `shared-services`, which hindsight joins, so there are no network changes.

### 3.2 PR 2 (Deploy 2, after the re-embed)

- `tei-embed`: `--model-id=hindsight-ai/hs-embed-1`, `--revision=241c31fa81801ed1fedc5370a008b89d8ccba025`, `--max-batch-tokens=8192`, `start_period: 300s`. Same container name, so `HINDSIGHT_API_EMBEDDINGS_TEI_URL` (`http://hindsight-tei-embed:80`) does not change.
- Remove `tei-embed-next`.
- Update the embeddings comment (`BAAI/bge-small-en-v1.5, 384d`). Note the identity caveat (§6) there, so a future model change repeats the stop-then-re-embed procedure.

## 4. Rollout

Data: 182,658 rows in `public.memory_units` and 485 in `public.mental_models` (2026-11-28). No tenant schemas hold these tables.

**Why hindsight must be stopped for the re-embed.** `hindsight-admin reembed` guards the swap by tagging each server's connections with `embedding_model_id()` = `provider:model:dimension`. Hindsight 1.3.0's `RemoteTEIEmbeddings` keeps the TEI model name only in a private `_model_id`, which that function does not read (`engine/embeddings.py:2566`). So `bge-small` and `hs-embed-1` are both `tei::384`. The guard cannot tell an old-model server from a new one, so writes between the swap and the restart would land old-model vectors in the new column. A re-run would not repair them, because it reports "already swapped".

0. **Before PR 1:** run the CPA probes (V4) from the running `hindsight` container, so PR 1 ships the `EXTRA_BODY` variant that works. Pre-download both models into their TEI caches on silverstone with a one-off TEI container. A first deploy that downloads during the healthcheck's start period could mark TEI unhealthy, and `depends_on` would then keep `hindsight` down.
1. **Merge and deploy PR 1** (Portainer). Run V1–V3 and the vector-space baseline (V5's check against both TEIs).
2. **Throughput probe:** time `/embed` on `hindsight-tei-embed-next` with about 1,000 real memory texts to estimate the outage. Proceed only if the estimate is acceptable.
3. `docker stop hindsight`. This stops the API, worker and Control Plane: the dashboard returns 502, and MCP and retain clients fail until step 6.
4. **Backup**, taken after the stop so the dump holds every write: `docker exec hindsight-db-backup /backup.sh`. Checked 2026-11-28: the image's on-demand script writes `/backups/last/postgres-<timestamp>.sql.gz` (a `pg_dump --format=custom`, about 980 MB) and relinks daily, weekly and monthly. A hard link (`pre-reembed-<date>.dump`) keeps that dump out of rotation. The swap drops the old `embedding` column, and the only other way back is another full re-embed.
5. **Re-embed** in a one-off container. It gets the same non-secret env as `hindsight`, taken from `docker inspect`, plus the secret file, on `hindsight_default`, with uid 568. The embeddings URL is overridden to `http://hindsight-tei-embed-next:80`:
   `hindsight-admin reembed --all-schemas` (`/app/api/.venv/bin/hindsight-admin`). Expect the printed model `tei::384` and `public: swapped, N rows embedded`. It can be resumed: if interrupted, re-run it.
6. **Merge and deploy PR 2.** Portainer recreates `tei-embed` with `hs-embed-1`, and `hindsight` starts once it is healthy.
7. `hindsight-admin reembed --all-schemas --finish` via `docker exec hindsight sh -c '...'`, with the secret env sourced, since `docker exec` skips the entrypoint. Run V5.

**Rollback**

| Part | How |
|---|---|
| Reranker, failover | Revert the PR 1 lines and redeploy |
| Embeddings, before step 5 finishes | Leave hindsight on bge (no PR 2); restart `hindsight`. The run drops the old vector indexes at its start, and nothing rebuilds them at startup. `hindsight-admin repair-bank --all` recreates the per-bank `memory_units` indexes (`reconcile_bank_vector_indexes`); `mental_models` (485 rows) works without its index. A half-done run leaves an `embedding_next` column, its fill trigger and a partial index. While hindsight stays on bge they do no harm: the trigger only clears `embedding_next` on writes. A later run resumes from them |
| Embeddings, after the swap | Restore the step-3 dump, or run the same stop-then-re-embed procedure back to bge |

## 5. Verification

- **V1 TEI:** `/info` on both new services shows the expected `model_id`, `max_input_length: 8192` and `healthy`.
- **V2 GPU:** `nvidia-smi` on silverstone shows per-process VRAM for the three TEI processes during the PR 1 window, and two afterwards.
- **V3 Recall** through the API returns results. The hindsight log shows the TEI reranker initialized with no errors, and no `Failover LLM member ... failed connection verification` warning (startup's soft check of member 1, sent with the configured `EXTRA_BODY`).
- **V4 CPA probes**, before PR 1, from inside the `hindsight` container (python `urllib`; the image has no curl), with `HINDSIGHT_API_LLM_1_API_KEY`, `model: qwen/qwen3.8-27b`, `reasoning_effort: none`:
  - **P1** soft schema, as retain and consolidation send it: schema in the system prompt, no `response_format`, `reasoning_format: hidden`. Pass: 200 with JSON that parses.
  - **P2** strict `json_schema` `response_format`, as reflect's tool turns send it, with and without `reasoning_format: hidden`. This decides whether `EXTRA_BODY` stays. If CPA rejects the field, drop it and keep whichever variant returns schema-valid JSON.
  - **P3a** short input with `max_tokens: 64000`, the retain default. **P3b** about 10K input tokens with no cap. Record each as 200, 413 (TPM) or 400 (output cap). They tell us whether retain and long reflects can ever fail over to Groq. They are information, not a pass/fail gate.
- **V5 Vector space:** embed the current text of a random sample of rows with a given TEI and compare with the stored vector (cosine). Baseline after PR 1: close to 1 against `hindsight-tei-embed` (bge) and far lower against `hindsight-tei-embed-next`. Old rows whose entity names changed after they were written can sit below 1. After the swap: close to 1 against `hindsight-tei-embed` (now hs-embed-1), 5th percentile at least 0.99. Also: reembed's `finished`, recall returns results, and a new retain succeeds.

## 6. Known limits and risks

- **Groq free tier.** Groq's rate-limits table gives the three models 30 RPM, 1K requests/day, 8K tokens/min and 200K tokens/day *(verify on the user's limits page)*. Calls larger than the per-minute budget fail with 413, so most reflect calls and possibly retain (P3) will not fit. This is no worse than today with leto off, and small calls do get through. Failover member 1 is the last member, so such a call fails.
- **CPA's 403 cooldown.** CPA forwards the client's User-Agent to openai-compatibility upstreams, falling back to `cli-proxy-openai-compat` only when the client sends none. It cools a credential down for 30 minutes after any upstream 403. On 2026-11-28 a probe sent with Python's `urllib` got Cloudflare's `403 error code: 1010` from Groq, and the next calls returned `503 auth_unavailable`. Hindsight sends the OpenAI SDK's agent, and the V4 probes use the same SDK. If Cloudflare refuses that agent too, `HINDSIGHT_API_LLM_1_DEFAULT_HEADERS` can set another one.
- **Re-embed identity (upstream).** Hindsight's TEI client reports every TEI model as `tei::384` (§4). Candidate upstream issue for vectorize-io/hindsight, to be filed only with the user's OK.
- **GPU headroom.** The A400 runs three TEI processes during the PR 1 window and two afterwards. The 4080's ~0.5 GB per process likely overstates A400 use (the current models take 158 MiB each there), but Plex and Frigate peaks were not observed; V2 measures it.
- **English retrieval.** See §2.2.
- **Outage.** Hindsight is down during step 5. Clients that retain while it is down get errors.
- **A redeploy during the window.** Any merge to `master` between step 4 and step 6 makes Portainer redeploy the stack, and `compose up` starts the stopped `hindsight` on bge. Before the swap that is harmless. After it, bge vectors land in the new column, because of the identity bug. No other PR merges in that window. Renovate automerges run before 04:00 on Mondays, so avoid Sunday night.

## 7. Follow-ups (out of scope)

- `hs-decide-1-flash`: observe A400 usage over a week, including Frigate and Plex peaks. The idle snapshot shows about 3.7 GB free, which is more than the earlier 2.6 GB estimate, but not a peak. Then size `--max-model-len` and `HINDSIGHT_API_DECISION_MODEL_MAX_REQUEST_TOKENS`.
- File the TEI identity issue upstream, if the user agrees.
