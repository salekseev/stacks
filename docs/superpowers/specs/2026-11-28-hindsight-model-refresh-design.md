# Hindsight model refresh: hs-rerank-1, hs-embed-1, CLIProxyAPI/Groq failover — Design Spec

- **Date:** 2026-11-28
- **Status:** Design approved 2026-11-28. Spec drafted for user review.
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

Groq rule that matters here: for non-GPT-OSS models, `reasoning_format` must be `parsed` or `hidden` when a request uses tool calling or JSON mode, and the default `raw` returns 400. Reflect uses tools, so member 1 sends `reasoning_format: hidden` through `EXTRA_BODY`. CPA's model page does not list `reasoning_format` among supported parameters, so pass-through is unverified (P2 in §5).

Key: a dedicated CPA client key, created 2026-11-28 through CPA's management API. It is the fourth entry in `access.api-keys` (saved to `config.yaml`) and is stored on silverstone as `HINDSIGHT_API_LLM_1_API_KEY` in `/mnt/spool/apps/config/hindsight/env`. The pre-change file is kept as `env.bak-2026-11-28`. With that key, `/v1/models` returned 200 and listed `qwen/qwen3.8-27b`.

## 3. Changes to `stacks/hindsight.yaml`

### 3.1 PR 1 (Deploy 1)

**`tei-reranker`:** `--model-id=hindsight-ai/hs-rerank-1`, `--max-batch-tokens=8192`. Same image, cache volume, flags and `HINDSIGHT_API_RERANKER_*` env.

**New `tei-embed-next`** (temporary, removed in PR 2): a copy of `tei-embed` with `container_name: hindsight-tei-embed-next`, `--model-id=hindsight-ai/hs-embed-1` and `--max-batch-tokens=8192`. It mounts the **same** cache directory as `tei-embed` (`/mnt/spool/apps/data/hindsight/tei-embed/cache`), so PR 2 starts without a download. The two processes load different models, so they never write the same cache entry. Hindsight does not use it yet.

**`hindsight` environment, member 1:**

```yaml
HINDSIGHT_API_LLM_1_PROVIDER: openai
HINDSIGHT_API_LLM_1_BASE_URL: http://cliproxyapi:8317/v1
HINDSIGHT_API_LLM_1_MODEL: qwen/qwen3.8-27b
HINDSIGHT_API_LLM_1_REASONING_EFFORT: none
HINDSIGHT_API_LLM_1_EXTRA_BODY: '{"reasoning_format":"hidden"}'
```

- Remove `HINDSIGHT_API_LLM_1_API_KEY: none`. The key comes from the secret file, which is sourced after `environment:`. Members do not inherit the primary's key (Hindsight `config.py` `_parse_llm_members`).
- Keep `HINDSIGHT_API_LLM_OPENAI_COMPATIBLE_JSON_MODE: "false"`. Groq rejects structured output combined with tools, and reflect uses tools. Schema-in-prompt is the known-good path.
- Comments: the secret-file rule becomes "LLM keys only: the codex-lb key and the CPA key". Rewrite the member-1, JSON-mode, max-concurrency and reasoning-effort comments that name vLLM, gemma-4 or `192.168.1.147`. `MAX_RETRIES`, `TIMEOUT`, `MAX_CONCURRENT` and the strategy stay as they are.
- `hindsight` gains `depends_on` on `tei-embed` and `tei-reranker` with `condition: service_healthy`. Both healthchecks report `healthy` on silverstone today. This keeps hindsight from initializing against a TEI that is still loading a new model, which happens in both deploys.

`cliproxyapi` is already on `shared-services`, which hindsight joins, so there are no network changes.

### 3.2 PR 2 (Deploy 2, after the re-embed)

- `tei-embed`: `--model-id=hindsight-ai/hs-embed-1`, `--max-batch-tokens=8192`. Same container name, so `HINDSIGHT_API_EMBEDDINGS_TEI_URL` (`http://hindsight-tei-embed:80`) does not change.
- Remove `tei-embed-next`.
- Update the embeddings comment (`BAAI/bge-small-en-v1.5, 384d`). Note the identity caveat (§6) there, so a future model change repeats the stop-then-re-embed procedure.

## 4. Rollout

Data: 182,658 rows in `public.memory_units` and 485 in `public.mental_models` (2026-11-28). No tenant schemas hold these tables.

**Why hindsight must be stopped for the re-embed.** `hindsight-admin reembed` guards the swap by tagging each server's connections with `embedding_model_id()` = `provider:model:dimension`. Hindsight 1.3.0's `RemoteTEIEmbeddings` keeps the TEI model name only in a private `_model_id`, which that function does not read (`engine/embeddings.py:2566`). So `bge-small` and `hs-embed-1` are both `tei::384`. The guard cannot tell an old-model server from a new one, so writes between the swap and the restart would land old-model vectors in the new column. A re-run would not repair them, because it reports "already swapped".

