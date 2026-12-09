# frozen_string_literal: true

# Claude Code as a lemans agent: the CLI runs headless inside the sandbox.
#
#   lemans -r ./examples/claude-code.rb run --agent claude-code --model claude-sonnet-5-5
#
# A `#<effort>` suffix sets the effort level (low, medium, high, xhigh, max):
# `--model claude-sonnet-5-5#high`.
#
# Credentials: export CLAUDE_CODE_OAUTH_TOKEN (`claude setup-token`, uses a
# Claude subscription) or ANTHROPIC_API_KEY.
#
# The task image supplies bubblewrap and socat for Claude's native sandbox.
# The sandbox image needs bash and curl: the installer pulls the native binary
# while the setup network is open. To skip that per trial (recommended), bake it into the image:
#
#   RUN curl -fsSL https://claude.ai/install.sh -o /tmp/claude-install.sh && \
#       bash /tmp/claude-install.sh && rm /tmp/claude-install.sh
#
# Give the agent public network access during development tasks.
#
#   agent:
#     environment:
#       network:
#         mode: public
#         hosts: null # Clear any allowlist inherited from the parent bench.

require "json"
require "shellwords"
require "securerandom"
require "tempfile"

class ClaudeCodeAgent < Lemans::Agent
  NAME = "claude-code"

  CREDENTIALS = %w[CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY].freeze
  PATH = "export PATH=$HOME/.local/bin:$PATH;"
  API_HOST = "api.anthropic.com"
  STATE_DIR = "/run/lemans-claude"
  PROJECTS = "#{STATE_DIR}/config/projects"
  STDERR_PATH = "/run/lemans-claude.stderr"

  OUTCOMES = {
    "success" => :completed,
    "error_max_turns" => :step_limit_reached,
    "error_max_budget_usd" => :cost_ceiling_reached
  }.freeze

  def self.recoverable? = true

  def initialize(...)
    super

    raise Lemans::ConfigError, "claude-code: export one of #{CREDENTIALS.join(", ")}" if ENV.slice(*CREDENTIALS).empty?

    policy = profile.environment.network
    unless policy.public? || policy.domains.include?(API_HOST)
      raise Lemans::ConfigError, "claude-code: the agent network must reach #{API_HOST} " \
                                 "(agent.environment.network: public, or an allowlist listing it)"
    end
    warn "#{name} plugin does not support agent.cost_limit during execution." if profile.cost_limit
  end

  def install(_task, environment)
    environment.exec!("set -o pipefail; #{PATH} command -v claude || { curl -fsSL https://claude.ai/install.sh | bash && command -v claude; }",
                      timeout: 300)
  end

  def run(task, environment, history: nil)
    prior = Recovery.new(history) if history
    id = prior&.id || SecureRandom.uuid
    remaining = timeout
    if prior
      remaining -= prior.elapsed if timeout.positive?
      if timeout.positive? && remaining <= 0
        return Response.new(outcome: Lemans::Result::Outcome.new(:agent_timeout), usage: prior.usage, trajectory: prior.trajectory,
                            raw_result: result_with_usage(prior.result, prior.trajectory))
      end
      prior.restore(environment, PROJECTS)
    end
    command = command_for(task, id, resume: !!prior)
    env = claude_env
    finished = environment.exec("{ #{command}; } 2> #{STDERR_PATH}", timeout: remaining, env:)
    report = parse_record(finished.output)
    report = nil unless report && report["type"] == "result"
    files = session_files(environment, id)
    raw = (report || {}).merge("session_id" => id, "requested_model" => model.to_s, "exit_code" => finished.exit_code, "session_files" => files)
    if env["ANTHROPIC_API_KEY"].to_s.empty? && !env["CLAUDE_CODE_OAUTH_TOKEN"].to_s.empty?
      raw["billed_cost_usd"] = prior ? prior.usage.billed_cost_usd : 0.0
    end
    raw["timing"] = { "executor_elapsed_seconds" => prior&.elapsed.to_f + finished.duration }
    if prior
      raw["recovery_cost"] = prior.cost_baseline(raw)
      raw["recovery_tokens"] = prior.token_baseline
    end
    models = files.values.flat_map { |records| records.filter_map { it.dig("message", "model") if it["type"] == "assistant" } }
    prices = prior ? prior.result.fetch("pricing", {}).dup : {}
    (models | raw.fetch("modelUsage", {}).keys).each { |name| prices[name] = model_price(name) unless prices.key?(name) }
    raw["pricing"] = prices.compact
    raw["pricing_unit"] = "USD per million tokens"
    trajectory = Trajectory.new(raw)
    new_responses = trajectory.root_message_ids - prior.trajectory.root_message_ids if prior

    if !report
      error = "claude-code: no result (exit #{finished.exit_code}): #{environment.exec("head -c 2000 #{STDERR_PATH}").output}"
    elsif (report["is_error"] && report["subtype"] == "success") || !OUTCOMES.key?(report["subtype"])
      error = report["result"] || report["subtype"] || "claude-code: missing result subtype"
    elsif trajectory.steps.none? { !it.dig(:extra, :is_sidechain) }
      error = "claude-code: no native session transcript for #{id}"
    elsif prior && report["subtype"] == "success" && (report["session_id"] != id || new_responses.empty?)
      error = "claude-code: no new assistant response in the recovered session"
    elsif prior && report["subtype"] == "success" && !trajectory.measured_response?(new_responses)
      error = "claude-code: no recorded usage for the recovered response"
    else
      status = OUTCOMES.fetch(report["subtype"])
    end

    usage = trajectory.usage
    raw["estimated_cost_usd"] = usage.estimated_cost_usd
    raw["estimated_cost_source"] = trajectory.estimated_cost_source
    raw["billed_cost_usd"] = usage.billed_cost_usd
    Response.new(outcome: Lemans::Result::Outcome.new(status || :agent_error, error), usage:,
                 trajectory: (trajectory unless trajectory.steps.empty?), raw_result: result_with_usage(raw, trajectory), error:)
  end

  class Response < Lemans::Agent::Response
    def raw_result = JSON.generate(super.merge("atif_session_id" => trajectory&.session_id))
  end

  private

  def result_with_usage(raw, trajectory)
    raw = raw.dup
    raw["native_usage"] = raw.delete("usage") if raw.key?("usage") && !raw.key?("model_usage")
    raw.merge("usage" => trajectory.result_usage, "model_usage" => trajectory.model_usage)
  end

  def session_files(environment, id)
    listing = environment.exec!("if [ -d #{PROJECTS} ]; then find #{PROJECTS} -type f -name '*.jsonl' -print0; fi")
    files = {}
    listing.output.split("\0").sort.each do |path|
      relative = path.delete_prefix("#{PROJECTS}/")
      next unless Recovery.session_path?(relative, id)

      Tempfile.create("lemans-claude-session") do |file|
        environment.download(path, file.path)
        files[relative] = File.foreach(file.path).filter_map { |line| parse_record(line) }
      end
    end
    files
  end

  def parse_record(line)
    record = JSON.parse(line)
    record if record.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def model_price(name)
    info = RubyLLM.models.find(name, provider: "anthropic")
    input = info.price(:input)
    return unless input

    rates = { "input" => input, "output" => info.price(:output), "cache_read" => info.price(:cache_read),
              "cache_write" => info.price(:cache_write), "cache_write_1h" => input * 2, "registry" => Miniswen.registry_revision }
    pricing = info.pricing.text_tokens
    if (tier = pricing.long_context) && pricing.long_context_threshold
      rates["long_context_threshold"] = pricing.long_context_threshold
      rates["long_context"] = { "input" => tier.input_per_million, "output" => tier.output_per_million, "cache_read" => tier.cache_read_input_per_million,
                                "cache_write" => tier.cache_write_input_per_million, "cache_write_1h" => tier.input_per_million && tier.input_per_million * 2 }.compact
    end
    rates
  rescue RubyLLM::ModelNotFoundError
    nil
  end

  def session_settings
    policy = profile.environment.network
    {
      permissions: { blockWritesOutsideWorkingDirectories: true, allow: %w[Bash Read Edit Write NotebookEdit],
                     deny: %W[Edit(/#{STATE_DIR}/**) Read(//proc/**) Read(//dev/**)] },
      sandbox: {
        enabled: true, failIfUnavailable: true, allowUnsandboxedCommands: false,
        filesystem: { denyWrite: [ STATE_DIR, "/etc/claude-code" ] },
        network: { allowedDomains: policy.public? ? [ "*" ] : policy.domains, allowLocalBinding: true }
      }
    }
  end

  def command_for(task, id, resume:)
    prompt = resume ? "Continue the interrupted task in the new sandbox. The saved workspace patch has been applied. " \
                      "Check what is present and recreate any missing local state you need." : task.instruction
    argv = [ "claude", "-p", prompt, resume ? "--resume" : "--session-id", id, "--output-format", "json", "--dangerously-skip-permissions",
             "--setting-sources", "", "--settings", JSON.generate(session_settings) ]
    name, effort = model.to_s.split("#", 2)
    argv += [ "--model", name ] unless name.to_s.empty?
    argv += [ "--effort", effort ] if effort
    argv += [ "--max-turns", profile.step_limit ] if profile.step_limit.to_i.positive?
    "#{PATH} cd #{Shellwords.escape(task.environment.workdir)} && #{argv.map { Shellwords.escape(it.to_s) }.join(" ")}"
  end

  # IS_SANDBOX lets --dangerously-skip-permissions run as root
  def claude_env
    env = ENV.slice(*CREDENTIALS).merge("IS_SANDBOX" => "1", "DISABLE_AUTOUPDATER" => "1", "CLAUDE_CONFIG_DIR" => "#{STATE_DIR}/config")
    if profile.exec_timeout.to_i.positive?
      ms = (profile.exec_timeout * 1000).to_i
      env["BASH_DEFAULT_TIMEOUT_MS"] = [ ms, 120_000 ].min.to_s
      env["BASH_MAX_TIMEOUT_MS"] = ms.to_s
    end
    env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] = profile.max_output_tokens.to_s if profile.max_output_tokens.to_i.positive?
    env
  end
end

require_relative "claude-code/trajectory"
require_relative "claude-code/recovery"

Lemans::Agents.register(ClaudeCodeAgent::NAME, ClaudeCodeAgent)
