# Example lemans extensions

Load extensions with `-r` before `run`. Select them with `--agent` and `--backend`.

```sh
lemans -r ./unikraft.rb -r ./claude-code.rb run \
  --bench ./my-bench --backend unikraft --agent claude-code --model claude-sonnet-5-5
```

With an installed lemans gem, you can load existing examples this way:
```sh
lemans -r $(gem contents lemans --show-install-dir)/examples/unikraft.rb ...
```

## Backends

- [Apple Container](apple-container.rb) runs local Linux microVMs on macOS.
- [Unikraft Cloud](unikraft.rb) runs Linux microVMs with the [Unikraft Cloud Ruby SDK](https://github.com/unikraft-cloud/ruby-sdk). Include `unikraft-cloud` in your bundle and set `UNIKRAFT_API_KEY` or `UKC_TOKEN`. Dockerfile builds also need the `unikraft` CLI and local BuildKit.
- [Daytona](daytona.rb) runs Linux microVMs on Daytona v2. Set `DAYTONA_API_KEY` or `DAYTONA_TOKEN` to your project API key. For JWT authentication, set `DAYTONA_JWT_TOKEN` and `DAYTONA_PROJECT_ID`. There's also a [remote launcher](daytona/lemans-remote) that schedules runs and retrieves their results. You can run it with `$(gem contents lemans --show-install-dir)/examples/daytona/lemans-remote`.


## Agents

- [Codex](codex.rb) needs `bubblewrap` in the task image. To authenticate, use `codex -c 'cli_auth_credentials_store="file"' login` on the host. The plugin reads `$CODEX_HOME/auth.json` (default `~/.codex/auth.json`) or `LEMANS_CODEX_AUTH_FILE`. The executor gets an access-token snapshot. Refresh the host login when it expires. You could also use it with `OPENAI_API_KEY` if you don't want to use a subscription.
- [Claude Code](claude-code.rb) needs `bubblewrap` and `socat` in the task image. Set `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY` on the host.
- [Antigravity](antigravity.rb) needs GNU `find`, `setpriv` and `unshare` in the task image, with unprivileged user namespaces enabled. On the host, sign in with `agy` or set `GEMINI_API_KEY`.

All three plugins record `billed_cost_usd` as `0.0` for runs covered by a subscription and report the API price equivalent as `estimated_cost_usd` when pricing and usage are available. ATIF uses the billed amount for `metrics.cost_usd` and `final_metrics.total_cost_usd`, falling back to the estimate when the charge is unknown. Both metrics objects include `extra.estimated_cost_usd` when an estimate is available.
