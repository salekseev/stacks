# Self-hosted Web Search & Extraction (SearXNG + crw) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy stateless self-hosted SearXNG and crw (with Lightpanda + Chrome) stacks on silverstone over a new Compose-owned internal IPv4 network (`web-tools`), and wire both Hermes (`stacks/hermes.yaml`) and Nod (`stacks/nod.yaml`) to use them with hosted fallbacks intact.

**Architecture:** Two new stacks (`stacks/searxng.yaml` and `stacks/crw.yaml`) share a fixed-subnet IPv4-only internal network (`web-tools`, `172.31.255.192/27`) owned by `searxng.yaml` and joined as `external: true` by `crw`, `hermes-gateway`, and `nod-server`. `crw` joins `shared-services` for `codex-lb:2455/v1` (with `llm_fallback` off) and keeps its browser containers (`crw-lightpanda`, `crw-chrome`) isolated on `crw-browsers`; rollout is split across two PRs so `web-tools` exists before Portainer redeploys `hermes` and `nod`.

**Tech Stack:** Docker Compose (compose-spec), Portainer GitOps stacks on TrueNAS SCALE (`silverstone.local`), SearXNG (`searxng/searxng:latest`), `ghcr.io/fastcrw/crw:0.55.0`, `lightpanda/browser:1.0.4`, `chromedp/headless-shell:latest`, GitHub Actions (`hermes-gateway-image.yml`), Renovate.

**Spec:** `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md`. Section numbers (§) below refer to it.

## Global Constraints