1. **Merge and deploy PR 1** (Portainer). Run V1–V4 (§5).
2. **Throughput probe:** time `/embed` on `hindsight-tei-embed-next` with a few hundred real memory texts to estimate the outage. Proceed only if the estimate is acceptable.
3. **Backup:** run an on-demand dump through `hindsight-db-backup` *(verify: the image's `/backup.sh`)*. The swap drops the old `embedding` column, and the only other way back is another full re-embed.
4. `docker stop hindsight`. This stops the API, worker and Control Plane: the dashboard returns 502, and MCP and retain clients fail until step 6.
5. **Re-embed** in a one-off container. It gets the same non-secret env as `hindsight`, taken from `docker inspect`, plus the secret file, on `hindsight_default`, with uid 568. The embeddings URL is overridden to `http://hindsight-tei-embed-next:80`:
   `hindsight-admin reembed --all-schemas` (`/app/api/.venv/bin/hindsight-admin`). Expect the printed model `tei::384` and `public: swapped, N rows embedded`. It can be resumed: if interrupted, re-run it.
6. **Merge and deploy PR 2.** Portainer recreates `tei-embed` with `hs-embed-1`, and `hindsight` starts once it is healthy.
7. `docker exec hindsight hindsight-admin reembed --all-schemas --finish`. Run V5.

**Rollback**

| Part | How |
|---|---|
| Reranker, failover | Revert the PR 1 lines and redeploy |
| Embeddings, before step 5 finishes | Leave hindsight on bge (no PR 2); restart `hindsight`. The run drops the old vector indexes at its start, so recall scans without an index until they are rebuilt *(verify: startup index reconcile)*. A half-done run leaves an `embedding_next` column and trigger that a later run resumes or replaces *(verify cleanup before relying on it)* |
| Embeddings, after the swap | Restore the step-3 dump, or run the same stop-then-re-embed procedure back to bge |

## 5. Verification

- **V1 TEI:** `/info` on both new services shows the expected `model_id`, `max_input_length: 8192` and `healthy`.
- **V2 GPU:** `nvidia-smi` on silverstone shows per-process VRAM for the three TEI processes during the PR 1 window, and two afterwards.
- **V3 Recall** through the API returns results; the hindsight log shows the TEI reranker initialized with no errors.
- **V4 CPA probes**, from inside the `hindsight` container (python `urllib`; the image has no curl), with `HINDSIGHT_API_LLM_1_API_KEY`, `model: qwen/qwen3.8-27b`, `reasoning_effort: none`:
  - **P1** prompt-only JSON, no `response_format`: 200 with JSON that parses.
  - **P2** a tool call (`tools`, `tool_choice: auto`), with and without `reasoning_format: hidden`. This decides whether `EXTRA_BODY` stays. If CPA rejects the field, drop it and keep whichever variant returns `tool_calls`.
  - **P3** about 10K input tokens with `max_tokens: 64000`, the retain default `HINDSIGHT_API_RETAIN_MAX_COMPLETION_TOKENS`. Record the result as 200, 413 (TPM) or 400 (output cap). This tells us whether retain can ever fail over to Groq; it is information, not a pass/fail gate.
- **V5 After the swap:** reembed's `finished`; a recall for a fact known to be stored before the switch finds it near the top; new retains succeed.

## 6. Known limits and risks

- **Groq free tier.** Groq's rate-limits table gives the three models 30 RPM, 1K requests/day, 8K tokens/min and 200K tokens/day *(verify on the user's limits page)*. Calls larger than the per-minute budget fail with 413, so most reflect calls and possibly retain (P3) will not fit. This is no worse than today with leto off, and small calls do get through. Failover member 1 is the last member, so such a call fails.
- **Re-embed identity (upstream).** Hindsight's TEI client reports every TEI model as `tei::384` (§4). Candidate upstream issue for vectorize-io/hindsight, to be filed only with the user's OK.
- **GPU headroom.** The A400 runs three TEI processes during the PR 1 window and two afterwards. The 4080's ~0.5 GB per process likely overstates A400 use (the current models take 158 MiB each there), but Plex and Frigate peaks were not observed; V2 measures it.
- **English retrieval.** See §2.2.
- **Outage.** Hindsight is down during step 5. Clients that retain while it is down get errors.

## 7. Follow-ups (out of scope)

- `hs-decide-1-flash`: observe A400 usage over a week, including Frigate and Plex peaks. The idle snapshot shows about 3.7 GB free, which is more than the earlier 2.6 GB estimate, but not a peak. Then size `--max-model-len` and `HINDSIGHT_API_DECISION_MODEL_MAX_REQUEST_TOKENS`.
- File the TEI identity issue upstream, if the user agrees.
