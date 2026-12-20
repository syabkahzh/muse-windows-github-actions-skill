# Muse skill: Windows on GitHub Actions

A skill for Muse (and any agent that reads `SKILL.md` files) to run a
Windows workload on a free GitHub Actions `windows-latest` runner,
controlled entirely via CLI/API: dispatch a workflow, install portable
or silent-install software, run GUI or headless jobs, take clean
screenshots without popups/tooltips, and download artifacts.

- `SKILL.md` — the skill itself: runner facts, install patterns,
  headless vs GUI, clean-screenshot rules, verification habits, limits.
- `examples/windows-workload.yml` — a minimal dispatchable workflow:
  runner specs, portable-tool download/extract, headless smoke test,
  desktop screenshot, artifact upload.

Standard `windows-latest` runners are free and unlimited on public
repositories (4 vCPU, 16 GB RAM, 14 GB SSD, Windows Server 2025).
Private repositories get a smaller machine and Windows minutes burn at
a 2x multiplier. See `SKILL.md` for details and limits.

## ChatGPT MCP broker (owner Mac)

A persistent broker on the owner's Mac exposes this repo to ChatGPT as a
custom MCP connector. Runners stay ephemeral: the broker only dispatches
`workflow_dispatch` runs and polls them; it never opens SSH/RDP to a
runner and there is no arbitrary-shell tool.

- MCP URL: `https://lume-mac.tail813103.ts.net:10000/win-mcp`
  (Tailscale Funnel path -> `127.0.0.1:18084/mcp` on the Mac)
- Auth: API-key header `Authorization: Bearer <secret>`; the secret
  lives only on the Mac (`~/.local/share/win-mcp/secret.txt`, mode 600)
  and is entered in ChatGPT's connector form. Never commit it.
- Tools: `broker_info`, `list_workflows`, `dispatch_workflow`,
  `dispatch_smoke`, `list_runs`, `get_run`, `wait_run`, `list_jobs`,
  `get_job_logs`, `cancel_run`, `list_artifacts`,
  `get_artifact_download_url`. Only allowlisted workflows with
  validated inputs may be dispatched.
- `.github/workflows/windows-mcp.yml` modes: `specs`, `buildtools`,
  `opencode-install` (pinned OpenCode v2.6.6, SHA-256 verified),
  `opencode-run` (same install plus one headless task; needs the repo
  secret `OPENCODE_API_KEY`, skipped cleanly when unset), and
  `pikachu-probe` (pinned Pikachu v0.1.0 source build probe; upstream
  ships no Windows binary). Model keys belong in repo secrets only.
- Bounded interactive sessions: the broker's `session_*` MCP tools
  dispatch `.github/workflows/windows-session.yml`, whose runner polls
  the broker outbound (OIDC-bound join, per-session short-lived token)
  for sequential PowerShell exec, workspace file read/write,
  screenshots, and OpenCode agent runs on the same runner — with idle
  and hard deadlines, explicit finish/cancel, and no inbound ports.
  Session transcripts stay between runner and broker; only a counts
  summary is uploaded as an artifact. See
  `scripts/session-agent.ps1`.

MIT licensed.
