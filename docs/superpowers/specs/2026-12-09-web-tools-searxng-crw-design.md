# Self-hosted web search and extraction (SearXNG + crw) for Hermes and Nod — Design Spec

- **Date:** 2026-12-09
- **Status:** Implemented 2026-12-17; as-built in §12.
- **Files:** `stacks/searxng.yaml` (new), `stacks/crw.yaml` (new), `stacks/hermes.yaml`, `stacks/hermes-gateway/Dockerfile`, `stacks/nod.yaml`, `.github/workflows/hermes-gateway-image.yml`, `renovate.json`
- **Host facts:** not yet verified on silverstone; every host-dependent value below is marked *(verify)* and is checked during implementation.

---

## 1. Goal & framing

Give two agents on silverstone — Hermes (`stacks/hermes.yaml`, v1.0.0) and Nod (`stacks/nod.yaml`, v0.10.11 / `pi-web-access` 0.41.0) — self-hosted web search and page extraction, with no published host ports and no public tunnel.

Decisions taken during brainstorming:

| Question | Decision |
|---|---|
| Who uses SearXNG? | **Agents only** — internal network, no tunnel, no published ports, no Valkey, rate limiter off |
| Scraper / extractor | **[fastcrw/crw](https://github.com/fastcrw/crw)** instead of upstream 5-service Firecrawl; reversible with one URL change per client because both clients speak the Firecrawl v2 API |
| JS rendering | **Lightpanda + Chrome** (`chromedp/headless-shell` fallback for complex SPAs Lightpanda cannot render) |
| crw LLM | **Enabled via `codex-lb`** (`http://codex-lb:2455/v1`) with a dedicated token-capped API key; `llm_fallback` stays **off** so the model runs only on explicit summary / structured-extraction / search-answer requests |
| Hosted fallbacks | **Kept in both clients** — SearXNG and crw are tried first, hosted tiers (Hermes keyless ring; Nod Exa/OpenAI) catch outages or empty results |
| Shared network (`web-tools`) | **Compose-owned by `stacks/searxng.yaml`** (`name: web-tools`, `internal: true`, `enable_ipv6: false`, fixed `/27`); `crw`, `hermes`, and `nod` join it as `external: true` |
| Chrome websocket / worker LAN gap | **Accepted for now**; an iptables egress-firewall sidecar (like Nod's `workspace-network`) is tracked as a follow-up (§11) |

## 2. Why crw over upstream Firecrawl

Upstream self-hosted Firecrawl requires five services (`api`, `playwright-service`, `redis`, `rabbitmq`, `nuq-postgres`), allocates 8 GB / 4 CPUs to the API and 4 GB to the browser, publishes `playwright-service` and `nuq-postgres` only as `:latest`, and ships no built-in private-IP SSRF guard for fresh scrapes.

`crw` fits silverstone much better:

- **Footprint:** one Rust server (`2g` cap) plus Lightpanda (`1g`) and optional `chromedp/headless-shell` (`2g`, `2g` shm) — roughly 5 GB peak instead of 12+ GB across five services, and completely stateless.
- **Native client compatibility:** crw serves Firecrawl's v2 API under `/firecrawl/v2/*` (used by Nod's `firecrawlBaseUrl: http://crw:3000/firecrawl`) and keeps a root `/v2/*` alias (used by Hermes' `firecrawl-py` SDK, which strips path prefixes and calls `/v2/*`).
- **Solves Nod's cache-only issue:** crw ignores unknown request fields, so `pi-web-access`'s `lockdown` flag does not trap scrapes in an empty cache.
- **Built-in SSRF checks:** crw validates resolved addresses on connect, and Lightpanda enforces `--block-private-networks` and `--block-cidrs` at the socket layer.
- **Versioned releases:** `ghcr.io/fastcrw/crw` publishes semver tags (`0.55.0` at design time).

**Accepted risks:**

- **Young, single-maintainer pre-1.0 project:** near-daily releases (`0.52` → `0.55` in five days). Mitigated by pinning versions and disabling Renovate automerge (§4.3).
- **Hermes relies on crw's deprecated root `/v2/*` alias:** if upstream removes that alias before Hermes/`firecrawl-py` supports a prefix, Hermes extraction breaks. Both `/firecrawl/v2/*` and `/v2/*` are covered in smoke tests (§8).
- **Minor Firecrawl API differences:** crw's compatibility doc notes minor metadata/error-code differences from Firecrawl; fine for markdown extraction and search, verified end to end (§8).
- **No Cloudflare interactive bypass:** neither crw nor self-hosted Firecrawl reliably clears interactive Cloudflare Turnstile checks. Hermes' durable Bot Screen Chrome profile (`stacks/AGENTS.md`) remains the fallback for those sites.

## 3. Topology & networking

```
  hermes-gateway ─┐                                ┌── searxng-egress ──► internet (search engines)
                  ├── web-tools (internal, IPv4) ──┼─► searxng  (172.31.255.200:8080)
  nod-server ─────┘   172.31.255.192/27            └─► crw      (172.31.255.201:3000)
                                                         │   │
                                        shared-services ─┘   └─ crw-browsers ──► crw-lightpanda:9222 ──► internet
                                              │                              └── crw-chrome:9222 ──────► internet
                                              ▼
                                        codex-lb:2455/v1
```

| Container | Networks | Reaches |
|---|---|---|
| `searxng` | `web-tools` (`172.31.255.200`), `searxng-egress` | Internet search engines; reachable from `crw`, `hermes-gateway`, `nod-server` |
| `crw` | `web-tools` (`172.31.255.201`), `shared-services`, `crw-browsers` | `searxng:8080`, `codex-lb:2455`, `crw-lightpanda:9222`, `crw-chrome:9222`, internet HTTP |
| `crw-lightpanda` | `crw-browsers` only | Internet only; isolated from `web-tools`, `shared-services`, and all other stacks |
| `crw-chrome` | `crw-browsers` only | Internet only; isolated from `web-tools`, `shared-services`, and all other stacks |
| `hermes-gateway` | existing (`hermes-net`, `shared-services`, `dind-net`) + `web-tools` | Adds `searxng:8080` and `crw:3000` |
| `nod-server` | existing (`backend`, `control`, `outbound`, `shared-services`, `nod-edge`) + `web-tools` | Adds `searxng:8080` and `crw:3000` (not joined by `nod-browser` or `nod-workspace`) |

### 3.1 Why a dedicated `web-tools` network instead of `shared-services`

1. **Narrow Nod SSRF allowlist:** Nod's `pi-web-access` extension blocks all private IPs unless listed in `ssrf.allowRanges`. Allowing the `shared-services` subnet would expose `codex-lb`, `cliproxyapi`, `hindsight`, and `gigaam` to Nod's web tools. A dedicated network with static IPs lets Nod allowlist strictly two `/32` addresses (`172.31.255.200/32`, `172.31.255.201/32`).
2. **IPv4-only (`enable_ipv6: false`):** silverstone's Docker daemon enables IPv6 on new bridges by default (see `stacks/codex-lb.yaml` and `stacks/cliproxyapi.yaml`). Disabling IPv6 on `web-tools` ensures container DNS resolves `searxng` and `crw` strictly to their fixed IPv4 `/32` addresses rather than dynamic IPv6 addresses outside Nod's allowlist.
3. **Subnet placement:** `172.31.255.192/27` (`ip_range: 172.31.255.208/28` for dynamic client IPs; `.200` and `.201` reserved below the dynamic range) sits directly below `cpa-edge` (`172.31.255.240/29`) and `codex-lb-edge` (`172.31.255.248/29`) at the top of Docker's `172.16.0.0/12` pool. *(verify free on silverstone before deploy)*

### 3.2 Network lifecycle ownership

`stacks/searxng.yaml` creates and owns `web-tools` with an explicit `name: web-tools` (preventing the `searxng_` project prefix), `internal: true`, `enable_ipv6: false`, and its IPAM block. `stacks/crw.yaml`, `stacks/hermes.yaml`, and `stacks/nod.yaml` reference it with `external: true`.

- **No manual host network command:** the subnet, `ip_range`, `internal`, and `enable_ipv6` flags live declaratively in git as one source of truth, with zero Compose unmanaged-network warnings.
- **Operational constraints:** `searxng` must be deployed first (once). Routine Portainer updates (`compose up -d`) leave `web-tools` intact. Running `compose down` / removing the `searxng` stack while `crw`, `hermes`, or `nod` are still attached will warn/fail to delete `web-tools` because Docker refuses to remove an in-use network; if `searxng` is ever retired while `crw` stays, move the `web-tools` network definition to `stacks/crw.yaml`.

### 3.3 SSRF & egress defenses

| Layer | Protection | Known gap |
|---|---|---|
| `crw` direct HTTP fetch | Checks every resolved IP at connect time (`url_safety`), blocking loopback, RFC-1918, link-local, CGNAT, multicast, and private IPv6. Operator-configured `[extraction.llm].base_url` is exempt (only caller-supplied LLM URLs are checked), so `http://codex-lb:2455/v1` works | None |
| `crw-lightpanda` | `--block-private-networks` plus upstream's full `--block-cidrs` list enforced on resolved sockets (covers websockets and workers) | None |
| `crw-chrome` | crw intercepts subresource HTTP requests via CDP `Fetch.requestPaused`; container is on `crw-browsers` only (no access to `web-tools` or `shared-services`) | **Websockets and web workers** spawned by an untrusted rendered page bypass CDP request interception and can reach RFC-1918 LAN addresses over `crw-browsers` egress. Accepted for now; iptables egress-firewall sidecar deferred (§11) |

## 4. New stacks & Renovate

Both stacks are **stateless**: no `/mnt/spool/apps/data/` datasets are created.

### 4.1 `stacks/searxng.yaml` (new)

Single service: `searxng` (`container_name: searxng`, `hostname: searxng`).

- **Image:** `searxng/searxng:latest@sha256:<digest>` (pinned by digest at implementation time; updated by Renovate's existing rolling-tag `pinDigests` rule).
- **Config:** inline Compose `configs:` mounted read-only at `/etc/searxng/settings.yml` (`uid: "977"`, `gid: "977"`, `mode: 0440`, matching the container's `searxng` user):
  - `use_default_settings: true`
  - `general`: `instance_name: "searxng"`, `privacypolicy_url: false`, `contact_url: false`, `donation_url: false`
  - `search`: `safe_search: 0`, `autocomplete: ""`, `default_lang: "auto"`, `formats: [html, json]` (JSON must be enabled explicitly or SearXNG returns `403` on `?format=json`; `html` stays on for debugging)
  - `server`: `limiter: false` (no Valkey needed), `public_instance: false`, `image_proxy: false`, `method: "GET"`
- **Environment:** `SEARXNG_BASE_URL: http://searxng:8080/`, `FORCE_OWNERSHIP: "false"`.
- **Secret:** `/mnt/spool/apps/config/searxng/env` (`1000:977 0640`) mounted via Docker secret `/run/secrets/searxng_env` and sourced by an entrypoint wrapper:
  ```yaml
  entrypoint:
    - sh
    - -c
    - 'set -a; . /run/secrets/searxng_env; set +a; : "$${SEARXNG_SECRET:?SEARXNG_SECRET not set}"; exec /usr/local/searxng/entrypoint.sh'
  ```
  The file sets `SEARXNG_SECRET=<64-hex>` (SearXNG's real env var; crw's reference compose uses `SEARXNG_SECRET_KEY`, which SearXNG ignores).
- **Hardening & resources:** `user: "977:977"`, `cap_drop: [ALL]`, `security_opt: [no-new-privileges:true]`, `tmpfs` for `/tmp` (`uid=977,gid=977,mode=1777,size=64m`) and `/var/cache/searxng` (`uid=977,gid=977,mode=0755,size=128m`), `mem_limit: 512m`, `memswap_limit: 512m`, `pids_limit: 256`. `read_only: true` is omitted because Docker Compose v2.33+ rejects inline `configs: content:` on read-only services (matching every other inline-config service in this repo; root-owned OS paths remain unwritable to UID 977). *(verify `entrypoint.sh` boots cleanly as `977:977` with the inline config mount)*
- **Healthcheck:** `wget -q --spider http://127.0.0.1:8080/healthz`, interval `15s`, timeout `5s`, retries `5`, `start_period: 15s`.
- **Networks:**
  - `web-tools` (`name: web-tools`, `internal: true`, `enable_ipv6: false`, `subnet: 172.31.255.192/27`, `ip_range: 172.31.255.208/28`), static `ipv4_address: 172.31.255.200`
  - `searxng-egress` (default bridge for internet egress)

### 4.2 `stacks/crw.yaml` (new)

Three services: `crw`, `lightpanda`, `chrome`.

**`crw`** (`container_name: crw`, `hostname: crw`)
- **Image:** `ghcr.io/fastcrw/crw:0.55.0` (or newest verified release at implementation time).
- **Config:** inline Compose `configs:` mounted at `/etc/crw/config.toml` (`uid: "568"`, `gid: "568"`, `mode: 0440`), selected via `CRW_CONFIG: /etc/crw/config` (`RUST_LOG` is left unset so `crw-server` keeps its default `info,html5ever=error` filter). Carries upstream's `config.docker.toml` defaults adapted for silverstone:
  - `[request]`: `deadline_ms_default = 15000`, `auto_extend_deadline_for_ladder = true`
  - `[server]`: `rate_limit_rps = 0`
  - `[renderer]`: `http_timeout_ms = 4000`, `lightpanda_timeout_ms = 4000`, `chrome_timeout_ms = 30000`, `chrome_intercept_resources = true`, `chrome_nav_budget_ms = 12000`, `chrome_challenge_max_retries = 1`, `chrome_backend = "vanilla"`, `chrome_context_pool_enabled = true`
  - `[renderer.lightpanda]`: `ws_url = "ws://crw-lightpanda:9222/"`
  - `[renderer.chrome]`: `ws_url = "ws://crw-chrome:9222/"`
  - `[renderer.chrome_pool]`: `size = 4`, `reserved_interactive_renders = 1` (sized for Chrome's 2 GB memory cap and two single-user agents; upstream's default 8 needs 3 GB)
  - `[search]`: `searxng_url = "http://searxng:8080"`, `query_expand = true`, `query_expand_variants = 3`, `answer_calibrated = true` (query expansion only triggers on requests asking for an answer/summary)
  - `[map.url_filter]`: `strip_tracking_params = true`, `drop_action_urls = true`, `gov_tld_drop_actions = false`
  - `[document]`: `enabled = true`, `sandbox = true`, `max_concurrent_parses = 2`, `sandbox_memory_bytes = 536870912`
  - `[extraction.llm]`: `provider = "openai-compatible"`, `base_url = "http://codex-lb:2455/v1"`, `model = "<fast model from codex-lb /v1/models>"` *(verify model id on silverstone during implementation)*, `max_tokens = 4096`, `max_concurrency = 4`, `timeout_ms = 60000` (`api_key` omitted from TOML; supplied via env)
  - `[extraction.llm_fallback]`: `enable = false` (prevents unbounded LLM spend on low-scoring scrapes)
  - No `[auth]` section: reachable only on `web-tools`, same trust boundary as `gigaam` and `searxng`.
- **Secret:** `/mnt/spool/apps/config/crw/env` (`1000:568 0640`) mounted via Docker secret `/run/secrets/crw_env`, containing `CRW_EXTRACTION__LLM__API_KEY=<codex-lb key>`, sourced by:
  ```yaml
  entrypoint:
    - sh
    - -c
    - 'set -a; . /run/secrets/crw_env; set +a; : "$${CRW_EXTRACTION__LLM__API_KEY:?CRW_EXTRACTION__LLM__API_KEY not set}"; exec crw-server'
  ```
- **Hardening & resources:** `user: "568:568"` *(verify PDF sandbox children run cleanly non-root; if not, drop `user:` while keeping `cap_drop: [ALL]` and `no-new-privileges:true`, and record why)*, `tmpfs: [/tmp:uid=568,gid=568,mode=1777,size=256m]`, `cap_drop: [ALL]`, `security_opt: [no-new-privileges:true]`, `mem_limit: 2g`, `memswap_limit: 2g`, `pids_limit: 512`. `read_only: true` is omitted because Docker Compose v2.33+ rejects inline `configs: content:` on read-only services.
- **Healthcheck:** `bash -c "exec 3<>/dev/tcp/127.0.0.1/3000 && printf 'GET /health HTTP/1.0\r\n\r\n' >&3 && head -n 1 <&3 | grep -q ' 200 '"` (runtime stage is `debian:bookworm-slim` without curl/wget; matches `stacks/cliproxyapi.yaml`).
- **Depends on:** `lightpanda` (`service_healthy`), `chrome` (`service_healthy`).
- **Networks:** `web-tools` (`external: true`, `ipv4_address: 172.31.255.201`), `shared-services` (`external: true`), `crw-browsers`.

**`lightpanda`** (`container_name: crw-lightpanda`, `hostname: crw-lightpanda`)
- **Image:** `lightpanda/browser:1.0.4@sha256:a9d899882899802bc3a6b82622a7ca394f8e1b828452869a0965d2e5097e6116` (release crw is tested against).
- **Environment:** `LIGHTPANDA_DISABLE_TELEMETRY: "true"`.
- **Command:** `/bin/lightpanda serve --host 0.0.0.0 --port 9222 --log-level info --block-private-networks --block-cidrs "0.0.0.0/8,10.0.0.0/8,127.0.0.0/8,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,224.0.0.0/4,240.0.0.0/4,192.0.0.0/24,192.0.2.0/24,198.18.0.0/15,198.51.100.0/24,203.0.113.0/24,fc00::/7,fe80::/10,fec0::/10,ff00::/8,::/96,64:ff9b:1::/48,2002::/16" --advertise-host crw-lightpanda` (`--advertise-host` must match `ws_url`).
- **Hardening, limits & health:** `cap_drop: [ALL]`, `security_opt: [no-new-privileges:true]`, `mem_limit: 1g`, `memswap_limit: 1g`, `pids_limit: 512`, `restart: unless-stopped`, bash `/dev/tcp/127.0.0.1/9222` healthcheck.
- **Networks:** `crw-browsers` only.

**`chrome`** (`container_name: crw-chrome`, `hostname: crw-chrome`)
- **Image:** `chromedp/headless-shell:latest@sha256:<digest>` (pinned by digest at implementation time).
- **Command:** `--remote-allow-origins=*`, `--ignore-certificate-errors`, `--disable-http2`, `--disable-blink-features=AutomationControlled`.
- **Hardening, limits & health:** `init: true`, `cap_drop: [ALL]`, `security_opt: [no-new-privileges:true]`, `shm_size: "2g"`, `mem_limit: 2g`, `memswap_limit: 2g`, `pids_limit: 1024`, `restart: unless-stopped`, bash `/dev/tcp/127.0.0.1/9222` HTTP `GET /json/version` healthcheck (requires both `socat` and `headless-shell`).
- **Networks:** `crw-browsers` only.

### 4.3 Renovate (`renovate.json`)

- **crw group rule** (placed at the end of `packageRules`, after the global patch/minor/major rules so it wins):
  - `matchDatasources: ["docker"]`
  - `matchPackageNames: ["ghcr.io/fastcrw/crw", "lightpanda/browser", "chromedp/headless-shell"]`
  - `groupName: "crw"`
  - `automerge: false`
  - `labels: ["dependencies", "renovate"]`
  Every bump of pre-1.0 crw or its browser containers arrives as one reviewed PR.
- **SearXNG:** uses the existing `pinDigests` rule for `:latest` tags and the repo's normal update policy.
- **Hermes `firecrawl-py`:** two new regex `customManagers` (matching `stacks/hermes-gateway/Dockerfile` and `stacks/hermes.yaml`, mirroring `hindsight-client`), with `"firecrawl-py"` added to the existing `hermes` group (`automerge: false`) and `"pypi"` added to that rule's `matchDatasources` (matching the `hindsight` group rule).

## 5. Client wiring

### 5.1 Hermes (`stacks/hermes.yaml`, `stacks/hermes-gateway/Dockerfile`, `.github/workflows/hermes-gateway-image.yml`)

- **Bake `firecrawl-py` into the gateway image:** upstream `nousresearch/hermes-agent:v1.0.0` does **not** install `--extra firecrawl` (`firecrawl-py==4.53.2`), and `stacks/hermes.yaml` runs with `HERMES_DISABLE_LAZY_INSTALLS=1` on a sealed root-owned venv (`/opt/hermes/.venv`). Without it, `web_extract` against `FIRECRAWL_API_URL` fails with `ImportError`.
  - Install `firecrawl-py==4.53.2` alongside `hindsight-client==1.3.1` in `stacks/hermes-gateway/Dockerfile` (honoring the base image's 3-day uv release cooldown).
  - Extend the tag contract in `.github/workflows/hermes-gateway-image.yml` from `<hermes>-op<op>-hs<hs>` to `<hermes>-op<op>-hs<hs>-fc<fc>` (e.g. `v1.0.0-op2.43.0-hs1.3.1-fc4.53.2`) and verify `from firecrawl import Firecrawl` in the workflow's smoke check.
- **Private-URL safety verified:** in Hermes v1.0.0 (`plugins/web/firecrawl/provider.py` and `plugins/web/searxng/provider.py`), `is_safe_url` checks only the target page URL (and post-redirect URL), never `FIRECRAWL_API_URL` or `SEARXNG_URL`.
- **Compose changes (`stacks/hermes.yaml`):**
  - Bump `hermes-gateway` image tag to include `-fc4.53.2`.
  - Add `web-tools` (`external: true`) to `hermes-gateway` networks only (not `dind` or `cloudflared`).
  - Add `SEARXNG_URL=http://searxng:8080` and `FIRECRAWL_API_URL=http://crw:3000` to `hermes-gateway` `environment:` (non-secret; document in header alongside STT/Hindsight). *(verify during smoke test whether `firecrawl-py` 4.53.2 accepts `api_url` with `api_key` omitted or requires a dummy `FIRECRAWL_API_KEY=unused`)*
- **One-time host config (after redeploy):**
  ```sh
  docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway hermes config set web.search_backend searxng
  docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway hermes config set web.extract_backend firecrawl
  ```
  Leave `web.keyless_fallback` at default `true` so the hosted keyless ring remains as fallback.

### 5.2 Nod (`stacks/nod.yaml` + host `web-search.json`)

- **Compose change (`stacks/nod.yaml`):** add `web-tools` (`external: true`) to `server` networks only (not `browser`, `workspace`, `runtime`, `postgres`, or `cloudflared`).
- **One-time host config (`/mnt/spool/apps/data/nod/server/pi/web-search.json`, owned `1000:1000 0600`):** merge these keys into the existing JSON:
  ```json
  {
    "searxngBaseUrl": "http://searxng:8080",
    "firecrawlBaseUrl": "http://crw:3000/firecrawl",
    "firecrawlFreshScrape": true,
    "ssrf": {
      "allowRanges": [
        "172.31.255.200/32",
        "172.31.255.201/32"
      ]
    }
  }
  ```
  Nod's `configureWebAccess` merges `{ ...saved, ...webAccess }` on startup, overwriting only its seven fixed runtime flags and preserving all keys above.
- **Runtime behavior:** in default `auto` mode, `web_search` tries SearXNG first and falls back to Exa/OpenAI; `fetch_content` tries direct HTTP first and retries `crw` when a page is blocked or unreadable.

## 6. Host state & secrets

Nothing secret lives in git or Portainer environment variables. Both files live under `/mnt/spool/apps/config/` and are backed up with the config dataset:

| Path on silverstone | Owner / mode | Contents |
|---|---|---|
| `/mnt/spool/apps/config/searxng/env` | `1000:977` `0640` | `SEARXNG_SECRET=<openssl rand -hex 32>` |
| `/mnt/spool/apps/config/crw/env` | `1000:568` `0640` | `CRW_EXTRACTION__LLM__API_KEY=<dedicated codex-lb key with token limit>` |

Ownership follows the `stacks/nod.yaml` convention: uid `1000` (host admin) edits without sudo, and the container reads through its GID (`977` for SearXNG, `568` for crw).

## 7. Cutover & rollout

Split into **two PRs** so Portainer's GitOps auto-redeploy on `hermes` and `nod` never races the creation of `web-tools`.

1. **Pre-deploy on silverstone:**
   - Verify `172.31.255.192/27` does not overlap any existing Docker network or host route.
   - Check free host RAM (silverstone has 62 GB; verify headroom for ~5 GB peak across crw + browsers).
   - Create `/mnt/spool/apps/config/searxng/env` and `/mnt/spool/apps/config/crw/env`.
   - In codex-lb's dashboard, issue a dedicated API key for `crw` with a token limit and pick the fast model ID from `GET http://codex-lb:2455/v1/models`.
2. **PR 1 (services):** `stacks/searxng.yaml`, `stacks/crw.yaml`, `renovate.json` (crw group rule), and this spec.
   - Merge PR 1.
   - Create Portainer Git stack `searxng` first (creates `web-tools`), wait for healthy, verify SearXNG (§8).
   - Create Portainer Git stack `crw`, wait for all three services healthy, verify crw endpoints, LLM summary path, and SSRF blocks (§8).
3. **PR 2 (clients):** `stacks/hermes-gateway/Dockerfile`, `.github/workflows/hermes-gateway-image.yml`, `renovate.json` (`firecrawl-py` managers + `hermes` group), `stacks/hermes.yaml`, `stacks/nod.yaml`.
   - Merge PR 2. Wait for `hermes-gateway image` workflow on `master` to finish pushing the new tag to GHCR (Portainer auto-redeploy triggers ~15 s after merge and will miss the tag if it pulls before CI finishes; pull and redeploy `hermes` manually once pushed).
   - Redeploy `nod`.
   - Apply the one-time Hermes `hermes config set` commands and Nod `web-search.json` update, then run client verification (§8).

## 8. Verification

1. **Static validation:** `./scripts/validate-stack.sh` passes for `searxng`, `crw`, `hermes`, and `nod`.
2. **Network & isolation:**
   - `docker network inspect web-tools` confirms `Internal: true`, `EnableIPv6: false`, subnet `172.31.255.192/27`, `searxng` at `172.31.255.200`, `crw` at `172.31.255.201`.
   - `crw-lightpanda` and `crw-chrome` belong to `crw-browsers` only; neither `searxng` nor `crw` publishes any host port.
3. **SearXNG:** from `crw` (or a throwaway container on `web-tools`), `GET http://searxng:8080/healthz` returns `200`, and `GET http://searxng:8080/search?q=docker&format=json` returns JSON results (not `403`).
4. **crw API, renderers, and LLM:**
   - `GET http://crw:3000/health` returns `200`.
   - `POST http://crw:3000/firecrawl/v2/scrape` (Nod's path) and `POST http://crw:3000/v2/scrape` (Hermes' deprecated root alias) both return markdown on a static page and a JS-rendered SPA.
   - `POST http://crw:3000/firecrawl/v2/search` returns results via SearXNG.
   - `POST http://crw:3000/firecrawl/v2/scrape` with `formats: ["summary"]` succeeds via `codex-lb` and records token usage under crw's codex-lb key.
5. **SSRF blocks:**
   - `crw` rejects scrape requests targeting `http://127.0.0.1:3000/health`, `http://172.31.255.200:8080/`, `http://searxng:8080/`, and `http://codex-lb:2455/health/ready`.
6. **Clients end to end:**
   - **Hermes:** `web_search` hits `searxng` (visible in SearXNG logs) and `web_extract` hits `crw` `/v2/scrape` (visible in crw logs).
   - **Nod:** `web_search` hits `searxng`, `fetch_content` fallback hits `crw` `/firecrawl/v2/scrape`, and `fetch_content` targeting a private IP outside `.200`/`.201` (e.g. `http://codex-lb:2455/health/ready`) is rejected by `pi-web-access`.

## 9. Rollback

- **Clients first (immediate):** remove `web.search_backend` / `web.extract_backend` in Hermes (returns to keyless ring) and delete the four added keys from Nod's `web-search.json` (returns to Exa/OpenAI).
- **Revert PR 2:** detaches `hermes` and `nod` from `web-tools` and reverts the gateway image tag.
- **Remove services:** remove stack `crw`, then stack `searxng` in Portainer (both are stateless), revoke crw's codex-lb key, and delete `/mnt/spool/apps/config/{searxng,crw}`.

## 10. Risks & mitigations

| Risk | Mitigation |
|---|---|
| `crw` pre-1.0 breaking changes | Pinned image tag; Renovate `crw` group has `automerge: false`; switching to upstream Firecrawl is one URL change per client |
| `crw` drops deprecated root `/v2/*` alias | Smoke test covers `/v2/scrape` on every crw bump; Hermes falls back to keyless ring if crw fails |
| Search engines CAPTCHA / rate-limit SearXNG on the home IP | Hosted fallbacks stay enabled in both Hermes and Nod; SearXNG engines can be tuned later |
| Chrome websockets / workers reach LAN targets | Accepted gap; Chrome is isolated from `web-tools` and `shared-services`; egress-firewall sidecar tracked in §11 |
| Memory spike across crw (`2g`) + Lightpanda (`1g`) + Chrome (`2g`) | Hard `mem_limit`/`memswap_limit` caps on every container; Chrome context pool capped at 4 |
| Portainer redeploys `hermes` before CI pushes the new gateway image on PR 2 | Same behavior as `codex-lb`/`nod`; pull fails cleanly leaving the old container running, then redeploy manually once CI pushes |
| Removing `searxng` stack while clients remain on `web-tools` | Docker refuses to delete an in-use network; detach dependents first or transfer `web-tools` ownership to `stacks/crw.yaml` |

## 11. Follow-ups (out of scope)

- **Chrome egress firewall:** put an iptables firewall sidecar (same pattern as Nod's `workspace-network`) in front of `crw-chrome` (and optionally `crw-lightpanda`) blocking RFC-1918, link-local, CGNAT, and private IPv6 so websockets and web workers cannot reach the LAN.
- **Move Hermes off `/v2/*` alias:** if `firecrawl-py` or Hermes gains base-path support, switch `FIRECRAWL_API_URL` to `http://crw:3000/firecrawl`.
- **SearXNG engine tuning:** disable engines that aggressively CAPTCHA residential IPs if real usage shows noisy failures.
- **Human browser UI for SearXNG:** out of scope; would require Cloudflare Tunnel + Access, Valkey, and `server.limiter: true`.

## 12. As-built (2026-12-17)

Deployed via [#288](https://github.com/salekseev/stacks/pull/288) (services), [#321](https://github.com/salekseev/stacks/pull/321) (healthcheck & SearXNG engines), and [#322](https://github.com/salekseev/stacks/pull/322) (Hermes & Nod wiring).

### Deployed versions & health (silverstone)

| Container | Deployed image | Status | `web-tools` IP |
|---|---|---|---|
| `searxng` | `searxng/searxng:latest@sha256:dd79ab04f65f3a68b5fcf5530b6fb51958b2e1e965c9e771318571e600fcd5f2` (`2026.12.16-8394d4f5b`) | healthy | `172.31.255.200` |
| `crw` | `ghcr.io/fastcrw/crw:0.57.0` | healthy | `172.31.255.201` |
| `crw-lightpanda` | `lightpanda/browser:1.0.9@sha256:fcb78f955450b80cf8cdf4fbf8687bfebd8fcc4ace6b887805b1fdd0502e1b3d` | healthy | `crw-browsers` only |
| `crw-chrome` | `chromedp/headless-shell:latest@sha256:4e0b5aa7371da0f37d5aec4287254ee074753ad220a25206332a11459ae2e0b0` | healthy | `crw-browsers` only |
| `hermes-gateway` | `ghcr.io/salekseev/hermes-gateway:v1.0.6-op2.43.0-hs1.3.2-fc4.53.2` | healthy | `172.31.255.210` |
| `nod-server` | `ghcr.io/salekseev/nod-server:0.11.1` | healthy | `172.31.255.209` |

- **Network:** `docker network inspect web-tools` confirmed `internal=true`, `v6=false`, `172.31.255.192/27` (`ip_range: 172.31.255.208/28`). Zero published host ports on `searxng` or `crw`.
- **Host datasets & secrets:** ZFS datasets `spool/apps/config/searxng` and `spool/apps/config/crw` (`share_type: APPS`, `atime: OFF`); `/mnt/spool/apps/config/searxng/env` (`1000:977`, `SEARXNG_SECRET`) and `/mnt/spool/apps/config/crw/env` (`1000:568`, `CRW_EXTRACTION__LLM__API_KEY`).
- **Model:** `gpt-6-luna` selected from `codex-lb /v1/models` (`["gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.2-sol"]`).
- **Host RAM after deploy:** 62 GiB total, 6.8 GiB available (all four new containers running and healthy).

### Deviations from the original spec

1. **No `read_only: true` on `searxng` and `crw`:** Docker Compose v2.33+ (silverstone runs v2.40.3) rejects inline `configs: content:` on read-only services. Both keep non-root users (`977:977` and `568:568`), `cap_drop: [ALL]`, `no-new-privileges:true`, and `tmpfs` scratch mounts. Both secret-sourcing entrypoints include fail-fast `${VAR:?...}` guards.
2. **Browser hardening & `HTTP/1.1` healthchecks ([#288](https://github.com/salekseev/stacks/pull/288), [#321](https://github.com/salekseev/stacks/pull/321)):** Added `cap_drop: [ALL]`, `no-new-privileges:true`, and `pids_limit` (`512` on `lightpanda`, `1024` on `chrome`) plus `init: true` on `chrome`; dropped `RUST_LOG: info` so `crw-server` keeps its quieter `info,html5ever=error` default. Chromium's DevTools HTTP server rejects `HTTP/1.0`, so `chrome` (and `crw`) healthchecks use `HTTP/1.1` with `Connection: close` and `head -n 1` against `/json/version` and `/health`.
3. **SearXNG `contact_url` and Tor engines ([#321](https://github.com/salekseev/stacks/pull/321)):** Set `general.contact_url: "https://alekseev.us"` so `wikipedia`, `wikidata`, and `openstreetmap` register cleanly (they require a contact URL in User-Agent). Disabled `ahmia` and `torch` in `engines:` (SearXNG still logs module-load errors for disabled `.onion` engines unless removed via `use_default_settings.engines.remove` or given a Tor proxy).
4. **Nod `firecrawlBaseUrl` uses crw's `web-tools` static IP (`http://172.31.255.201:3000/firecrawl`):** Because both `nod-server` and `crw` also join `shared-services` (which has IPv6 enabled), resolving the hostname `crw` from `nod-server` returned `fdd0:0:0:a::9`, which `pi-web-access`'s SSRF guard blocked as outside `["172.31.255.200/32", "172.31.255.201/32"]`. Pointing `firecrawlBaseUrl` at `http://172.31.255.201:3000/firecrawl` keeps traffic on `web-tools` and passes the `/32` allowlist cleanly (`searxng` is not on `shared-services`, so `http://searxng:8080` resolves strictly to `172.31.255.200`).
5. **Renovate hardening ([#322](https://github.com/salekseev/stacks/pull/322)):** Converted all four `stacks/hermes.yaml` `hermes-gateway` customManagers to disjoint `matchStringsStrategy: "recursive"` matchers (preventing multi-segment drop collisions in grouped `hermes` PRs) and added `minimumReleaseAge: "3 days"` for `matchDatasources: ["pypi"]` to match `uv`'s cooldown in the Hermes base image.
6. **Hermes `firecrawl-py` needs no dummy API key:** Confirmed `firecrawl-py==4.53.2` works with `FIRECRAWL_API_URL=http://crw:3000` and `FIRECRAWL_API_KEY` omitted. Note: Hermes' secondary profile `jawa` (`/opt/data/profiles/jawa`) also inherits `SEARXNG_URL`/`FIRECRAWL_API_URL` from container env; its `config.yaml` has no explicit `web:` block yet, so it auto-detects `firecrawl` (`crw:3000`) for both search and extract unless configured separately.

### Verification results

- **SearXNG:** `GET /healthz` → `200`; `GET /search?q=docker+compose&format=json` returned JSON results.
- **crw:** `GET /health` → `ok`; `POST /firecrawl/v2/scrape` and `POST /v2/scrape` returned markdown on `example.com`; JS-rendered SPA (`quotes.toscrape.com/js/`) rendered via Lightpanda → Chrome CDP escalation; `POST /firecrawl/v2/search` returned SearXNG results; `formats: ["summary"]` succeeded via `codex-lb` (`gpt-6-luna`, 504 tokens).
- **crw SSRF blocks:** `127.0.0.1:3000/health`, `172.31.255.200:8080/`, `searxng:8080/`, and `codex-lb:2455/health/ready` (`fdd0:0:0:a::2`) all rejected with `HTTP 400 invalid_request`.
- **Hermes:** `hermes config set` applied `web.search_backend: searxng` and `web.extract_backend: firecrawl`; live `SearXNGWebSearchProvider` returned 3 results from SearXNG; live `_scrape_one` via `firecrawl-py` hit `crw` `POST /v2/scrape` (`200`) on both `example.com` (976 chars) and `quotes.toscrape.com/js/` (1526 chars, rendered quotes).
- **Nod:** `web-search.json` persisted across `nod-server` restart; live `pi-web-access` `web_search` used `provider: searxng`; `fetch_content` hit `crw` `POST /firecrawl/v2/scrape` (`200`) and rendered `quotes.toscrape.com/js/`; `fetch_content` blocked both `http://codex-lb:2455/health/ready` (`fdd0:0:0:a::2`) and `http://172.31.255.193/`.
