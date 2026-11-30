# CLIProxyAPI on the work Mac — Design Spec

- **Date:** 2026-11-30
- **Status:** Approved in conversation 2026-11-30. Runbook: `docs/superpowers/plans/2026-11-30-cliproxyapi-laptop.md`.
- **Stack file:** `stacks/cliproxyapi-laptop.yaml` (new; runs on the Mac, never in Portainer)
- **Builds on:** `2026-11-26-cliproxyapi-gateway-design.md`

## 1. Goal and decisions

Run CLIProxyAPI (CPA) and Oh My CPA (OMC) on the work Mac under Docker Desktop, with the Mac's own Claude OAuth logins, for Claude Code on that Mac.

| Question | Decision |
|---|---|
| Providers | **Claude only.** No Antigravity logins and no Groq key on the work machine. |
| Dashboard | **OMC too,** on localhost. |
| Silverstone's login for the work Claude account | **Kept.** The laptop gets a second, separate login, so the subscription sees two machines. |
| Where the compose file lives | **In this repo,** so Renovate's `cliproxyapi` group bumps it with silverstone's. |
| Setup | Claude Code on the Mac follows the runbook. The user does the browser steps. |

## 2. Stack

- **`cliproxyapi`**
  - Image `eceasy/cli-proxy-api`, the same pin as `stacks/cliproxyapi.yaml`.
  - Port `127.0.0.1:8317`.
  - Config at `/etc/cliproxyapi/config.yaml` in a bind mount, because OMC writes it.
  - `MANAGEMENT_PASSWORD` from `env_file`. Docker secrets are a Portainer workaround on silverstone; plain compose on the Mac doesn't need them.
  - Same healthcheck and `TZ` as silverstone.
- **`omc`**
  - Image `wiziscool/oh-my-cpa`, the same pin.
  - Port `127.0.0.1:8318`, mapped to the container's 8080; 8080 is often taken on a dev laptop.
  - Read-only root filesystem, all capabilities dropped, `no-new-privileges`.
  - `OMCPA_PUBLIC_URL=http://127.0.0.1:8318`, so the cookie isn't `Secure`, which plain-HTTP localhost needs.
  - Updater and update checks off; no trusted-proxy range.
  - Keys from `env_file`.
- **Network:** the project's default network. A published port needs a non-internal network, so OMC has egress it doesn't use.
- **No `user:` lines:** Docker Desktop writes bind mounts as the Mac user. The runbook checks this.
- **No OAuth callback port:** Claude logins start in OMC and the callback URL is pasted back. CPA's `POST` callback route supports this. CPA only listens on 54545 for logins it marks as coming from its web UI. The CLI login (`-claude-login -no-browser`, callback server on all interfaces) is the fallback, using a one-off container that publishes `127.0.0.1:54545`.
- **Arm64:** both images ship linux/arm64 builds.

State lives under `~/.cliproxyapi` (0700), not in git:
- `cliproxyapi/`: `config.yaml` and `auths/`;
- `data/`: `kv.db`;
- `logs/`;
- `omc/`: OMC's database;
- `cliproxyapi.env` and `omc.env`, 0600.

## 3. Config and secrets

The runbook writes `config.yaml` once. It copies silverstone's Claude-relevant settings:
- `routing`: weighted round-robin with session affinity;
- `oauth.excluded-models.claude`: the 8 older models;
- `upstream.claude.header-defaults`: timezone and stable device profile;
- `management`: `allow-remote`, an empty `secret-key`, both panels off;
- file logging and usage statistics on.

It leaves out:
- Antigravity, the AI Studio `ws-auth`, Groq and plugin sources;
- `request-log`, which stays off;
- `server-id`, which CPA generates on first start.

After that, OMC owns the file, so later changes to silverstone's config don't carry over.

All secrets are generated on the Mac with `openssl rand`, written straight to files and never printed:
- one client key, `cpa-laptop-<48 hex>`;
- the management key, shared by CPA and OMC, and the user's OMC login (saved to 1Password through `pbcopy`);
- OMC's master key.

## 4. Claude Code

The runbook doesn't change Claude Code until one request through CPA has worked. A broken proxy would otherwise break the session doing the setup. The user then picks one:
- **A `claude-cpa` shell function** (recommended): plain `claude` stays direct.
- **Global `env` in `~/.claude/settings.json`.**

An organization-managed Claude Code policy overrides either.

## 5. Risks

- **TLS inspection on the work network** would break CPA's upstream calls. Step 5 tests TLS from a container. If it fails, the fallback is a local `tls.override.yaml` that mounts a CA bundle exported from the keychains and sets `SSL_CERT_FILE`. Go reads `SSL_CERT_FILE` on Linux.
- **Account risk:** subscription traffic through a proxy is the same accepted risk as on silverstone. The work account is now served from two machines.
- **Management API:** anything on the Mac can reach it at `127.0.0.1:8317`, guarded only by the management key, because OMC needs `allow-remote`.
- **Reboots:** Docker Desktop has to start at login; `restart: unless-stopped` does the rest.
- **Updates are manual:** after a Renovate PR merges, the Mac re-fetches the file, then runs `pull` and `up -d`.

## 6. Verification

The runbook checks:
- both containers healthy;
- `/healthz` returns 200 and OMC reports `cpa_connected`;
- listeners only on `127.0.0.1`;
- files owned by the Mac user;
- no error lines in CPA's log;
- container TLS;
- OMC policy settings (no warmup, plugins or Agent model) and that the management settings weren't rewritten;
- Claude credentials on disk, 0600;
- the model list, then one `pong` completion.

**Pre-merge test (2026-11-30)**, on a Linux box with a throwaway `HOME`, through the runbook's Steps 2–5 and 8. The commands were verbatim; only the host ports and container names differed.
- Passed:
  - both containers healthy within about 15 s;
  - `/healthz` returned 200 and OMC reported `"status":"ok"` with `cpa_connected: true`;
  - CPA generated `server-id`;
  - listeners only on `127.0.0.1`;
  - no error lines (OMC's probes of absent config sections log as 404 warnings).
- Client key:
  - a wrong key gets 401;
  - the right key reaches routing on `/v1/messages`: "unknown provider" with no Claude login yet.
- Not tested: file ownership (Linux doesn't map it as Docker Desktop does), the Claude login, and the `pong` request.