- **No published host ports, no public tunnel:** neither `searxng` nor `crw` exposes host ports or cloudflared ingress.
- **Stateless services:** zero `/mnt/spool/apps/data/` datasets for `searxng` or `crw`; only two secret env files under `/mnt/spool/apps/config/{searxng,crw}/env`, never in git or Portainer env.
- **Network ownership & addressing:** `stacks/searxng.yaml` owns `web-tools` (`name: web-tools`, `internal: true`, `enable_ipv6: false`, `subnet: 172.31.255.192/27`, `ip_range: 172.31.255.208/28`). Static IPs: `searxng` = `172.31.255.200`, `crw` = `172.31.255.201`. `crw`, `hermes`, and `nod` join `web-tools` with `external: true`.
- **Browser isolation:** `crw-lightpanda` and `crw-chrome` join `crw-browsers` ONLY (never `web-tools` or `shared-services`).
- **crw LLM policy:** `provider = "openai-compatible"`, `base_url = "http://codex-lb:2455/v1"`, `model = "gpt-6-luna"`, dedicated token-capped codex-lb key in `CRW_EXTRACTION__LLM__API_KEY`, `[extraction.llm_fallback] enable = false`.
- **Hosted fallbacks preserved:** Hermes keeps `web.keyless_fallback` at default `true`; Nod keeps default `auto` mode (SearXNG → Exa/OpenAI; direct HTTP → crw).
- **Hermes sealed venv:** `stacks/hermes-gateway/Dockerfile` must bake `firecrawl-py==4.53.2` (uploaded 2026-10-19, passes uv's 3-day cooldown) and `.github/workflows/hermes-gateway-image.yml` tag contract extends to `<hermes>-op<op>-hs<hs>-fc<fc>`.
- **Renovate review gates:** `ghcr.io/fastcrw/crw`, `lightpanda/browser`, and `chromedp/headless-shell` grouped under `"crw"` with `automerge: false`; `firecrawl-py` added to `"hermes"` group (`matchDatasources: ["docker", "pypi"]`, `automerge: false`).
- **Secrets hygiene:** never print `.env` / secret file contents or API keys into the transcript; verify by key names, modes, or SHA-256 hashes only.
- **Two-PR rollout:** PR 1 (`feat/web-tools-searxng-crw`) ships `searxng` + `crw` + crw Renovate rule; PR 2 (`feat/web-tools-clients`, branched from merged `master`) ships `hermes-gateway` image + `hermes.yaml` + `nod.yaml` + `firecrawl-py` Renovate rules.

---

## Environment Notes (Verified 2026-12-10)

- **Host:** `silverstone.local` (TrueNAS SCALE). `ssh silverstone.local` with passwordless `sudo -n` for `docker`, `midclt`, `zfs`, `install`, `chown`, `chmod`.
- **Verified host facts (2026-12-10):**
  - `172.31.255.192/27` is free (existing top subnets are `cliproxyapi_cpa-edge 172.31.255.240/29` and `codex-lb_codex-lb-edge 172.31.255.248/29`; sequential pool stops at `172.16.27.0/24`).
  - RAM: `62Gi` total, `13Gi` available (`10Gi` free + `3.8Gi` buff/cache).
  - `codex-lb` `/v1/models`: `["gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.2-sol"]` → `gpt-6-luna` is the fast/cheap model (matches `duowave` and `hindsight`).
  - Running clients: `hermes-gateway:v1.0.0-op2.43.0-hs1.3.1` (no `web:` section in `/opt/data/config.yaml`), `nod-server:0.10.11` (`pi-web-access` 0.41.0; `web-search.json` has only the 7 Nod-managed keys).
- **Local validation:** workstation has Compose v2/v5 plugin (`docker compose`), not legacy `docker-compose` binary, so validate with `docker compose -f stacks/<name>.yaml config -q` (does not require host secret paths to exist locally).
- **Pinned digests (queried 2026-12-10):**
  - `searxng/searxng:latest@sha256:649ac027b32c7175cd21f7dfb52d2aac208a4366d8fdb5df9861320b8c377581`
  - `ghcr.io/fastcrw/crw:0.55.0`
  - `lightpanda/browser:1.0.4@sha256:a9d899882899802bc3a6b82622a7ca394f8e1b828452869a0965d2e5097e6116`
  - `chromedp/headless-shell:latest@sha256:fe9b51771f64909f53ecc9386f2b459ffc671a829f780d8d55ae2b898ab2291f`
- **`[USER]` steps** require a browser UI (codex-lb dashboard, Portainer stack creation/redeploy, GitHub PR merge) or pasting a secret interactively in the user's shell.
- **Verification logs:** store non-secret verification outputs in `/tmp/web-tools-verify/` (created locally) for Task 11's as-built section.

## File Structure

| PR | Path | Action | Responsibility |
|---|---|---|---|
| PR 1 | `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md` | Exists (`471fb41`) | Design specification |
| PR 1 | `docs/superpowers/plans/2026-12-09-web-tools-searxng-crw.md` | Create | This implementation plan |
| PR 1 | `stacks/searxng.yaml` | Create | SearXNG service, inline `settings.yml`, `searxng_env` secret, owns `web-tools` network |
| PR 1 | `stacks/crw.yaml` | Create | `crw` + `lightpanda` + `chrome`, inline `config.toml`, `crw_env` secret, `crw-browsers` network |
| PR 1 | `renovate.json` | Modify | Add `crw` group (`automerge: false`) in PR 1; add `firecrawl-py` managers + `hermes` group update in PR 2 |
| PR 2 | `stacks/hermes-gateway/Dockerfile` | Modify | Bake `firecrawl-py==4.53.2` alongside `hindsight-client==1.3.1` |
| PR 2 | `.github/workflows/hermes-gateway-image.yml` | Modify | Extend tag contract to `-op<op>-hs<hs>-fc<fc>` and verify `from firecrawl import Firecrawl` |
| PR 2 | `stacks/hermes.yaml` | Modify | Bump gateway tag, join `web-tools`, set `SEARXNG_URL` & `FIRECRAWL_API_URL`, document setup in header |
| PR 2 | `stacks/nod.yaml` | Modify | Join `web-tools` on `server` only, document web-search wiring in header |
| Docs PR | `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md` | Modify (Task 11) | Record as-built details and verification evidence |

Host-only paths (never in git):

| Path on silverstone | Owner / mode | Holds |
|---|---|---|
| `/mnt/spool/apps/config/searxng/env` | `1000:977` `0640` | `SEARXNG_SECRET=<64-hex>` |
| `/mnt/spool/apps/config/crw/env` | `1000:568` `0640` | `CRW_EXTRACTION__LLM__API_KEY=<codex-lb key>` |
| `/mnt/spool/apps/data/nod/server/pi/web-search.json` | `1000:1000` `0600` | Nod `pi-web-access` config (`searxngBaseUrl`, `firecrawlBaseUrl`, `firecrawlFreshScrape`, `ssrf.allowRanges`) |

---

## Part A — Host Preparation & PR 1 (Services: `searxng` + `crw`)

Work in `/home/salekseev/src/github.com/salekseev/stacks` on branch `feat/web-tools-searxng-crw`.

### Task 1: Create ZFS config datasets and secret env files on silverstone (§6, §7.1)

**Files:** host only (`/mnt/spool/apps/config/searxng/env`, `/mnt/spool/apps/config/crw/env`).

**Interfaces:**
- Produces: `/mnt/spool/apps/config/searxng/env` (`SEARXNG_SECRET`) consumed by Task 2 (`stacks/searxng.yaml`); `/mnt/spool/apps/config/crw/env` (`CRW_EXTRACTION__LLM__API_KEY`) consumed by Task 3 (`stacks/crw.yaml`).

- [ ] **Step 1: Create both ZFS config datasets via TrueNAS middleware**

```bash
mkdir -p /tmp/web-tools-verify
ssh silverstone.local 'set -e
for ds in spool/apps/config/searxng spool/apps/config/crw; do
  sudo -n midclt call pool.dataset.create "{\"name\": \"$ds\", \"share_type\": \"APPS\", \"atime\": \"OFF\"}" >/dev/null
done
zfs list -H -o name,mountpoint,atime spool/apps/config/searxng spool/apps/config/crw'
```
Expected: two lines mounted at `/mnt/spool/apps/config/searxng` and `/mnt/spool/apps/config/crw` with atime `off`.

- [ ] **Step 2: Set directory ownership and generate SearXNG's `SEARXNG_SECRET` on silverstone**

```bash
ssh silverstone.local 'set -e; umask 077
sudo -n chown 1000:977 /mnt/spool/apps/config/searxng && sudo -n chmod 0750 /mnt/spool/apps/config/searxng
sudo -n chown 1000:568 /mnt/spool/apps/config/crw && sudo -n chmod 0750 /mnt/spool/apps/config/crw
SECRET=$(openssl rand -hex 32)
printf "SEARXNG_SECRET=%s\n" "$SECRET" | sudo -n tee /mnt/spool/apps/config/searxng/env >/dev/null
unset SECRET
sudo -n chown 1000:977 /mnt/spool/apps/config/searxng/env
sudo -n chmod 0640 /mnt/spool/apps/config/searxng/env
sudo -n ls -ln /mnt/spool/apps/config/searxng/env
sudo -n sed "s/=.*//" /mnt/spool/apps/config/searxng/env'
```
Expected: `-rw-r----- 1 1000 977 ... /mnt/spool/apps/config/searxng/env` and key name `SEARXNG_SECRET`.

- [ ] **Step 3 `[USER]`: Issue a dedicated token-capped codex-lb API key for `crw`**

In `https://codex-lb.alekseev.us` → API Keys → Create key named `crw`, set a token limit (same pattern as Nod's key), and copy the generated key once. Store it in 1Password as `codex-lb crw API key`.

- [ ] **Step 4 `[USER]`: Write `/mnt/spool/apps/config/crw/env` from your shell (piped over stdin so the key never appears in chat or process argv)**

```bash
! read -rs -p "codex-lb crw key: " K; echo; printf 'CRW_EXTRACTION__LLM__API_KEY=%s\n' "$K" | ssh silverstone.local 'set -e; umask 077; sudo -n tee /mnt/spool/apps/config/crw/env >/dev/null; sudo -n chown 1000:568 /mnt/spool/apps/config/crw/env; sudo -n chmod 0640 /mnt/spool/apps/config/crw/env'; unset K
```

- [ ] **Step 5: Verify `/mnt/spool/apps/config/crw/env` ownership, mode, and key name without printing the value**

```bash
ssh silverstone.local 'sudo -n ls -ln /mnt/spool/apps/config/crw/env && sudo -n sed "s/=.*//" /mnt/spool/apps/config/crw/env && sudo -n awk -F= "length(\$2) > 10 {print \"value_nonempty=true\"}" /mnt/spool/apps/config/crw/env'
```
Expected: `-rw-r----- 1 1000 568 ... /mnt/spool/apps/config/crw/env`, `CRW_EXTRACTION__LLM__API_KEY`, and `value_nonempty=true`.

---

### Task 2: Create and validate `stacks/searxng.yaml` (§3.2, §4.1)

**Files:**
- Create: `stacks/searxng.yaml`

**Interfaces:**
- Consumes: `/mnt/spool/apps/config/searxng/env` (`SEARXNG_SECRET`) from Task 1.
- Produces: Compose-owned `web-tools` network (`172.31.255.192/27`, `internal: true`, `enable_ipv6: false`) and service `searxng` at `172.31.255.200:8080` consumed by Tasks 3, 6, 8, 10.

- [ ] **Step 1: Write `stacks/searxng.yaml`**

Create `stacks/searxng.yaml` with this exact content:

```yaml
# $schema: https://raw.githubusercontent.com/compose-spec/compose-spec/refs/heads/main/schema/compose-spec.json
#
# Self-hosted SearXNG metasearch engine for internal agents (Hermes, Nod, crw).
# See docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md
#
# Agents only: no host ports, no Cloudflare tunnel, no Valkey, rate limiter off,
# JSON output enabled (`?format=json`).
#
# Network ownership: this stack creates and owns the `web-tools` network
# (internal, IPv4-only, 172.31.255.192/27). Deploy this stack before `crw`,
# `hermes`, and `nod` join `web-tools` as `external: true`. Fixed IPs below the
# dynamic range (`172.31.255.208/28`) let Nod's pi-web-access SSRF allowlist
# name strictly two /32 addresses:
#   172.31.255.200  searxng
#   172.31.255.201  crw
#
# Host state (stateless — no data dataset; only one secret env file):
#   /mnt/spool/apps/config/searxng/env  1000:977 0640 -> SEARXNG_SECRET

services:

  searxng:
    image: searxng/searxng:latest@sha256:649ac027b32c7175cd21f7dfb52d2aac208a4366d8fdb5df9861320b8c377581
    container_name: searxng
    hostname: searxng
    user: "977:977"
    # env_file: is resolved at compose-parse time, which fails inside Portainer.
    # A Docker secret defers the path to the daemon (same as nod, cliproxyapi).
    # SearXNG reads SEARXNG_SECRET to override server.secret_key.
    entrypoint:
      - sh
      - -c
      - 'set -a; . /run/secrets/searxng_env; set +a; : "$${SEARXNG_SECRET:?SEARXNG_SECRET not set}"; exec /usr/local/searxng/entrypoint.sh'
    secrets:
      - searxng_env
    environment:
      SEARXNG_BASE_URL: http://searxng:8080/
      FORCE_OWNERSHIP: "false"
    configs:
      - source: searxng_settings
        target: /etc/searxng/settings.yml
        uid: "977"
        gid: "977"
        mode: 0440
    expose:
      - "8080"
    # No read_only: true — Docker Compose v2.33+ rejects inline configs (content:)
    # on read-only services; UID 977 cannot write to root-owned OS paths.
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    tmpfs:
      - /tmp:uid=977,gid=977,mode=1777,size=64m
      - /var/cache/searxng:uid=977,gid=977,mode=0755,size=128m
    mem_limit: 512m
    memswap_limit: 512m
    pids_limit: 256
    healthcheck:
      test: ["CMD", "wget", "-q", "--spider", "http://127.0.0.1:8080/healthz"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 15s
    restart: unless-stopped
    networks:
      web-tools:
        ipv4_address: 172.31.255.200
      searxng-egress: {}

configs:
  searxng_settings:
    content: |
      use_default_settings: true

      general:
        instance_name: "searxng"
        privacypolicy_url: false
        contact_url: false
        donation_url: false

      search:
        safe_search: 0
        autocomplete: ""
        default_lang: "auto"
        formats:
          - html
          - json

      server:
        limiter: false
        public_instance: false
        image_proxy: false
        method: "GET"

secrets:
  searxng_env:
    file: /mnt/spool/apps/config/searxng/env

networks:
  # Shared with crw, hermes-gateway, and nod-server (those declare external: true).
  # Internal + IPv4-only: silverstone's daemon enables IPv6 on new bridges by
  # default, which would hand out dynamic IPv6 addresses outside Nod's /32
  # ssrf.allowRanges. Sits below cpa-edge (172.31.255.240/29) and codex-lb-edge
  # (172.31.255.248/29) at the top of the 172.16.0.0/12 daemon pool.
  web-tools:
    name: web-tools
    internal: true
    enable_ipv6: false
    ipam:
      config:
        - subnet: 172.31.255.192/27
          ip_range: 172.31.255.208/28
  # Outbound internet access for querying upstream search engines.
  searxng-egress: {}
```

- [ ] **Step 2: Validate Compose syntax and inspect rendered security/network properties**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
docker compose -f stacks/searxng.yaml config -q && echo "valid"
docker compose -f stacks/searxng.yaml config --format json | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
svc = cfg["services"]["searxng"]
assert "ports" not in svc, "must not publish host ports"
assert svc["user"] == "977:977"
assert "read_only" not in svc, "read_only conflicts with inline configs in Compose v2.33+"
assert svc["cap_drop"] == ["ALL"]
assert svc["networks"]["web-tools"]["ipv4_address"] == "172.31.255.200"
net = cfg["networks"]["web-tools"]
assert net["name"] == "web-tools"
assert net["internal"] is True
assert net["enable_ipv6"] is False
assert net["ipam"]["config"][0]["subnet"] == "172.31.255.192/27"
assert net["ipam"]["config"][0]["ip_range"] == "172.31.255.208/28"
print("searxng assertions passed")
'
```
Expected: `valid`, then `searxng assertions passed`.

- [ ] **Step 3: Commit**

```bash
git add stacks/searxng.yaml
git commit -m "feat(searxng): add self-hosted SearXNG stack owning web-tools network"
```

---

### Task 3: Create and validate `stacks/crw.yaml` (§3.3, §4.2)

**Files:**
- Create: `stacks/crw.yaml`

**Interfaces:**
- Consumes: `web-tools` network + `searxng:8080` from Task 2; `shared-services` (`codex-lb:2455/v1`); `/mnt/spool/apps/config/crw/env` (`CRW_EXTRACTION__LLM__API_KEY`) from Task 1.
- Produces: `crw` service at `172.31.255.201:3000` (`/firecrawl/v2/*` for Nod, `/v2/*` for Hermes, `/health` for probes), consumed by Tasks 6, 8, 10.

- [ ] **Step 1: Write `stacks/crw.yaml`**

Create `stacks/crw.yaml` with this exact content:

```yaml
# $schema: https://raw.githubusercontent.com/compose-spec/compose-spec/refs/heads/main/schema/compose-spec.json
#
# Self-hosted web scraper & Firecrawl-v2-compatible API (fastcrw/crw) with
# Lightpanda (primary JS renderer) and headless Chrome (SPA fallback).
# See docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md
#
# Consumers on `web-tools` (owned by stacks/searxng.yaml):
#   - Nod (pi-web-access): http://crw:3000/firecrawl -> /firecrawl/v2/*
#   - Hermes (firecrawl-py): http://crw:3000         -> /v2/* (deprecated alias; smoke-tested)
#
# LLM: [extraction.llm] calls codex-lb (http://codex-lb:2455/v1, gpt-6-luna)
# over shared-services using a dedicated token-capped key. llm_fallback is OFF,
# so the model runs only on explicit summary / structured-JSON / search-answer
# requests (neither Hermes nor Nod triggers it on plain search/scrape).
#
# Isolation: only `crw` joins `web-tools` and `shared-services`. Both browser
# containers sit on `crw-browsers` only. Lightpanda blocks private CIDRs at the
# socket layer; crw checks resolved IPs on HTTP fetches and intercepts Chrome CDP
# subresource requests (known accepted gap: Chrome websockets/web workers can
# still reach LAN targets — follow-up egress firewall sidecar in spec §11).
#
# Host state (stateless — no data dataset; only one secret env file):
#   /mnt/spool/apps/config/crw/env  1000:568 0640 -> CRW_EXTRACTION__LLM__API_KEY

services:

  crw:
    image: ghcr.io/fastcrw/crw:0.55.0
    container_name: crw
    hostname: crw
    user: "568:568"
    # env_file: fails inside Portainer; defer secret path to Docker daemon.
    entrypoint:
      - sh
      - -c
      - 'set -a; . /run/secrets/crw_env; set +a; : "$${CRW_EXTRACTION__LLM__API_KEY:?CRW_EXTRACTION__LLM__API_KEY not set}"; exec crw-server'
    secrets:
      - crw_env
    environment:
      CRW_CONFIG: /etc/crw/config
    configs:
      - source: crw_config
        target: /etc/crw/config.toml
        uid: "568"
        gid: "568"
        mode: 0440
    expose:
      - "3000"
    depends_on:
      lightpanda:
        condition: service_healthy
      chrome:
        condition: service_healthy
    # No read_only: true — Docker Compose v2.33+ rejects inline configs (content:)
    # on read-only services; UID 568 cannot write to root-owned app/OS paths.
    tmpfs:
      - /tmp:uid=568,gid=568,mode=1777,size=256m
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    mem_limit: 2g
    memswap_limit: 2g
    pids_limit: 512
    healthcheck:
      # Debian bookworm-slim image without curl/wget: probe /health via bash /dev/tcp.
      test: ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/3000 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n 1 <&3 | grep -q ' 200 '"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s
    restart: unless-stopped
    networks:
      web-tools:
        ipv4_address: 172.31.255.201
      shared-services: {}
      crw-browsers: {}

  lightpanda:
    image: lightpanda/browser:1.0.4@sha256:a9d899882899802bc3a6b82622a7ca394f8e1b828452869a0965d2e5097e6116
    container_name: crw-lightpanda
    hostname: crw-lightpanda
    environment:
      LIGHTPANDA_DISABLE_TELEMETRY: "true"
    command:
      - "/bin/lightpanda"
      - "serve"
      - "--host"
      - "0.0.0.0"
      - "--port"
      - "9222"
      - "--log-level"
      - "info"
      - "--block-private-networks"
      - "--block-cidrs"
      - "0.0.0.0/8,10.0.0.0/8,127.0.0.0/8,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,224.0.0.0/4,240.0.0.0/4,192.0.0.0/24,192.0.2.0/24,198.18.0.0/15,198.51.100.0/24,203.0.113.0/24,fc00::/7,fe80::/10,fec0::/10,ff00::/8,::/96,64:ff9b:1::/48,2002::/16"
      - "--advertise-host"
      - "crw-lightpanda"
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    mem_limit: 1g
    memswap_limit: 1g
    pids_limit: 512
    healthcheck:
      test: ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/9222"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 5s
    restart: unless-stopped
    networks:
      - crw-browsers

  chrome:
    image: chromedp/headless-shell:latest@sha256:fe9b51771f64909f53ecc9386f2b459ffc671a829f780d8d55ae2b898ab2291f
    container_name: crw-chrome
    hostname: crw-chrome
    init: true
    shm_size: "2g"
    command:
      - "--remote-allow-origins=*"
      - "--ignore-certificate-errors"
      - "--disable-http2"
      - "--disable-blink-features=AutomationControlled"
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    mem_limit: 2g
    memswap_limit: 2g
    pids_limit: 1024
    healthcheck:
      test: ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/9222 && printf 'GET /json/version HTTP/1.0\\r\\nHost: 127.0.0.1:9222\\r\\n\\r\\n' >&3 && head -n 1 <&3 | grep -q ' 200 '"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 10s
    restart: unless-stopped
    networks:
      - crw-browsers

configs:
  crw_config:
    content: |
      # Layered on top of baked /app/config.default.toml; CRW_* env vars win.
      # Renderer failover order: HTTP -> Lightpanda -> Chrome.

      [request]
      deadline_ms_default = 15000
      auto_extend_deadline_for_ladder = true

      [server]
      rate_limit_rps = 0

      [renderer]
      http_timeout_ms = 4000
      lightpanda_timeout_ms = 4000
      chrome_timeout_ms = 30000
      chrome_intercept_resources = true
      chrome_nav_budget_ms = 12000
      chrome_challenge_max_retries = 1
      chrome_backend = "vanilla"
      chrome_context_pool_enabled = true

      [renderer.lightpanda]
      ws_url = "ws://crw-lightpanda:9222/"

      [renderer.chrome]
      ws_url = "ws://crw-chrome:9222/"

      # Sized for Chrome's 2 GB cap and two single-user agents (upstream's 8 needs 3 GB).
      [renderer.chrome_pool]
      size = 4
      reserved_interactive_renders = 1

      [search]
      searxng_url = "http://searxng:8080"
      query_expand = true
      query_expand_variants = 3
      answer_calibrated = true

      [map.url_filter]
      strip_tracking_params = true
      drop_action_urls = true
      gov_tld_drop_actions = false

      [document]
      enabled = true
      max_pages = 0
      attempt_scanned = false
      max_upload_bytes = 52428800
      upload_concurrency = 2
      max_concurrent_parses = 2
      parse_timeout_ms = 30000
      max_decompressed_bytes = 104857600
      sandbox = true
      sandbox_memory_bytes = 536870912

      [extraction.llm]
      provider = "openai-compatible"
      base_url = "http://codex-lb:2455/v1"
      model = "gpt-6-luna"
      max_tokens = 4096
      max_concurrency = 4
      timeout_ms = 60000

      [extraction.llm_fallback]
      enable = false

secrets:
  crw_env:
    file: /mnt/spool/apps/config/crw/env

networks:
  # Owned by stacks/searxng.yaml (172.31.255.192/27, internal, IPv4-only).
  web-tools:
    external: true
  # Created out-of-band on the host: `docker network create shared-services`.
  # Only `crw` joins it, to reach codex-lb:2455/v1.
  shared-services:
    external: true
  # crw <-> Lightpanda / Chrome, plus internet egress for browsers.
  crw-browsers: {}
```

- [ ] **Step 2: Validate Compose syntax, inline TOML syntax, and network isolation**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
docker compose -f stacks/crw.yaml config -q && echo "valid"
docker compose -f stacks/crw.yaml config --format json | python3 -c '
import json, sys, tomllib
cfg = json.load(sys.stdin)
for name, svc in cfg["services"].items():
    assert "ports" not in svc, f"{name} must not publish host ports"
assert "read_only" not in cfg["services"]["crw"], "read_only conflicts with inline configs in Compose v2.33+"
assert "RUST_LOG" not in (cfg["services"]["crw"].get("environment") or {})
assert cfg["services"]["lightpanda"]["cap_drop"] == ["ALL"]
assert cfg["services"]["lightpanda"]["security_opt"] == ["no-new-privileges:true"]
assert cfg["services"]["lightpanda"]["pids_limit"] == 512
assert cfg["services"]["chrome"]["init"] is True
assert cfg["services"]["chrome"]["cap_drop"] == ["ALL"]
assert cfg["services"]["chrome"]["security_opt"] == ["no-new-privileges:true"]
assert cfg["services"]["chrome"]["pids_limit"] == 1024
assert "/json/version" in cfg["services"]["chrome"]["healthcheck"]["test"][-1]
assert sorted(cfg["services"]["crw"]["networks"]) == ["crw-browsers", "shared-services", "web-tools"]
assert cfg["services"]["crw"]["networks"]["web-tools"]["ipv4_address"] == "172.31.255.201"
assert sorted(cfg["services"]["lightpanda"]["networks"]) == ["crw-browsers"]
assert sorted(cfg["services"]["chrome"]["networks"]) == ["crw-browsers"]
assert cfg["networks"]["web-tools"]["external"] is True
assert cfg["networks"]["shared-services"]["external"] is True
toml = tomllib.loads(cfg["configs"]["crw_config"]["content"])
assert toml["search"]["searxng_url"] == "http://searxng:8080"
assert toml["renderer"]["lightpanda"]["ws_url"] == "ws://crw-lightpanda:9222/"
assert toml["renderer"]["chrome"]["ws_url"] == "ws://crw-chrome:9222/"
assert toml["renderer"]["chrome_pool"]["size"] == 4
assert toml["extraction"]["llm"]["base_url"] == "http://codex-lb:2455/v1"
assert toml["extraction"]["llm"]["model"] == "gpt-6-luna"
assert "api_key" not in toml["extraction"]["llm"]
assert toml["extraction"]["llm_fallback"]["enable"] is False
print("crw assertions passed")
'
```
Expected: `valid`, then `crw assertions passed`.

- [ ] **Step 3: Commit**

```bash
git add stacks/crw.yaml
git commit -m "feat(crw): add crw stack with Lightpanda, Chrome, and codex-lb LLM"
```

---

### Task 4: Add Renovate review rule for `crw` (§4.3)

**Files:**
- Modify: `renovate.json:224-236` (end of `packageRules`)

- [ ] **Step 1: Append the `crw` group rule to `packageRules` in `renovate.json`**

Replace the final entry of `packageRules`:

```json
    {
      "description": "The shared GigaAM server is upstream's image (EvilFreelancer/docker-gigaam-server), heard by DuoWave and Hermes (docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §4.4): each new image or digest is one reviewed PR, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker"],
      "matchPackageNames": ["evilfreelancer/gigaam-server"],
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
    {
      "description": "The shared GigaAM server is upstream's image (EvilFreelancer/docker-gigaam-server), heard by DuoWave and Hermes (docs/superpowers/specs/2026-11-28-gigaam-shared-stt-design.md §4.4): each new image or digest is one reviewed PR, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker"],
      "matchPackageNames": ["evilfreelancer/gigaam-server"],
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
    {
      "description": "crw is pre-1.0 with near-daily releases (docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md §4.3): group crw with its Lightpanda and headless-Chrome renderers into one reviewed PR, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker"],
      "matchPackageNames": [
        "ghcr.io/fastcrw/crw",
        "lightpanda/browser",
        "chromedp/headless-shell"
      ],
      "groupName": "crw",
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    }
  ],
```

- [ ] **Step 2: Validate `renovate.json`**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
jq -e '.packageRules[-1] | .groupName == "crw" and .automerge == false and (.matchPackageNames | length) == 3' renovate.json
npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -5
```
Expected: `true`, and `INFO: Config validated successfully`.

- [ ] **Step 3: Commit**

```bash
git add renovate.json
git commit -m "chore(renovate): group crw and browser images into manual-review PRs"
```

---

### Task 5: Push PR 1, merge, and deploy `searxng` then `crw` (§7.2)

**Files:** none (spec, plan, stacks, and Renovate edits already committed in Tasks 2–4).

- [ ] **Step 1: Verify commits on `feat/web-tools-searxng-crw`, push, and open PR 1**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
git status --short docs/ stacks/ renovate.json && git log --oneline origin/master..HEAD
git push -u origin feat/web-tools-searxng-crw
gh pr create --base master --title "feat(web-tools): add SearXNG and crw stacks" --body "$(cat <<'BODY'
## Summary

- `stacks/searxng.yaml`: stateless SearXNG metasearch engine for internal agents (JSON enabled, limiter off, no Valkey, no host ports). Creates and owns the `web-tools` network (`172.31.255.192/27`, internal, IPv4-only).
- `stacks/crw.yaml`: stateless `fastcrw/crw` (`0.55.0`) + Lightpanda (`1.0.4`) + `chromedp/headless-shell` on `crw-browsers`, joining `web-tools` (`172.31.255.201`) and `shared-services` (`codex-lb:2455/v1`, `gpt-6-luna`, `llm_fallback` off).
- `renovate.json`: group `ghcr.io/fastcrw/crw`, `lightpanda/browser`, and `chromedp/headless-shell` into a manual-review `crw` PR (`automerge: false`).
- Design & plan: `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md`, `docs/superpowers/plans/2026-12-09-web-tools-searxng-crw.md`.

Client wiring (`hermes`, `nod`) follows in PR 2 once `web-tools` and both services are verified live on silverstone.

## Deploying

1. Deploy new Portainer Git stack `searxng` (`stacks/searxng.yaml`, GitOps auto-update) first — creates `web-tools`.
2. Deploy new Portainer Git stack `crw` (`stacks/crw.yaml`, GitOps auto-update) second.
BODY
)"
```
Expected: PR 1 URL printed. Link the PR with `link_pull_request` and wait for `ci` to pass (no image builds triggered, completes in seconds).

- [ ] **Step 2 `[USER]`: Merge PR 1 and create Portainer stacks `searxng` first, then `crw`**

1. Merge PR 1 on GitHub.
2. Portainer → Stacks → **Add stack** → **Repository**: `https://github.com/salekseev/stacks`, `refs/heads/master`, compose path `stacks/searxng.yaml`, stack name `searxng`, GitOps auto-update on. **Deploy** and wait for `searxng` to be healthy.
3. Portainer → Stacks → **Add stack** → **Repository**: `https://github.com/salekseev/stacks`, `refs/heads/master`, compose path `stacks/crw.yaml`, stack name `crw`, GitOps auto-update on. **Deploy**.

---

### Task 6: Verify `web-tools`, SearXNG, crw, LLM summary, and SSRF blocks on silverstone (§8.2–§8.5)

**Files:** none (verification only; logs recorded to `/tmp/web-tools-verify/`).

- [ ] **Step 1: Verify containers are healthy and no ports are published**

```bash
ssh silverstone.local 'sudo -n docker ps --filter name=searxng --filter name=crw --format "{{.Names}}\t{{.Status}}\tports={{.Ports}}"' | tee /tmp/web-tools-verify/task06-ps.txt
```
Expected: `searxng`, `crw`, `crw-lightpanda`, `crw-chrome` all `Up ... (healthy)`, with no host port bindings (`0.0.0.0:...->` absent).

**Troubleshooting fallbacks if a container fails to start:**
- If `searxng` logs permission errors under `user: "977:977"`, inspect `sudo -n docker logs --tail 60 searxng`. Adjust ownership/tmpfs, commit a fix PR, and record the deviation for Task 11.
- If `crw` fails PDF sandboxing or startup under `user: "568:568"`, inspect `sudo -n docker logs --tail 60 crw`. Fall back to removing `user:` while keeping `cap_drop: [ALL]` and `security_opt: [no-new-privileges:true]` (spec §4.2), commit a fix PR, and record why.

- [ ] **Step 2: Verify `web-tools` properties and container network memberships**

```bash
ssh silverstone.local 'set -e
sudo -n docker network inspect web-tools -f "name={{.Name}} internal={{.Internal}} v6={{.EnableIPv6}} subnets={{range .IPAM.Config}}{{.Subnet}}({{.IPRange}}) {{end}}"
for c in searxng crw crw-lightpanda crw-chrome; do
  sudo -n docker inspect "$c" -f "{{.Name}}: {{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}}={{\$v.IPAddress}} {{end}}"
done' | tee /tmp/web-tools-verify/task06-networks.txt
```
Expected:
- `name=web-tools internal=true v6=false subnets=172.31.255.192/27(172.31.255.208/28)`
- `/searxng`: `web-tools=172.31.255.200` + `searxng_searxng-egress=...`
- `/crw`: `web-tools=172.31.255.201` + `shared-services=...` + `crw_crw-browsers=...`
- `/crw-lightpanda` and `/crw-chrome`: ONLY `crw_crw-browsers=...`.

- [ ] **Step 3: Smoke-test SearXNG JSON API and crw endpoints (both `/firecrawl/v2/*` and deprecated `/v2/*`, static + JS SPA, search, LLM summary)**

```bash
ssh silverstone.local 'sudo -n docker run --rm -i --network web-tools curlimages/curl:8.17.0 sh' <<'SH' | tee /tmp/web-tools-verify/task06-api.txt
set -e
echo "== searxng healthz =="
curl -fsS -o /dev/null -w "%{http_code}\n" http://searxng:8080/healthz
echo "== searxng json search =="
curl -fsS "http://searxng:8080/search?q=docker+compose&format=json" | head -c 300; echo
echo "== crw health =="
curl -fsS http://crw:3000/health; echo
echo "== crw /firecrawl/v2/scrape (Nod path, static) =="
curl -fsS -X POST http://crw:3000/firecrawl/v2/scrape -H "Content-Type: application/json" -d '{"url":"https://example.com","formats":["markdown"]}' | head -c 300; echo
echo "== crw /v2/scrape (Hermes alias, static) =="
curl -fsS -X POST http://crw:3000/v2/scrape -H "Content-Type: application/json" -d '{"url":"https://example.com","formats":["markdown"]}' | head -c 300; echo
echo "== crw /firecrawl/v2/scrape (JS-rendered SPA) =="
curl -fsS -X POST http://crw:3000/firecrawl/v2/scrape -H "Content-Type: application/json" -d '{"url":"https://quotes.toscrape.com/js/","formats":["markdown"]}' | head -c 400; echo
echo "== crw /firecrawl/v2/search (via SearXNG) =="
curl -fsS -X POST http://crw:3000/firecrawl/v2/search -H "Content-Type: application/json" -d '{"query":"docker compose","limit":3}' | head -c 350; echo
echo "== crw LLM summary (via codex-lb) =="
curl -fsS -X POST http://crw:3000/firecrawl/v2/scrape -H "Content-Type: application/json" -d '{"url":"https://example.com","formats":["summary"]}' | head -c 400; echo
SH
```
Expected:
- `searxng healthz`: `200`
- `searxng json search`: JSON with `"results":[{...` (NOT 403)
- `crw health`: `200` / ok JSON
- Both `/firecrawl/v2/scrape` and `/v2/scrape`: `"success":true` with `Example Domain` markdown
- JS-rendered SPA (`quotes.toscrape.com/js/`): `"success":true` with rendered quote text (proves Lightpanda/Chrome JS rendering works)
- `/firecrawl/v2/search`: `"success":true` with SearXNG results
- LLM summary: `"success":true` with non-empty `summary` field (and verify in codex-lb dashboard that usage appeared under the `crw` key).

- [ ] **Step 4: Verify crw SSRF blocks against internal targets**

```bash
ssh silverstone.local 'sudo -n docker run --rm -i --network web-tools curlimages/curl:8.17.0 sh' <<'SH' | tee /tmp/web-tools-verify/task06-ssrf.txt
for target in \
  http://127.0.0.1:3000/health \
  http://172.31.255.200:8080/ \
  http://searxng:8080/ \
  http://codex-lb:2455/health/ready; do
  code=$(curl -s -o /tmp/resp -w "%{http_code}" -X POST http://crw:3000/firecrawl/v2/scrape -H "Content-Type: application/json" -d "{\"url\":\"$target\",\"formats\":[\"markdown\"]}")
  echo "$target -> HTTP $code: $(head -c 160 /tmp/resp)"
done
SH
```
Expected: all four targets rejected (4xx error or `"success":false` citing private/internal/blocked URL — zero scraped internal HTML/JSON returned).

---

## Part B — PR 2 (Clients: Hermes + Nod)

Start only after Part A is merged and Task 6 passed on silverstone.

### Task 7: Bake `firecrawl-py==4.53.2` into `hermes-gateway` image, CI workflow, and Renovate (§4.3, §5.1)

**Files:**
- Modify: `stacks/hermes-gateway/Dockerfile`
- Modify: `.github/workflows/hermes-gateway-image.yml:4-55,75-81`
- Modify: `renovate.json:50-66,180-189`

**Interfaces:**
- Produces: GHCR image tag `ghcr.io/salekseev/hermes-gateway:v1.0.0-op2.43.0-hs1.3.1-fc4.53.2` (with `firecrawl-py` installed in `/opt/hermes/.venv`), consumed by Task 8 (`stacks/hermes.yaml`).

- [ ] **Step 1: Create branch `feat/web-tools-clients` from merged `origin/master`**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
git fetch -q origin
git checkout -b feat/web-tools-clients origin/master
git branch --unset-upstream
git log -1 --oneline
```
Expected: HEAD includes PR 1 (`stacks/searxng.yaml` and `stacks/crw.yaml`).

- [ ] **Step 2: Update `stacks/hermes-gateway/Dockerfile`**

Replace the entire file with:

```dockerfile
# Hermes gateway with the 1Password CLI, Hindsight client, and Firecrawl SDK baked in.
# - op: hermes-gateway runs `op` itself (secrets.onepassword resolves op:// references in the gateway
#   process) and Hermes never installs it, so it is copied from the official image.
# - hindsight-client: the hindsight memory plugin (/opt/data/plugins/hindsight) imports it, and the
#   v0.23+ base image no longer ships it.
# - firecrawl-py: Hermes v1.0.0 omits the `firecrawl` extra from its Docker image, and
#   HERMES_DISABLE_LAZY_INSTALLS=1 + a root-owned venv stop lazy installs at runtime. Pinned to the
#   version declared in nousresearch/hermes-agent v1.0.0's pyproject.toml.
# The base image sets a 3-day uv release cooldown, so pinned releases must be older than three days.
# Published as ghcr.io/salekseev/hermes-gateway:<hermes>-op<op>-hs<hs>-fc<fc> by
# .github/workflows/hermes-gateway-image.yml; all four versions are read from the lines below.
# op needs session files in TMPDIR to be mode 600: see stacks/AGENTS.md (ACL on cache/scratch).
FROM nousresearch/hermes-agent:v1.0.0
COPY --from=1password/op:2.43.0 /usr/local/bin/op /usr/local/bin/op
RUN uv="$(ls /opt/hermes/tools/uv-*/uv | head -n1)" \
 && "$uv" pip install --no-cache --python /opt/hermes/.venv/bin/python \
      hindsight-client==1.3.1 \
      firecrawl-py==4.53.2
```

- [ ] **Step 3: Update `.github/workflows/hermes-gateway-image.yml` tag contract and verification step**

In `.github/workflows/hermes-gateway-image.yml`, replace lines 4–5 and lines 40–54:

```yaml
# Tag contract: <hermes tag>-op<op version>-hs<hindsight-client version>-fc<firecrawl-py version>,
# all read from the Dockerfile (e.g. v1.0.0-op2.43.0-hs1.3.1-fc4.53.2) — derived, never hand-written.
```

and the `meta` step:

```yaml
      - name: Image coordinates (tag = hermes + -op + op + -hs + hindsight-client + -fc + firecrawl-py)
        id: meta
        run: |
          hermes=$(sed -nE 's#^FROM nousresearch/hermes-agent:(v[0-9][^@ ]*).*#\1#p' stacks/hermes-gateway/Dockerfile)
          op=$(sed -nE 's#^COPY --from=1password/op:([0-9][^@ ]*) .*#\1#p' stacks/hermes-gateway/Dockerfile)
          hs=$(sed -nE 's#.*hindsight-client==([0-9][^ \\]*).*#\1#p' stacks/hermes-gateway/Dockerfile | head -n1)
          fc=$(sed -nE 's#.*firecrawl-py==([0-9][^ \\]*).*#\1#p' stacks/hermes-gateway/Dockerfile | head -n1)
          test -n "$hermes" && test -n "$op" && test -n "$hs" && test -n "$fc"
          tag="${hermes}-op${op}-hs${hs}-fc${fc}"
          if ! grep -qF "ghcr.io/salekseev/hermes-gateway:${tag}" stacks/hermes.yaml; then
            echo "::error::stacks/hermes.yaml must run ghcr.io/salekseev/hermes-gateway:${tag}, the tag this build publishes"
            exit 1
          fi
          echo "tag=${tag}" >> "$GITHUB_OUTPUT"
          echo "image=ghcr.io/${{ github.repository_owner }}/hermes-gateway" >> "$GITHUB_OUTPUT"
```

and update the final verification step (`Verify op, the docker CLI, the hindsight client and firecrawl-py work in the gateway image`):

```yaml
      - name: Verify op, the docker CLI, the hindsight client and firecrawl-py work in the gateway image
        if: github.event_name == 'pull_request'
        run: |
          docker run --rm --entrypoint sh "${{ steps.meta.outputs.image }}:${{ steps.meta.outputs.tag }}" -c '
            set -e
            op --version | grep -Eq "^[0-9]+\."
            command -v docker
            su -s /bin/sh hermes -c "/opt/hermes/.venv/bin/python -c \"from hindsight_client import Hindsight; from hindsight_client_api.exceptions import NotFoundException; from firecrawl import Firecrawl\""
          '
```

- [ ] **Step 4: Update `renovate.json` with `firecrawl-py` customManagers and `hermes` group**

In `renovate.json`, right after the `hindsight-client` Dockerfile customManager (around line 64), add these two entries:

```json
    {
      "customType": "regex",
      "description": "the fc half of the hermes gateway tag: the firecrawl-py version that stacks/hermes-gateway/Dockerfile pip-installs into the image",
      "managerFilePatterns": ["/^stacks/hermes\\.yaml$/"],
      "matchStrings": ["ghcr\\.io/salekseev/hermes-gateway:v[0-9][0-9.]*-op[0-9][0-9.]*-hs[0-9][0-9.]*-fc(?<currentValue>[0-9][0-9.]*)"],
      "depNameTemplate": "firecrawl-py",
      "datasourceTemplate": "pypi"
    },
    {
      "customType": "regex",
      "description": "the firecrawl-py pin in the hermes gateway Dockerfile",
      "managerFilePatterns": ["/^stacks/hermes-gateway/Dockerfile$/"],
      "matchStrings": ["firecrawl-py==(?<currentValue>[0-9][0-9.]*)"],
      "depNameTemplate": "firecrawl-py",
      "datasourceTemplate": "pypi"
    },
```

And update the `hermes` group in `packageRules` from:

```json
    {
      "description": "The hermes gateway, its sandbox and the op CLI baked into the gateway move together: one reviewed PR updates both Dockerfiles and the tags in stacks/hermes.yaml, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker"],
      "matchPackageNames": ["nousresearch/hermes-agent", "nousresearch/hermes-sandbox", "1password/op"],
      "groupName": "hermes",
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
```

to:

```json
    {
      "description": "The hermes gateway, its sandbox, the op CLI and firecrawl-py baked into the gateway move together: one reviewed PR updates both Dockerfiles and the tags in stacks/hermes.yaml, never automerged. Placed after the patch/minor/major rules so it wins",
      "matchDatasources": ["docker", "pypi"],
      "matchPackageNames": ["nousresearch/hermes-agent", "nousresearch/hermes-sandbox", "1password/op", "firecrawl-py"],
      "groupName": "hermes",
      "automerge": false,
      "labels": [
        "dependencies",
        "renovate"
      ]
    },
```

- [ ] **Step 5: Validate Dockerfile tag extraction regexes and Renovate config**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
hermes=$(sed -nE 's#^FROM nousresearch/hermes-agent:(v[0-9][^@ ]*).*#\1#p' stacks/hermes-gateway/Dockerfile)
op=$(sed -nE 's#^COPY --from=1password/op:([0-9][^@ ]*) .*#\1#p' stacks/hermes-gateway/Dockerfile)
hs=$(sed -nE 's#.*hindsight-client==([0-9][^ \\]*).*#\1#p' stacks/hermes-gateway/Dockerfile | head -n1)
fc=$(sed -nE 's#.*firecrawl-py==([0-9][^ \\]*).*#\1#p' stacks/hermes-gateway/Dockerfile | head -n1)
echo "derived tag: ${hermes}-op${op}-hs${hs}-fc${fc}"
test "${hermes}-op${op}-hs${hs}-fc${fc}" = "v1.0.0-op2.43.0-hs1.3.1-fc4.53.2"
npx --yes --package renovate -- renovate-config-validator renovate.json 2>&1 | tail -5
```
Expected: `derived tag: v1.0.0-op2.43.0-hs1.3.1-fc4.53.2` and `INFO: Config validated successfully`.

- [ ] **Step 6: Commit**

```bash
git add stacks/hermes-gateway/Dockerfile .github/workflows/hermes-gateway-image.yml renovate.json
git commit -m "feat(hermes): bake firecrawl-py into hermes-gateway image"
```

---

### Task 8: Wire `stacks/hermes.yaml` and `stacks/nod.yaml` onto `web-tools` (§5.1, §5.2)

**Files:**
- Modify: `stacks/hermes.yaml:44-48,68-71,105-120,228-235`
- Modify: `stacks/nod.yaml:24-28,105-112,308-313`

**Interfaces:**
- Consumes: `web-tools` network from Task 2; `searxng:8080` and `crw:3000` from Tasks 2–3; `hermes-gateway:v1.0.0-op2.43.0-hs1.3.1-fc4.53.2` from Task 7.

- [ ] **Step 1: Update `stacks/hermes.yaml`**

1. In the header (right after the STT block, before `# Nothing published to host;`), add:
```yaml
# Web search and page extraction: self-hosted SearXNG (stacks/searxng.yaml) and crw
# (stacks/crw.yaml) over the external web-tools network (docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md).
# Set once after deploy (web.keyless_fallback stays true for hosted failover):
#   docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway hermes config set web.search_backend searxng
#   docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway hermes config set web.extract_backend firecrawl
```
2. Update `hermes-gateway` image tag:
```yaml
    image: ghcr.io/salekseev/hermes-gateway:v1.0.0-op2.43.0-hs1.3.1-fc4.53.2
```
3. Under `hermes-gateway` `environment:` (after `- HERMES_DISABLE_LAZY_INSTALLS=1`), add:
```yaml
      # Self-hosted web search & Firecrawl-v2 extraction over web-tools (stacks/searxng.yaml, stacks/crw.yaml).
      - SEARXNG_URL=http://searxng:8080
      - FIRECRAWL_API_URL=http://crw:3000
```
4. Under `hermes-gateway` `networks:`, add `- web-tools` (so `hermes-gateway` has `hermes-net`, `shared-services`, `dind-net`, `web-tools`; `dind` and `cloudflared` stay unchanged).
5. Under top-level `networks:`, add:
```yaml
  # Owned by stacks/searxng.yaml (172.31.255.192/27, internal, IPv4-only).
  web-tools:
    external: true
```

- [ ] **Step 2: Update `stacks/nod.yaml`**

1. In the header (right after `# an OpenAI-compatible (Chat Completions) provider with its own codex-lb key.`), add:
```yaml
# Web search & extraction: the server joins web-tools (owned by stacks/searxng.yaml)
# to reach searxng (172.31.255.200) and crw (172.31.255.201); configured once in
# /mnt/spool/apps/data/nod/server/pi/web-search.json with narrow /32 ssrf.allowRanges.
# See docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md.
```
2. Under `server` `networks:`, add `- web-tools` (not on `postgres`, `runtime`, `browser`, `workspace`, `workspace-network`, or `cloudflared`).
3. Under top-level `networks:`, add:
```yaml
  # Owned by stacks/searxng.yaml (172.31.255.192/27, internal, IPv4-only).
  # Only the server joins it, to reach searxng (.200) and crw (.201).
  web-tools:
    external: true
```

- [ ] **Step 3: Validate both compose files and assert exact network membership & tag match**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
docker compose -f stacks/hermes.yaml config -q && echo "hermes valid"
docker compose -f stacks/nod.yaml config -q && echo "nod valid"
docker compose -f stacks/hermes.yaml config --format json | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
gw = cfg["services"]["hermes-gateway"]
assert gw["image"] == "ghcr.io/salekseev/hermes-gateway:v1.0.0-op2.43.0-hs1.3.1-fc4.53.2"
assert sorted(gw["networks"]) == ["dind-net", "hermes-net", "shared-services", "web-tools"]
assert "web-tools" not in cfg["services"]["dind"]["networks"]
assert "web-tools" not in cfg["services"]["cloudflared"]["networks"]
assert gw["environment"]["SEARXNG_URL"] == "http://searxng:8080"
assert gw["environment"]["FIRECRAWL_API_URL"] == "http://crw:3000"
assert cfg["networks"]["web-tools"]["external"] is True
print("hermes assertions passed")
'
docker compose -f stacks/nod.yaml config --format json | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
assert "web-tools" in cfg["services"]["server"]["networks"]
for name, svc in cfg["services"].items():
    if name != "server":
        assert "web-tools" not in (svc.get("networks") or {}), f"{name} must not join web-tools"
assert cfg["networks"]["web-tools"]["external"] is True
print("nod assertions passed")
'
```
Expected: `hermes valid`, `nod valid`, `hermes assertions passed`, `nod assertions passed`.

- [ ] **Step 4: Commit**

```bash
git add stacks/hermes.yaml stacks/nod.yaml
git commit -m "feat(hermes,nod): attach agents to web-tools for SearXNG and crw"
```

---

### Task 9: Open PR 2, wait for CI image build & push, and redeploy Hermes and Nod (§7.3)

- [ ] **Step 1: Push `feat/web-tools-clients` and open PR 2**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
git push -u origin feat/web-tools-clients
gh pr create --base master --title "feat(hermes,nod): wire self-hosted SearXNG and crw" --body "$(cat <<'BODY'
## Summary

- `stacks/hermes-gateway/Dockerfile` & `.github/workflows/hermes-gateway-image.yml`: bake `firecrawl-py==4.53.2` into the sealed gateway venv, extend the image tag contract to `<hermes>-op<op>-hs<hs>-fc<fc>`, and verify `from firecrawl import Firecrawl` in CI.
- `renovate.json`: track `firecrawl-py` in both the Dockerfile and `stacks/hermes.yaml` inside the manual-review `hermes` group.
- `stacks/hermes.yaml`: bump gateway image to `v1.0.0-op2.43.0-hs1.3.1-fc4.53.2`, attach `hermes-gateway` to `web-tools`, and set `SEARXNG_URL` / `FIRECRAWL_API_URL`.
- `stacks/nod.yaml`: attach `nod-server` (only) to `web-tools`.

Design: `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md` §5.

## Deploying

Wait for the `hermes-gateway image` workflow on `master` to finish pushing `v1.0.0-op2.43.0-hs1.3.1-fc4.53.2` to GHCR, then pull and redeploy `hermes` and `nod` in Portainer.
BODY
)"
```
Expected: PR 2 URL printed. Link with `link_pull_request` and watch CI (`watch_pull_request`): `hermes-gateway` image job builds and runs `from firecrawl import Firecrawl` inside the image before `ci` passes.

- [ ] **Step 2 `[USER]`: Merge PR 2, wait for `hermes-gateway image` push on `master`, then redeploy `hermes` and `nod`**

1. Merge PR 2 once `ci` is green.
2. Wait for the `hermes-gateway image` Actions run on `master` to finish pushing `ghcr.io/salekseev/hermes-gateway:v1.0.0-op2.43.0-hs1.3.1-fc4.53.2` (monitor via `gh run list --workflow hermes-gateway-image.yml --branch master --limit 1`).
3. In Portainer: **Pull and redeploy** `hermes` (since Portainer's ~15 s auto-redeploy will have raced the image push) and verify `nod` redeployed cleanly (or Pull and redeploy `nod`).

- [ ] **Step 3: Confirm both clients are healthy and attached to `web-tools`**

```bash
ssh silverstone.local 'for c in hermes-gateway nod-server; do
  sudo -n docker inspect "$c" -f "{{.Name}} image={{.Config.Image}} health={{.State.Health.Status}} web-tools={{with index .NetworkSettings.Networks \"web-tools\"}}{{.IPAddress}}{{else}}MISSING{{end}}"
done' | tee /tmp/web-tools-verify/task09-clients.txt
```
Expected:
- `/hermes-gateway image=ghcr.io/salekseev/hermes-gateway:v1.0.0-op2.43.0-hs1.3.1-fc4.53.2 health=healthy web-tools=172.31.255.20x`
- `/nod-server image=ghcr.io/salekseev/nod-server:0.10.11 health=healthy web-tools=172.31.255.20y`

---

### Task 10: Apply one-time Hermes and Nod configs and verify end to end (§5.1, §5.2, §8.6)

- [ ] **Step 1: Configure Hermes' web backends**

```bash
ssh silverstone.local 'set -e
sudo -n docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway hermes config set web.search_backend searxng
sudo -n docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway hermes config set web.extract_backend firecrawl
sudo -n docker exec hermes-gateway sh -c "sed -n \"/^web:/,/^[^ ]/p\" /opt/data/config.yaml"' | tee /tmp/web-tools-verify/task10-hermes-cfg.txt
```
Expected: `web:` block shows `search_backend: searxng` and `extract_backend: firecrawl`.

- [ ] **Step 2: Smoke-test Hermes' SearXNG search and Firecrawl-SDK extract directly inside `hermes-gateway`**

```bash
ssh silverstone.local 'sudo -n docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway /opt/hermes/.venv/bin/python - <<'"'"'PY'"'"'
import asyncio, os
from plugins.web.searxng.provider import SearXNGWebSearchProvider
from plugins.web.firecrawl.provider import _scrape_one

print("SEARXNG_URL =", os.environ.get("SEARXNG_URL"))
print("FIRECRAWL_API_URL =", os.environ.get("FIRECRAWL_API_URL"))
sr = SearXNGWebSearchProvider().search("docker compose", limit=3)
print("searxng ok:", bool(sr.get("results")), "count:", len(sr.get("results", [])), "err:", sr.get("error"))
ex = asyncio.run(_scrape_one("https://example.com", ["markdown"], None))
print("firecrawl extract url:", ex.get("url"), "len:", len(ex.get("content", "")), "err:", ex.get("error"))
PY' | tee /tmp/web-tools-verify/task10-hermes-smoke.txt
```
Expected: `searxng ok: True count: 3 err: None`, and `firecrawl extract url: https://example.com len: <positive> err: None`.

**If `firecrawl-py` raises an API-key error when `FIRECRAWL_API_KEY` is unset:** add `- FIRECRAWL_API_KEY=unused` to `hermes-gateway` `environment:` in `stacks/hermes.yaml` (spec §5.1 *(verify)*), commit in a small follow-up PR, redeploy `hermes`, re-run Step 2, and record it in Task 11.

- [ ] **Step 3: Merge Nod's `web-search.json` keys and restart `nod-server`**

```bash
ssh silverstone.local 'set -e
P=/mnt/spool/apps/data/nod/server/pi/web-search.json
sudo -n cp -a "$P" "${P}.bak-pre-web-tools"
sudo -n python3 - "$P" <<'"'"'PY'"'"'
import json, sys
p = sys.argv[1]
with open(p) as f:
    d = json.load(f)
d["searxngBaseUrl"] = "http://searxng:8080"
d["firecrawlBaseUrl"] = "http://crw:3000/firecrawl"
d["firecrawlFreshScrape"] = True
d["ssrf"] = {"allowRanges": ["172.31.255.200/32", "172.31.255.201/32"]}
with open(p, "w") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
PY
sudo -n chown 1000:1000 "$P" && sudo -n chmod 0600 "$P"
sudo -n docker restart nod-server'
```
Wait ~20 s for `nod-server` to become healthy, then confirm Nod's startup merge preserved all four keys:

```bash
ssh silverstone.local 'sudo -n docker inspect -f "{{.State.Health.Status}}" nod-server && sudo -n cat /mnt/spool/apps/data/nod/server/pi/web-search.json' | tee /tmp/web-tools-verify/task10-nod-cfg.txt
```
Expected: `healthy`, and JSON contains `searxngBaseUrl`, `firecrawlBaseUrl`, `firecrawlFreshScrape: true`, and `ssrf.allowRanges` alongside Nod's 7 managed keys.

- [ ] **Step 4: Verify Nod end-to-end search, crw extraction, and private-IP SSRF refusal**

Run an interactive check in Nod (or invoke `pi-web-access` inside `nod-server`) and verify logs on `searxng` and `crw`:

```bash
ssh silverstone.local 'echo "=== searxng recent ==="; sudo -n docker logs --since 10m searxng 2>&1 | grep "/search" | tail -10; echo "=== crw recent ==="; sudo -n docker logs --since 10m crw 2>&1 | grep -E "/v2/scrape|/firecrawl/v2/scrape" | tail -10' | tee /tmp/web-tools-verify/task10-logs.txt
```

And `[USER]` in Nod chat (one message each):
1. Ask Nod to search the web for `"docker compose internal network"` → confirm a `GET /search?q=...&format=json` hit appears in `searxng` logs.
2. Ask Nod to fetch a JS-rendered page (e.g. `https://quotes.toscrape.com/js/`) → confirm a `/firecrawl/v2/scrape` hit appears in `crw` logs (if Readability falls back) or test `fetch_content` with provider `firecrawl`.
3. Ask Nod to fetch `http://codex-lb:2455/health/ready` and `http://172.31.255.193/` → confirm `pi-web-access` rejects both as private/blocked addresses.

---

## Part C — As-Built Record

### Task 11: Update design spec with as-built evidence and open docs PR

**Files:**
- Modify: `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md`

- [ ] **Step 1: Branch from merged `origin/master` and append `## 12. As-built`**

```bash
cd /home/salekseev/src/github.com/salekseev/stacks
git fetch -q origin
git checkout -b docs/web-tools-as-built origin/master
git branch --unset-upstream
```

In `docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md`:
- Update `- **Status:**` to `Implemented <date>; as-built in §12.`
- Append `## 12. As-built (<date>)` summarizing the recorded evidence from `/tmp/web-tools-verify/` (no secrets):
  - Deployed image tags & digests (`searxng`, `crw`, `lightpanda`, `chrome`, `hermes-gateway`).
  - `web-tools` network inspect output (`Internal: true`, `EnableIPv6: false`, subnet & fixed IPs).
  - Model chosen on `codex-lb` (`gpt-6-luna`) and summary test outcome.
  - Whether `searxng` (`977:977`), `crw` (`568:568`), and `firecrawl-py` (with or without `FIRECRAWL_API_KEY=unused`) required any deviations from the spec.
  - Hermes and Nod end-to-end verification + SSRF block results.

- [ ] **Step 2: Commit, push, open PR, and clean up temporary verification files**

```bash
git add docs/superpowers/specs/2026-12-09-web-tools-searxng-crw-design.md
git commit -m "docs(web-tools): record as-built details and verification results"
git push -u origin docs/web-tools-as-built
gh pr create --base master --title "docs(web-tools): record as-built details" --body "Records deployed tags, network verification, and any deviations from the design spec."
rm -rf /tmp/web-tools-verify
```
Expected: PR URL printed; link with `link_pull_request`.

---

## Rollback Reference (§9)

| Scope | Action |
|---|---|
| Hermes immediate | `ssh silverstone.local 'sudo -n docker exec -u 1000:1000 -e HERMES_HOME=/opt/data hermes-gateway sh -c "hermes config unset web.search_backend; hermes config unset web.extract_backend"'` |
| Nod immediate | `ssh silverstone.local 'sudo -n mv /mnt/spool/apps/data/nod/server/pi/web-search.json.bak-pre-web-tools /mnt/spool/apps/data/nod/server/pi/web-search.json && sudo -n docker restart nod-server'` |
| Client stacks | Revert PR 2 and redeploy `hermes` and `nod` in Portainer |
| Services | Remove Portainer stack `crw`, then `searxng` (stateless); revoke `crw` key in codex-lb; destroy `spool/apps/config/{searxng,crw}` datasets |
