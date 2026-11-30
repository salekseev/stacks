# CLIProxyAPI on the work Mac — setup runbook

This runbook is for Claude Code running **on the work Mac**. The user pastes a short prompt that points here. Design: `docs/superpowers/specs/2026-11-30-cliproxyapi-laptop-design.md`. Stack: `stacks/cliproxyapi-laptop.yaml`.

**Goal:** CLIProxyAPI (CPA) and its Oh My CPA (OMC) dashboard run under Docker Desktop, on `127.0.0.1` only, with the Mac's own Claude logins. Claude Code on the Mac can then use CPA as its API endpoint.

## Rules

- **Secrets:** never print `~/.cliproxyapi/*.env`, `config.yaml`, `auths/*.json` or any key. Print key names (`sed 's/=.*//'`), counts or lengths only. Hand a key to the user with `pbcopy`, never in the transcript.
- **Shell state:** variables do not survive between tool calls. Run each code block below as **one** command.
- **Requests:** every request to Claude in this runbook is one deliberate call. No loops, retries or load tests.
- **Stop on surprises:** if a check's output differs from **Expected**, stop and report it, apart from the contingencies written here.
- **`[USER]` steps:** the user does these. Tell them exactly what to do and wait.
- **Do not edit `~/.claude/settings.json`** until Step 8 and the user's answer there. A broken proxy would break this very session.

## Step 0: Preconditions

```bash
uname -m; docker version --format 'docker {{.Server.Version}}'; docker compose version --short; openssl version
lsof -nP -iTCP:8317 -iTCP:8318 -sTCP:LISTEN | tail -n +2 | wc -l | sed 's/^ */listeners on 8317\/8318: /'
ls -d ~/.cliproxyapi 2>&1
```
Expected:
- `arm64` (or `x86_64`; both images ship both);
- a Docker server version (if not, ask the user to start Docker Desktop);
- compose `2.x`;
- `listeners on 8317/8318: 0`;
- `No such file or directory`.

If `~/.cliproxyapi` exists, stop and ask the user.

## Step 1: Fetch the stack file

```bash
umask 077; mkdir -p ~/.cliproxyapi && cd ~/.cliproxyapi && curl -fsSL https://raw.githubusercontent.com/salekseev/stacks/master/stacks/cliproxyapi-laptop.yaml -o cliproxyapi-laptop.yaml && grep -E '^name:|image:' cliproxyapi-laptop.yaml
```
Expected: `name: cliproxyapi-laptop`, `eceasy/cli-proxy-api:v…`, `wiziscool/oh-my-cpa:…`.

## Step 2: Directories and secret env files

```bash
umask 077; cd ~/.cliproxyapi && mkdir -p cliproxyapi/auths data logs omc
MK=$(openssl rand -hex 32); MASTER=$(openssl rand -hex 32)
printf 'MANAGEMENT_PASSWORD=%s\n' "$MK" > cliproxyapi.env
printf 'OMCPA_CPA_MANAGEMENT_KEY=%s\nOMCPA_MASTER_KEY=%s\n' "$MK" "$MASTER" > omc.env
unset MK MASTER
ls -ld . cliproxyapi cliproxyapi/auths data logs omc | awk '{print $1, $NF}'; ls -l *.env | awk '{print $1, $NF}'; sed 's/=.*//' cliproxyapi.env omc.env
```
Expected: every directory `drwx------`, both env files `-rw-------`, then the key names `MANAGEMENT_PASSWORD`, `OMCPA_CPA_MANAGEMENT_KEY`, `OMCPA_MASTER_KEY`. CPA and OMC share the management key; CPA never sees the master key.

## Step 3: CPA's config

These settings match silverstone's CPA for Claude. Antigravity, Groq and plugins are left out. CPA generates `server.server-id` on first start. The heredoc is unquoted so that `$KEY` expands; the config has no other `$`.

```bash
umask 077; KEY="cpa-laptop-$(openssl rand -hex 24)"
cat > ~/.cliproxyapi/cliproxyapi/config.yaml <<EOF
config-version: 8
server:
  host: ""
  port: 8317
  discovery:
    enabled: false
  kv-store:
    path: /var/lib/cliproxyapi/kv.db
management:
  # OMC reaches CPA from another container.
  allow-remote: true
  # Empty on purpose: MANAGEMENT_PASSWORD (cliproxyapi.env) supplies the key.
  secret-key: ""
  # OMC is the UI; no runtime panel download from GitHub.
  disable-control-panel: true
  disable-auto-update-panel: true
access:
  api-keys:
    # Claude Code on this Mac.
    - "$KEY"
routing:
  strategy: "weighted-round-robin"
  session-affinity: true
oauth:
  auth-dir: /etc/cliproxyapi/auths
  excluded-models:
    claude:
      - "claude-sonnet-4-5-20250929"
      - "claude-opus-4-5-20251101"
      - "claude-opus-4-1-20250805"
      - "claude-opus-4-20250514"
      - "claude-sonnet-4-20250514"
      - "claude-3-7-sonnet-20250219"
      - "claude-3-5-haiku-20241022"
      - "claude-haiku-4-5-20251001"
observability:
  logs:
    debug: false
    logging-to-file: true
    request-log: false
  usage:
    # Feeds the OMC usage collector.
    usage-statistics-enabled: true
upstream:
  claude:
    header-defaults:
      timezone: "America/New_York"
      stabilize-device-profile: true
EOF
unset KEY
F=~/.cliproxyapi/cliproxyapi/config.yaml; ls -l $F | awk '{print $1}'; grep -cE '^    - "cpa-laptop-[0-9a-f]{48}"$' $F; grep -E '^[a-z-]+:' $F | tr '\n' ' '; echo
```
Expected: `-rw-------`, `1`, then `config-version: 8 server: management: access: routing: oauth: observability: upstream:`.

