# frozen_string_literal: true

require "json"
require "shellwords"
require "tempfile"

class CodexAgent < Lemans::Agent
  NAME = "codex"
  STATE = "/run/lemans-codex"
  PATH = 'export HOME="${HOME:-/root}"; export PATH="$HOME/.local/bin:$PATH"'

  def self.recoverable? = true

  def initialize(...)
    super

    @auth = credentials
    host = @auth["OPENAI_API_KEY"] ? "api.openai.com" : "chatgpt.com"
    policy = profile.environment.network
    unless policy.public? || policy.domains.include?(host)
      raise Lemans::ConfigError, "codex: the agent network must reach #{host}"
    end

    limits = []
    limits << "agent.step_limit" if profile.step_limit&.positive?
    limits << "agent.exec_timeout" if profile.exec_timeout&.positive?
    limits << "agent.max_output_tokens" if profile.max_output_tokens&.positive?
    # Cost estimates are available only after Codex exits, so they cannot enforce a budget.
    limits << "agent.cost_limit" if profile.cost_limit
    warn "#{name} plugin does not support #{limits.join(", ")} during execution." unless limits.empty?
  end

  def install(_task, environment)
    installed = environment.exec!(<<~SH, timeout: 300)
      set -e -o pipefail
      #{PATH}
      if ! command -v codex >/dev/null; then
        curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh
      fi
      codex --version
    SH
    @version = installed.output.lines.last.to_s.strip.delete_prefix("codex-cli ")
  end

  def run(task, environment, history: nil)
    prior = Rollout.recover(history) if history
    elapsed = (prior&.dig("timing", "executor_elapsed_seconds") || prior&.dig("timing", "host_elapsed_seconds")).to_f
    remaining = timeout.positive? ? timeout - elapsed : 0
    if timeout.positive? && remaining <= 0
      return response_for(prior.except("session_id", "outcome", "error", "status", "exit_code", "usage"), status: :agent_timeout)
    end

    with_home(task, environment) do
      Rollout.restore(environment, prior) if prior

      finished = environment.exec(command_for(task, prior&.fetch("thread_id")), timeout: remaining, env: { "CODEX_HOME" => STATE })
      events = finished.output.each_line.filter_map do |line|
        event = JSON.parse(line)
        event if event.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end
      reported_id = events.find { it["type"] == "thread.started" }&.fetch("thread_id")
      terminal = events.reverse_each.find { %w[turn.completed turn.failed].include?(it["type"]) }
      status = terminal&.fetch("type")&.delete_prefix("turn.")
      id = prior&.fetch("thread_id") || reported_id
      rollouts = Rollout.collect(environment, id)
      if !id || reported_id != id || status != "completed"
        diagnostic = terminal&.dig("error", "message") || events.reverse_each.find { it["type"] == "error" }&.fetch("message")
        diagnostic ||= environment.exec("tail -c 2000 #{STATE}/stderr").output
        error = "codex: #{diagnostic} (exit #{finished.exit_code})"
      elsif prior && (response_ids(rollouts[id]) - response_ids(prior.fetch("rollouts")[id])).empty?
        error = "codex: no new recorded usage for the recovered turn"
      end
      prices = prior ? prior.fetch("pricing").dup : {}
      models = rollouts.values.flatten(1).filter_map { it.dig("payload", "model") if it["type"] == "turn_context" }
      (models | [ model.split("#", 2).first ]).each { |m| prices[m] = model_price(m) unless prices.key?(m) }
      result = {
        "thread_id" => id, "version" => @version, "adapter_version" => Lemans::VERSION, "model" => model,
        "instruction" => prior ? prior.fetch("instruction") : task.instruction, "status" => status,
        "timing" => { "executor_elapsed_seconds" => elapsed + finished.duration }, "exit_code" => finished.exit_code,
        # A resumed turn receipt covers only the new invocation.
        "turn_usage" => (terminal&.fetch("usage", nil) unless prior), "rollouts" => rollouts,
        "pricing" => prices.compact, "pricing_unit" => "USD per million tokens"
      }.compact
      result["billed_cost_usd"] = prior ? prior["billed_cost_usd"] : 0.0 if @auth["auth_mode"] == "chatgptAuthTokens"
      response_for(result, error:)
    end
  end

  private

  def with_home(task, environment)
    environment.exec!("mkdir -m 700 #{STATE}")
    begin
      environment.exec!(<<~SH, env: { "CODEX_HOME" => STATE })
        set -e
        #{PATH}
        mkdir #{STATE}/sessions
        cat > #{STATE}/config.toml <<'TOML'
        #{settings.chomp}
        TOML
        cd #{Shellwords.escape(task.environment.workdir)}
        codex sandbox --permission-profile task -- sh -c 'test -w . && ! test -r #{STATE}/config.toml'
      SH
      Tempfile.create("lemans-codex-auth") do |file|
        file.write(JSON.generate(@auth))
        file.flush
        environment.upload(file.path, "#{STATE}/auth.json")
      end
      yield
    ensure
      environment.exec!("rm -rf -- #{STATE}")
    end
  end

  def command_for(task, id)
    name, effort = model.split("#", 2)
    argv = %w[codex exec --strict-config --json --skip-git-repo-check] + [ "--model", name ]
    argv += [ "-c", "model_reasoning_effort=#{JSON.generate(effort)}" ] if effort
    if id
      argv += [ "resume", "--", id, "Continue the interrupted task in the new sandbox. The saved workspace patch has been applied. " \
                                    "Check what is present and recreate any missing local state you need." ]
    else
      argv += [ "--", task.instruction ]
    end
    "#{PATH}; cd #{Shellwords.escape(task.environment.workdir)} && exec #{argv.shelljoin} </dev/null 2>#{STATE}/stderr"
  end

  def settings
    policy = profile.environment.network
    hosts = policy.public? ? [ "*" ] : Array(policy.hosts)
    <<~TOML
      cli_auth_credentials_store = "file"
      approval_policy = "never"
      default_permissions = "task"
      [permissions.task]
      extends = ":workspace"
      [permissions.task.filesystem]
      "#{STATE}" = "deny"
      [permissions.task.network]
      enabled = true
      allow_local_binding = true
      [permissions.task.network.domains]
      #{hosts.map { |host| "#{JSON.generate(host)} = \"allow\"" }.join("\n")}
    TOML
  end

  def response_ids(records)
    Array(records).filter_map { it.dig("payload", "response_id") if it["type"] == "token_usage_record" }
  end

  def credentials
    path = File.expand_path(ENV["LEMANS_CODEX_AUTH_FILE"] || File.join(ENV.fetch("CODEX_HOME", "~/.codex"), "auth.json"))
    if File.file?(path)
      auth = JSON.parse(File.read(path))
      return auth unless auth["tokens"]

      tokens = auth.fetch("tokens").slice("access_token", "id_token", "account_id")
      { "auth_mode" => "chatgptAuthTokens", "tokens" => tokens.merge("refresh_token" => ""), "last_refresh" => auth["last_refresh"] }.compact
    elsif !ENV["OPENAI_API_KEY"].to_s.strip.empty?
      { "OPENAI_API_KEY" => ENV["OPENAI_API_KEY"] }
    else
      raise Lemans::ConfigError, "codex: provide a file-backed Codex login at #{path} or export OPENAI_API_KEY"
    end
  rescue JSON::ParserError, Errno::EACCES
    raise Lemans::ConfigError, "codex: could not read the login file at #{path}"
  end

  def response_for(result, status: :completed, error: nil)
    trajectory = Trajectory.new(result)
    usage = trajectory.usage
    if status == :completed && !(usage.steps && usage.input_tokens && usage.cached_tokens && usage.output_tokens)
      error ||= "missing recorded usage or trajectory"
    end
    outcome = Lemans::Result::Outcome.new(error ? :agent_error : status, error)
    result["outcome"] = outcome.status.to_s
    result["error"] = error if error
    result["usage"] = trajectory.result_usage
    result["model_usage"] = trajectory.model_usage
    result["estimated_cost_usd"] = usage.estimated_cost_usd
    result["billed_cost_usd"] = usage.billed_cost_usd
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

    rates = { "input" => input, "output" => output, "cache_read" => info.price(:cache_read) || input,
              "cache_write" => info.price(:cache_write) || input, "priced_as" => "#{info.provider}/#{info.id}", "registry" => Miniswen.registry_revision }
    pricing = info.pricing.text_tokens
    if (tier = pricing.long_context) && pricing.long_context_threshold
      rates["long_context_threshold"] = pricing.long_context_threshold
      rates["long_context"] = { "input" => tier.input_per_million, "output" => tier.output_per_million,
                                "cache_read" => tier.cache_read_input_per_million, "cache_write" => tier.cache_write_input_per_million }.compact
    end
    rates
  rescue RubyLLM::ModelNotFoundError
    nil
  end
end

require_relative "codex/rollout"
require_relative "codex/trajectory"

Lemans::Agents.register(CodexAgent::NAME, CodexAgent)
