# Security and privacy

Never include secrets or private conversation data in a public issue. For a
vulnerability, use the repository's private vulnerability-reporting feature
when enabled, or contact the maintainer through their GitHub profile to request
a private channel before sending details.

Pidgy stores imported messages on this Mac. AI runs through the user's own
Claude Code or Codex CLI: the context needed for a feature is passed to that
CLI, which sends it to Anthropic or OpenAI under the user's own sign-in. Pidgy
stores no AI credential. The README lists network destinations. Local-first
storage does not mean AI inference is offline.

Agent calls run headless in an empty scratch directory with built-in tools,
hooks, MCP servers and project instructions disabled, and with API-key
environment variables removed. Agent output is treated as untrusted text.
Reading Claude Code / Codex session history is opt-in per agent; only user
prompts and the agent's final replies are read, never tool output.

Local config files, caches, databases, evaluation snapshots, and distribution
artifacts must stay outside public source archives. `scripts/prepare_open_source.py`
creates a fresh, audited source snapshot without the private Git history.
Making an existing repository public exposes its entire reachable history;
an archive audit is not authorization to publish that history.