## Step 4: Start it

```bash
cd ~/.cliproxyapi && docker compose -f cliproxyapi-laptop.yaml config --quiet && docker compose -f cliproxyapi-laptop.yaml up -d --wait --wait-timeout 300; docker compose -f cliproxyapi-laptop.yaml ps --format '{{.Name}} {{.Status}}'
```
Expected: `cliproxyapi Up … (healthy)` and `cliproxyapi-omc Up … (healthy)`. OMC can take up to about 3 minutes.

## Step 5: Checks

```bash
echo "CPA /healthz: $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8317/healthz)"
echo "OMC /api/healthz: $(curl -s http://127.0.0.1:8318/api/healthz | head -c 80)"
lsof -nP -iTCP:8317 -iTCP:8318 -sTCP:LISTEN | awk 'NR>1 {print $9}' | sort -u
ls -ln ~/.cliproxyapi/data ~/.cliproxyapi/omc | awk 'NR>1 && NF>8 {print $3, $NF}'; echo "my uid: $(id -u)"
grep -ciE '"level":"(error|fatal)"|\[(error|fatal) *\]' ~/.cliproxyapi/logs/main.log | sed 's/^/CPA error lines: /'
echo "container TLS to api.anthropic.com: $(docker run --rm curlimages/curl:8.17.0 -sS -o /dev/null -m 10 -w '%{http_code}' https://api.anthropic.com/ 2>&1 | tail -1)"
```
Expected:
- `CPA /healthz: 200`;
- an OMC answer mentioning `ok`;
- listeners only on `127.0.0.1:8317` and `127.0.0.1:8318`;
- `kv.db` and an `oh-my-cpa` database, owned by your uid. This confirms Docker Desktop writes bind mounts as the Mac user;
- `CPA error lines: 0`;
- an HTTP code (for example `404`) for the TLS check.

**If the TLS check prints a certificate error,** the work network inspects TLS, and CPA will fail the same way. Do this once:
1. Build a CA bundle from the Mac's keychains:
   ```bash
   cd ~/.cliproxyapi && { security find-certificate -a -p /System/Library/Keychains/SystemRootCertificates.keychain; security find-certificate -a -p /Library/Keychains/System.keychain; } > ca-bundle.pem && grep -c 'BEGIN CERTIFICATE' ca-bundle.pem
   ```
2. Create `~/.cliproxyapi/tls.override.yaml`:
   ```yaml
   services:
     cliproxyapi:
       environment:
         SSL_CERT_FILE: /etc/ssl/ca-bundle.pem
       volumes:
         - ${HOME}/.cliproxyapi/ca-bundle.pem:/etc/ssl/ca-bundle.pem:ro
   ```
3. From then on, use `-f cliproxyapi-laptop.yaml -f tls.override.yaml` in every compose command. Re-run Step 4 with both files.
4. Re-check: `docker run --rm -v ~/.cliproxyapi/ca-bundle.pem:/ca.pem:ro curlimages/curl:8.17.0 --cacert /ca.pem -sS -o /dev/null -w '%{http_code}\n' https://api.anthropic.com/` should print an HTTP code.

Tell the user that this override exists.

## Step 6: OMC login and policy `[USER]`

Put the management key on the clipboard:
```bash
sed -n 's/^OMCPA_CPA_MANAGEMENT_KEY=//p' ~/.cliproxyapi/omc.env | tr -d '\n' | pbcopy && echo "management key copied to the clipboard"
```
Tell the user:
1. Open exactly `http://127.0.0.1:8318`, paste the key into OMC's login, and save it in 1Password as "cliproxyapi laptop management key".
2. Set the same policy as on silverstone:
   - **OAuth management → Warmup settings:** no tasks.
   - **Plugins:** install none.
   - **Agent page:** don't select a model.
   - **System Information:** no update action should be offered.

Then check that OMC did not rewrite the management settings:
```bash
grep -nE '^\s*(secret-key|allow-remote|disable-control-panel|usage-statistics-enabled):' ~/.cliproxyapi/cliproxyapi/config.yaml
```
Expected: `secret-key: ""` (or a hash, never a plaintext key), `allow-remote: true`, `disable-control-panel: true`, `usage-statistics-enabled: true`.

## Step 7: Claude login `[USER]`

