# frozen_string_literal: true

require "json"
require "open3"
require "shellwords"
require "timeout"
require "tmpdir"

class CodexAgent < Lemans::Agent
  NAME = "codex"

  def self.recoverable? = true

  def initialize(...)
    super
    auth_file = File.expand_path(ENV["LEMANS_CODEX_AUTH_FILE"] || File.join(ENV.fetch("CODEX_HOME", "~/.codex"), "auth.json"))
    if File.exist?(auth_file)
      @auth_file = auth_file
    else
      @api_key = ENV["OPENAI_API_KEY"]
      if @api_key.to_s.strip.empty?
        raise Lemans::ConfigError, "codex: run codex -c 'cli_auth_credentials_store=\"file\"' login on the host " \
                                   "(expected #{auth_file}) or export OPENAI_API_KEY"
      end
    end
  end

  def install(_task, environment)
    output, status = Open3.capture2e("codex", "--version")
    raise Lemans::ConfigError, "codex: host CLI unavailable: #{output}" unless status.success?

    @version = output.lines.last.to_s.strip.delete_prefix("codex-cli ")
    @executor = environment.exec!(<<~SH, timeout: 300).output.strip
      set -e -o pipefail
      export PATH="$HOME/.local/bin:$PATH"
      if ! command -v codex-exec-server >/dev/null; then
        version=#{Shellwords.escape(@version)}
        asset="codex-exec-server-$(uname -m)-unknown-linux-musl"
        mkdir -p "$HOME/.local/bin"
        tmp=$(mktemp "$HOME/.local/bin/.codex-exec-server.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        curl -fsSL "https://github.com/openai/codex/releases/download/rust-v$version/$asset.tar.gz" | tar -xzO "$asset" > "$tmp"
        chmod 755 "$tmp"
        mv "$tmp" "$HOME/.local/bin/codex-exec-server"
      fi
      command -v codex-exec-server
    SH
    version = environment.exec!("#{Shellwords.escape(@executor)} --version").output.strip.delete_prefix("codex-exec-server ")
    raise Lemans::ConfigError, "#{NAME}: executor #{version} does not match host #{@version}" unless version == @version
  rescue Errno::ENOENT
    raise Lemans::ConfigError, "#{NAME}: install codex on the lemans host"
  end

  def run_on_host(task, environment, history: nil)
    Dir.mktmpdir("lemans-codex-") do |dir|
      home = File.join(dir, "home")
      cwd = File.join(dir, "workspace")
      Dir.mkdir(home, 0o700)
      Dir.mkdir(cwd)
      history = Rollout.restore(home, history) if history
      remaining = timeout - history&.dig("timing", "host_elapsed_seconds").to_f if timeout.positive?
      if remaining && remaining <= 0
        return response_for(history.except("session_id", "outcome", "error", "status", "usage"), timed_out: true)
      end
      if @auth_file
        File.symlink(@auth_file, File.join(home, "auth.json"))
        File.symlink(File.join(File.dirname(@auth_file), "auth.lock"), File.join(home, "auth.lock"))
      else
        File.write(File.join(home, "auth.json"), JSON.generate(OPENAI_API_KEY: @api_key), perm: 0o600)
      end
      with_executor(environment) do |argv, env: {}|
        config = <<~TOML
          include_local = false
          default = "task"
          [[environments]]
          id = "task"
          program = #{JSON.generate(argv.first)}
          args = #{JSON.generate(argv.drop(1))}
        TOML
        File.write(File.join(home, "environments.toml"), config, perm: 0o600)
        RPCSession.open(%w[codex app-server -c cli_auth_credentials_store="file" --listen stdio://], cwd:,
                        env: env.merge("CODEX_HOME" => home, "CODEX_EXEC_SERVER_URL" => nil, "OPENAI_API_KEY" => nil)) do |client|
          Timeout.timeout(remaining, Lemans::InfrastructureError, "codex: initialization timed out") do
            client.request("initialize", clientInfo: { name: "lemans", version: Lemans::VERSION },
                                         capabilities: { experimentalApi: true })
            client.notify("initialized")
          end
          run_turn(task, client, home:, cwd:, transport: argv.first, history:, remaining:)
        end
      end
    end
  end

  private

  def validate_profile
    raise Lemans::ConfigError, "#{name} does not support #{placement} placement" unless placement == "host"

    limits = []
    limits << "agent.step_limit" if profile.step_limit&.positive?
    limits << "agent.exec_timeout" if profile.exec_timeout&.positive?
    limits << "agent.max_output_tokens" if profile.max_output_tokens&.positive?
    # Cost estimates are available only after Codex exits, so they cannot enforce a budget.
    limits << "agent.cost_limit" if profile.cost_limit
    warn "#{name} plugin does not support #{limits.join(", ")} during execution." unless limits.empty?
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def with_executor(environment, &block)
    command = [ @executor, "--listen", "stdio" ]
    return environment.with_stdio_command(*command, &block) if environment.respond_to?(:with_stdio_command)

    case environment
    when Lemans::Environments::Docker
      yield [ "docker", *environment.exec_argv(*command, interactive: true) ]
    when Lemans::Environments::Daytona
      sandbox = environment.sandbox
      access = sandbox.create_ssh_access((timeout / 60.0).ceil + 5)
      begin
        executable, *args = Shellwords.split(access.ssh_command)
        raise Lemans::InfrastructureError, "daytona: expected an ssh command" unless executable == "ssh"

        yield [ "ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                "-o", "StrictHostKeyChecking=accept-new", "-o", "ForwardAgent=no",
                *args, command.shelljoin ]
      ensure
        begin
          sandbox.revoke_ssh_access(access.token)
        rescue *Lemans::Environments::Daytona::Retries::SDK_ERRORS
          warn "lemans: could not revoke the temporary Daytona SSH token before sandbox teardown"
        end
      end
    else
      raise Lemans::ConfigError, "#{NAME}: requires Docker, Daytona, or a backend with a stdio transport"
    end
  end

  def run_turn(task, client, home:, cwd:, transport:, history:, remaining:)
    name, effort = model.to_s.split("#", 2)
    rpc_usage = history&.fetch("rpc_usage", nil)
    terminal = nil
    session_id = history&.fetch("thread_id")
    error = nil
    timed_out = false
    elapsed = nil
    started = monotonic
    begin
      Timeout.timeout(remaining) do
        settings = { cwd:, approvalPolicy: "never", sandbox: "danger-full-access", model: name, config: { model_reasoning_effort: effort }.compact }
        environments = [ { environmentId: "task", cwd: task.environment.workdir } ]
        if history
          client.request("thread/resume", **settings, threadId: session_id, excludeTurns: true)
          prompt = "Continue the interrupted task in the new sandbox. The saved workspace patch has been applied. " \
                   "Check what is present and recreate any missing local state you need."
        else
          thread = client.request("thread/start", **settings, environments:)
          session_id = thread.fetch("thread").fetch("id")
          prompt = task.instruction
        end
        turn = client.request("turn/start", threadId: session_id, environments:, input: [ { type: "text", text: prompt } ])
        turn_id = turn.fetch("turn").fetch("id")
        loop do
          message = client.read
          next unless message.dig("params", "threadId") == session_id

          if message["method"] == "thread/tokenUsage/updated" && message.dig("params", "turnId") == turn_id
            rpc_usage = message.dig("params", "tokenUsage", "total")
          end
          if message["method"] == "turn/completed" && message.dig("params", "turn", "id") == turn_id
            terminal = message.dig("params", "turn")
            break
          end
        end
      end
      elapsed = monotonic - started
    rescue Timeout::Error
      timed_out = true
    rescue Lemans::InfrastructureError => e
      error = e.message
    ensure
      client.close
    end
    elapsed ||= monotonic - started
    error ||= terminal&.dig("error", "message") || "turn did not complete" unless timed_out || terminal&.fetch("status") == "completed"
    rollouts = Rollout.collect(home, session_id)
    if history && terminal&.fetch("status") == "completed"
      recorded = rollouts.fetch(session_id, []).any? { it["type"] == "token_usage_record" && it.dig("payload", "turn_id") == terminal.fetch("id") }
      error = "missing host-recorded usage for recovered turn" unless recorded
    end
    prices = history ? history.fetch("pricing").dup : {}
    models = [ name ] | rollout_models(rollouts)
    models -= [ name ] | rollout_models(history.fetch("rollouts")) if history
    models.each { |id| prices[id] = model_price(id) }
    elapsed += history.dig("timing", "host_elapsed_seconds") if history
    timing = { transport:, host_elapsed_seconds: elapsed, codex_turn_seconds: terminal&.fetch("durationMs", nil)&.fdiv(1000) }.compact
    result = {
      "thread_id" => session_id, "version" => @version, "adapter_version" => Lemans::VERSION, "model" => model,
      "instruction" => history ? history.fetch("instruction") : task.instruction, "status" => terminal&.fetch("status"), "timing" => timing,
      "rollouts" => rollouts, "pricing" => prices.compact, "rpc_usage" => rpc_usage
    }.compact
    response_for(result, timed_out:, error:)
  end

  def rollout_models(rollouts)
    rollouts.values.flat_map { |records| records.filter_map { it.dig("payload", "model") if it["type"] == "turn_context" } }
  end

  def response_for(result, timed_out:, error: nil)
    trajectory = Trajectory.new(result)
    usage = trajectory.usage
    error ||= "missing host-recorded usage or trajectory" unless timed_out || usage
    outcome = Lemans::Result::Outcome.new(timed_out ? :agent_timeout : :completed) unless error
    result["outcome"] = error ? "agent_error" : outcome.status.to_s
    result["error"] = error if error
    result["usage"] = usage.as_json if usage
    Response.new(outcome:, error:, usage:, trajectory:, raw_result: result)
  end

  # Trial assigns the ATIF session ID before saving the raw result.
  class Response < Lemans::Agent::Response
    def raw_result = JSON.generate(super.merge("session_id" => trajectory.session_id))
  end

  def model_price(model)
    info = RubyLLM.models.find(model, provider: "openai")
    input = info.price(:input)
    output = info.price(:output)
    return unless input.is_a?(Numeric) && output.is_a?(Numeric)

    { "input" => input, "output" => output, "cache_read" => info.price(:cache_read) || input,
      "cache_write" => info.price(:cache_write) || input, "priced_as" => "#{info.provider}/#{info.id}",
      "registry" => Miniswen.registry_revision }
  rescue RubyLLM::ModelNotFoundError
    nil
  end
end

require_relative "codex/rpc_session"
require_relative "codex/rollout"
require_relative "codex/trajectory"

Lemans::Agents.register(CodexAgent::NAME, CodexAgent)
