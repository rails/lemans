# Example lemans extensions

From the lemans checkout, load extensions with `-r` before `run`. Select them with `--agent` and `--backend`.

```sh
lemans -r ./examples/unikraft.rb -r ./examples/claude-code.rb run \
  --bench ./my-bench --backend unikraft --agent claude-code --model claude-sonnet-5-5
```

## Backends

- [Unikraft Cloud](unikraft.rb) runs Linux microVMs with the [Unikraft Cloud Ruby SDK](https://github.com/unikraft-cloud/ruby-sdk). Include `unikraft-cloud` in your bundle and set `UNIKRAFT_API_KEY` or `UKC_TOKEN`. Dockerfile builds also need the `unikraft` CLI and local BuildKit.
- [Apple Container](apple-container.rb) runs Linux VMs on macOS.

## Agents

- [Codex](codex.rb) uses **host** placement with Docker or Daytona. If `codex-exec-server` is missing, the adapter uses `curl`, `tar` and `gzip` in the sandbox to install the release matching the host CLI. On the host, run `codex -c 'cli_auth_credentials_store="file"' login` or point `LEMANS_CODEX_AUTH_FILE` at a writable login file. If the file is missing, Codex uses `OPENAI_API_KEY`.
- [Claude Code](claude-code.rb) needs `bubblewrap` and `socat` in the task image. Set `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY` on the host.
- [Antigravity](antigravity.rb) needs GNU `find`, `setpriv` and `unshare` in the task image, with unprivileged user namespaces enabled. On the host, sign in with `agy` or set `GEMINI_API_KEY`.

Claude Code and Antigravity use **executor** placement and currently require Unikraft because their sandboxes cannot run inside the built-in Docker or Daytona setups.