Tell the user:
1. In OMC, go to **OAuth management → Claude** and start a login.
2. Open the URL OMC shows and approve with the work Claude account.
3. The browser lands on `http://localhost:54545/callback?...` and fails to load. That is expected: no port is published for it. Copy the **full URL from the address bar**, paste it into OMC's callback field and submit.
4. OMC should show the credential as active.

For more Claude accounts, the user repeats steps 1–4. Then:
```bash
ls ~/.cliproxyapi/cliproxyapi/auths | sed -E 's/^([a-z]+)-.*/\1/' | sort | uniq -c; ls -l ~/.cliproxyapi/cliproxyapi/auths | awk 'NR>1 {print $1}' | sort -u
```
Expected: `1 claude` (or one per account), each `-rw-------`.

**If OMC has no callback field or the paste fails,** have the user run the CLI login **in their own terminal**. Its callback server listens on all interfaces inside the container, so the published port reaches it:
```bash
cd ~/.cliproxyapi && docker compose -f cliproxyapi-laptop.yaml run --rm --no-deps -p 127.0.0.1:54545:54545 --entrypoint /CLIProxyAPI/CLIProxyAPI cliproxyapi -config /etc/cliproxyapi/config.yaml -claude-login -no-browser
```
They open the printed URL, approve, and the command exits once the login is saved. Then repeat the `ls` check above.

## Step 8: One request, then wire Claude Code

List the models with the client key, then send one completion:
```bash
F=~/.cliproxyapi/cliproxyapi/config.yaml; K=$(sed -n 's/^    - "\(cpa-laptop-[0-9a-f]*\)"$/\1/p' $F)
curl -s -H "Authorization: Bearer $K" http://127.0.0.1:8317/v1/models | python3 -c 'import json,sys; print("\n".join(sorted(m["id"] for m in json.load(sys.stdin)["data"])))'; unset K
```
Expected: Claude model ids, none of the eight excluded in Step 3. Pick the smallest current model (a `haiku`, else a `sonnet`) as `<MODEL>`:
```bash
F=~/.cliproxyapi/cliproxyapi/config.yaml; K=$(sed -n 's/^    - "\(cpa-laptop-[0-9a-f]*\)"$/\1/p' $F)
curl -s http://127.0.0.1:8317/v1/messages -H "Authorization: Bearer $K" -H 'anthropic-version: 2023-06-01' -H 'content-type: application/json' -d '{"model":"<MODEL>","max_tokens":16,"messages":[{"role":"user","content":"Reply with the single word: pong"}]}' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r.get("content", r))'; unset K
```
Expected: a text block containing `pong`. In OMC, Request Events shows it on the Claude credential.

Then ask the user how Claude Code should use CPA, and do only what they pick:
- **A. A `claude-cpa` command (recommended on a work laptop).** Plain `claude` stays as it is, so it still works if Docker is down. Append to `~/.zshrc`:
  ```bash
  claude-cpa() { ANTHROPIC_BASE_URL=http://127.0.0.1:8317 ANTHROPIC_AUTH_TOKEN="$(sed -n 's/^    - "\(cpa-laptop-[0-9a-f]*\)"$/\1/p' ~/.cliproxyapi/cliproxyapi/config.yaml)" command claude "$@"; }
  ```
- **B. Every `claude` session.** In `~/.claude/settings.json`, add `"ANTHROPIC_BASE_URL": "http://127.0.0.1:8317"` and `"ANTHROPIC_AUTH_TOKEN": "<the key>"` to the `env` object. Insert the key with a script that reads it from `config.yaml`, without printing it. Keep every other setting.

If an organization-managed Claude Code policy (`/Library/Application Support/ClaudeCode/managed-settings.json`) sets these variables or the login method, it wins. Report that instead of fighting it.

## Step 9: Survive reboots `[USER]`

Tell the user to turn on **Docker Desktop → Settings → General → "Start Docker Desktop when you sign in to your computer"**. The containers use `restart: unless-stopped`, so they come back with Docker Desktop.

## Report back

Summarize for the user, without secrets:
- the image versions running;
- each check's result;
- the Claude credentials count;
- the `pong` result;
- which Claude Code wiring they chose;
- whether the TLS override was needed.

## Later: updates and removal

- **Update,** after a Renovate PR bumps `stacks/cliproxyapi-laptop.yaml` on master:
  ```bash
  cd ~/.cliproxyapi && curl -fsSL https://raw.githubusercontent.com/salekseev/stacks/master/stacks/cliproxyapi-laptop.yaml -o cliproxyapi-laptop.yaml && docker compose -f cliproxyapi-laptop.yaml pull && docker compose -f cliproxyapi-laptop.yaml up -d --wait
  ```
  Add `-f tls.override.yaml` if it exists.
- **Remove:**
  1. `cd ~/.cliproxyapi && docker compose -f cliproxyapi-laptop.yaml down`, then `rm -rf ~/.cliproxyapi`.
  2. Undo the Step 8 wiring.
  3. Optionally, sign the CPA session out in the Claude account's settings.
