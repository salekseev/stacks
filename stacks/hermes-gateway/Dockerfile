# Hermes gateway with the 1Password CLI, Hindsight client, and Firecrawl SDK baked in.
# - op: hermes-gateway runs `op` itself (secrets.onepassword resolves op:// references in the gateway
#   process) and Hermes never installs it, so it is copied from the official image.
# - hindsight-client: the hindsight memory plugin (/opt/data/plugins/hindsight) imports it, and the
#   v0.23+ base image no longer ships it.
# - firecrawl-py: Hermes v1.0+ omits the `firecrawl` extra from its Docker image, and
#   HERMES_DISABLE_LAZY_INSTALLS=1 + a root-owned venv stop lazy installs at runtime. Initially
#   pinned to the version declared in nousresearch/hermes-agent's pyproject.toml; tracked via Renovate.
# The base image sets a 3-day uv release cooldown, so pinned releases must be older than three days.
# Published as ghcr.io/salekseev/hermes-gateway:<hermes>-op<op>-hs<hs>-fc<fc> by
# .github/workflows/hermes-gateway-image.yml; all four versions are read from the lines below.
# op needs session files in TMPDIR to be mode 600: see stacks/AGENTS.md (ACL on cache/scratch).
FROM nousresearch/hermes-agent:v1.0.7
COPY --from=1password/op:2.44.0 /usr/local/bin/op /usr/local/bin/op
RUN uv="$(ls /opt/hermes/tools/uv-*/uv | head -n1)" \
 && "$uv" pip install --no-cache --python /opt/hermes/.venv/bin/python \
      hindsight-client==1.3.2 \
      firecrawl-py==4.62.0
