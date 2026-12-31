# Renovate Configuration

Renovate bot manages Docker image updates automatically.

## Schedule
- Runs before 4am on Mondays
- Max 5 concurrent PRs

## Update Strategy
- **Minor, patch, and digest updates**: Grouped into a single `"Minor updates"` PR and auto-merged with labels `dependencies`, `renovate`, `automerge` (includes `crw` + browser sidecars, `searxng`, and all other digest-pinned rolling/base images)
- **Major updates**: Individual PRs (`groupName: null`) for manual review
- **Separate auto-merged PRs**: `n8n-io/nod` (minor/patch) and `ghcr.io/soju06/codex-lb` (minor/patch/digest) stay in their own PRs so custom image build or patch-apply failures do not block `"Minor updates"`
- **Manual-review exceptions (`automerge: false`)**: `hermes`, `hindsight`, `cliproxyapi` (dedicated groups), plus `ghcr.io/salekseev/duowave-gateway`, `evilfreelancer/gigaam-server` and `rustfs/rustfs` (individual PRs with `groupName: null`)

## Special Rules
- Rolling tags (`latest`, `plexpass`, `nvidia`): Renovate pins digests to track underlying image changes
- hotio images (`ghcr.io/hotio/**`): Version extracted from `release-v?<version>` prefix
- `text-embeddings-inference`: Version extracted from `<compute-capability>-<version>` prefix
- Manages files matching `/stacks/.+\.ya?ml$/`
- Assignee: @salekseev
