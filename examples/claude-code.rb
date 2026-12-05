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
  DEFAULT_PLACEMENT = "executor"

  CREDENTIALS = %w[CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY].freeze
  PATH = "export PATH=$HOME/.local/bin:$PATH;"
  API_HOST = "api.anthropic.com"
  STATE_DIR = "/run/lemans-claude"
  STDERR_PATH = "/run/lemans-claude.stderr"

  OUTCOMES = {
    "success" => :completed,
    "error_max_turns" => :step_limit_reached,
    "error_max_budget_usd" => :cost_ceiling_reached
  }.freeze

  def validate_profile
    raise Lemans::ConfigError, "claude-code requires executor placement" unless placement == "executor"
    raise Lemans::ConfigError, "claude-code: export one of #{CREDENTIALS.join(", ")}" if ENV.slice(*CREDENTIALS).empty?

    policy = profile.environment.network
    return if policy.public? || policy.domains.include?(API_HOST)

    raise Lemans::ConfigError, "claude-code: the agent network must reach #{API_HOST} " \
                               "(agent.environment.network: public, or an allowlist listing it)"
  end

  def install(_task, environment)
    environment.exec!("set -o pipefail; #{PATH} command -v claude || { curl -fsSL https://claude.ai/install.sh | bash && command -v claude; }",
                      timeout: 300)
  end

  def run_on_executor(task, environment, history: nil)
    id = SecureRandom.uuid
    finished = environment.exec("{ #{command_for(task, id)}; } 2> #{STDERR_PATH}", timeout:, env: claude_env)
    report = parse_record(finished.output)
    report = nil unless report && report["type"] == "result"
    files = session_files(environment, id)
    raw = (report || {}).merge("session_id" => id, "requested_model" => model.to_s, "exit_code" => finished.exit_code, "session_files" => files)
    models = files.values.flat_map { |records| records.filter_map { it.dig("message", "model") if it["type"] == "assistant" } }
    raw["pricing"] = (models | raw.fetch("modelUsage", {}).keys).to_h { |name| [ name, model_price(name) ] }.compact
    trajectory = Trajectory.new(raw)

    if finished.exit_code == 124
      status = :agent_timeout
    elsif !report
      error = "claude-code: no result (exit #{finished.exit_code}): #{environment.exec("head -c 2000 #{STDERR_PATH}").output}"
    elsif (report["is_error"] && report["subtype"] == "success") || !OUTCOMES.key?(report["subtype"])
      error = report["result"] || report["subtype"]
    elsif trajectory.steps.none? { !it.dig(:extra, :is_sidechain) }
      error = "claude-code: no native session transcript for #{id}"
    else
      status = OUTCOMES.fetch(report["subtype"])
    end

    Response.new(outcome: (Lemans::Result::Outcome.new(status) if status), usage: trajectory.usage,
                 trajectory: (trajectory unless trajectory.steps.empty?), raw_result: raw, error:)
  end

  class Response < Lemans::Agent::Response
    def raw_result = JSON.generate(super.merge("atif_session_id" => trajectory&.session_id))
  end

  private

  def session_files(environment, id)
    projects = "#{STATE_DIR}/config/projects"
    listing = environment.exec!("if [ -d #{projects} ]; then find #{projects} -type f -name '*.jsonl' -print0; fi")
    files = {}
    listing.output.split("\0").sort.each do |path|
      relative = path.delete_prefix("#{projects}/")
      next unless relative.match?(%r{\A[^/]+/(?:#{id}\.jsonl|#{id}/(?:session\.jsonl|(?:[^/]+/)*subagents/[^/]+\.jsonl))\z})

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
    return if !input || info.pricing&.text_tokens&.long_context

    { "input" => input, "output" => info.price(:output), "cache_read" => info.price(:cache_read),
      "cache_write" => info.price(:cache_write), "cache_write_1h" => input * 2, "registry" => Miniswen.registry_revision }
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

  def command_for(task, id)
    argv = [ "claude", "-p", task.instruction, "--session-id", id, "--output-format", "json", "--dangerously-skip-permissions",
             "--setting-sources", "", "--settings", JSON.generate(session_settings), "--max-turns", profile.step_limit ]
    name, effort = model.to_s.split("#", 2)
    argv += [ "--model", name ] unless name.to_s.empty?
    argv += [ "--effort", effort ] if effort
    argv += [ "--max-budget-usd", profile.cost_limit ] if profile.cost_limit
    "#{PATH} cd #{Shellwords.escape(task.environment.workdir)} && #{argv.map { Shellwords.escape(it.to_s) }.join(" ")}"
  end

  # IS_SANDBOX lets --dangerously-skip-permissions run as root
  def claude_env
    ENV.slice(*CREDENTIALS).merge("IS_SANDBOX" => "1", "DISABLE_AUTOUPDATER" => "1", "CLAUDE_CONFIG_DIR" => "#{STATE_DIR}/config")
  end
end

require_relative "claude-code/trajectory"

Lemans::Agents.register(ClaudeCodeAgent::NAME, ClaudeCodeAgent)
