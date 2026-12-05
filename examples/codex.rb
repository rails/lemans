# frozen_string_literal: true

require "json"
require "open3"
require "shellwords"
require "timeout"
require "tmpdir"

class CodexAgent < Lemans::Agent
  NAME = "codex"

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
    @executor = environment.exec!("export PATH=$HOME/.local/bin:$PATH; command -v codex-exec-server").output.strip
    version = environment.exec!("#{Shellwords.escape(@executor)} --version").output.strip.delete_prefix("codex-exec-server ")
    raise Lemans::ConfigError, "#{NAME}: executor #{version} does not match host #{@version}" unless version == @version
  rescue Errno::ENOENT
    raise Lemans::ConfigError, "#{NAME}: install codex on the lemans host"
  end

  def run_on_host(task, environment, history: nil)
    raise Lemans::ConfigError, "#{NAME}: recovery is unsupported" if history

    Dir.mktmpdir("lemans-codex-") do |dir|
      home = File.join(dir, "home")
      cwd = File.join(dir, "workspace")
      Dir.mkdir(home, 0o700)
      Dir.mkdir(cwd)
      if @auth_file
        File.symlink(@auth_file, File.join(home, "auth.json"))
        File.symlink(File.join(File.dirname(@auth_file), "auth.lock"), File.join(home, "auth.lock"))
      else
        File.write(File.join(home, "auth.json"), JSON.generate(OPENAI_API_KEY: @api_key), perm: 0o600)
      end
      with_executor(environment) do |argv|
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
                        env: { "CODEX_HOME" => home, "CODEX_EXEC_SERVER_URL" => nil, "OPENAI_API_KEY" => nil }) do |client|
          Timeout.timeout(timeout, Lemans::InfrastructureError, "codex: initialization timed out") do
            client.request("initialize", clientInfo: { name: "lemans", version: Lemans::VERSION },
                                         capabilities: { experimentalApi: true })
            client.notify("initialized")
          end
          run_turn(task, client, home:, cwd:, transport: argv.first)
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
    warn "codex: cannot enforce #{limits.join(", ")} during a turn" unless limits.empty?
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def with_executor(environment)
    command = [ @executor, "--listen", "stdio" ]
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
      raise Lemans::ConfigError, "#{NAME}: requires Docker or Daytona"
    end
  end

  def run_turn(task, client, home:, cwd:, transport:)
    name, effort = model.to_s.split("#", 2)
    events = []
    terminal = nil
    session_id = nil
    error = nil
    timed_out = false
    elapsed = nil
    started = monotonic
    begin
      Timeout.timeout(timeout) do
        thread = client.request("thread/start", cwd:, approvalPolicy: "never", sandbox: "danger-full-access",
                                model: name, config: { model_reasoning_effort: effort }.compact,
                                environments: [ { environmentId: "task", cwd: task.environment.workdir } ])
        session_id = thread.fetch("thread").fetch("id")
        client.request("turn/start", threadId: session_id, input: [ { type: "text", text: task.instruction } ])
        loop do
          message = client.read
          next unless message.dig("params", "threadId") == session_id

          events << message if %w[item/started item/completed thread/tokenUsage/updated].include?(message["method"])
          if message["method"] == "turn/completed"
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
    rollout = Dir[File.join(home, "sessions", "**", "*#{session_id}*.jsonl")].first if session_id
    raw = File.binread(rollout) if rollout
    tokens, calls = rollout_usage(raw)
    if !tokens && (total = events.reverse.find { it["method"] == "thread/tokenUsage/updated" }&.dig("params", "tokenUsage", "total"))
      tokens = total.transform_keys { snake_case(it) }
    end
    usage = usage_for(tokens, steps: calls.to_i)
    error ||= terminal&.dig("error", "message") || "turn did not complete" unless timed_out || terminal&.fetch("status") == "completed"
    error ||= "missing host-recorded usage or trajectory" unless timed_out || (tokens && calls && raw)
    exit_code = error ? 1 : 0
    exit_code = 124 if timed_out
    items = events.filter_map { |event| trajectory_event(event) }
    items.unshift({ "type" => "thread.started", "thread_id" => session_id })
    items << { "type" => "turn.completed", "usage" => tokens } if exit_code.zero?
    trajectory = Trajectory.new(events: items, instruction: task.instruction, model:, usage:, exit_code:, version: @version,
                                token_usage: tokens)
    timing = { transport:, host_elapsed_seconds: elapsed, codex_turn_seconds: terminal&.fetch("durationMs", nil)&.fdiv(1000) }.compact
    result = { thread_id: session_id, version: @version, status: terminal&.fetch("status"), timing:, usage: usage.as_json, error: }.compact
    outcome = Lemans::Result::Outcome.new(timed_out ? :agent_timeout : :completed) unless error
    Response.new(outcome:, error:, usage:, trajectory:, raw_result: JSON.generate(result))
  end

  def rollout_usage(rollout)
    records = rollout.to_s.each_line.filter_map do |line|
      JSON.parse(line)
    rescue JSON::ParserError
      nil
    end
    responses = records.filter_map { it["payload"] if it["type"] == "token_usage_record" }
    unique = responses.uniq { it["response_id"] }
    calls = unique.size if unique.any? && unique.all? { it["response_id"] }
    thread_total = responses.reverse_each.find { it["thread_token_usage"] }&.fetch("thread_token_usage")
    return [ thread_total, calls ] if thread_total

    if calls
      totals = %w[input_tokens cached_input_tokens cache_write_input_tokens output_tokens reasoning_output_tokens].to_h do |key|
        [ key, unique.sum { it.fetch("usage")[key].to_i } ]
      end
      return [ totals, calls ]
    end

    # Older CLIs emit cumulative token_count snapshots, so take the latest one.
    records.reverse_each do |record|
      next unless record["type"] == "event_msg" && record.dig("payload", "type") == "token_count"

      total = record.dig("payload", "info", "total_token_usage")
      return [ total, nil ] if total
    end
    [ nil, nil ]
  end

  def usage_for(tokens, steps:)
    info = priced_model if tokens
    tokens ||= {}
    Lemans::Result::Usage.new(
      input_tokens: tokens["input_tokens"].to_i,
      output_tokens: tokens["output_tokens"].to_i,
      cached_tokens: tokens["cached_input_tokens"].to_i,
      steps:, cost_usd: estimated_cost(tokens, info), cost_source: cost_source(info)
    )
  end

  def priced_model
    info = RubyLLM.models.find(model.to_s.split("#", 2).first, provider: "openai")
    info if info.price(:input).is_a?(Numeric) && info.price(:output).is_a?(Numeric)
  rescue RubyLLM::ModelNotFoundError
    nil
  end

  # Estimate standard API token cost; subscription billing is separate.
  def estimated_cost(tokens, info)
    return unless info

    input = info.price(:input)
    output = info.price(:output)
    cache_read = info.price(:cache_read) || input
    cache_write = info.price(:cache_write) || input
    cached = tokens["cached_input_tokens"].to_i
    written = tokens["cache_write_input_tokens"].to_i
    # Codex includes cache reads/writes in input and reasoning in output.
    uncached = tokens["input_tokens"].to_i - cached - written
    ((uncached * input) + (cached * cache_read) + (written * cache_write) + (tokens["output_tokens"].to_i * output)) / 1_000_000.0
  end

  def cost_source(info)
    return unless info

    Lemans::Result::CostSource.build(name: :model_registry, model:,
                                     priced_as: "#{info.provider}/#{info.id}", registry: Miniswen.registry_revision)
  end

  def trajectory_event(event)
    return unless event["method"].start_with?("item/")

    item = event.dig("params", "item")
    return if item["type"] == "userMessage"

    normalized = item.transform_keys { snake_case(it) }
    normalized["type"] = snake_case(item["type"])
    normalized["text"] = Array(item["summary"]).join("\n") if item["type"] == "reasoning"
    { "type" => event["method"].tr("/", "."), "item" => normalized }
  end

  def snake_case(key) = key.gsub(/[A-Z]/) { |letter| "_#{letter.downcase}" }
end

require_relative "codex/rpc_session"
require_relative "codex/trajectory"

Lemans::Agents.register(CodexAgent::NAME, CodexAgent)
