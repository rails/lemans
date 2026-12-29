# frozen_string_literal: true

require "base64"
require "json"
require "shellwords"
require "tempfile"

class AntigravityAgent < Lemans::Agent
  NAME = "antigravity"
  PATH = 'export PATH="$PATH:${HOME:-/root}/.local/bin:/opt/lemans-antigravity"'

  def self.recoverable? = true

  def initialize(...)
    super

    @auth_file = auth_files.find { File.file?(it) }
    unless @auth_file
      @api_key = ENV["GEMINI_API_KEY"]
      raise Lemans::ConfigError, "antigravity: sign in with agy on the host or export GEMINI_API_KEY" if @api_key.to_s.empty?
    end

    limits = []
    limits << "agent.step_limit" if profile.step_limit&.positive?
    limits << "agent.exec_timeout" if profile.exec_timeout&.positive?
    limits << "agent.max_output_tokens" if profile.max_output_tokens&.positive?
    limits << "agent.cost_limit" if profile.cost_limit
    warn "#{name} plugin does not support #{limits.join(", ")} during execution." unless limits.empty?
  end

  def install(_task, environment)
    installed = environment.exec!(<<~SH, timeout: 300)
      set -eu -o pipefail
      #{PATH}
      if ! command -v agy >/dev/null; then
        curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir "${HOME:-/root}/.local/bin"
      fi
      agy --version
    SH
    @version = installed.output.lines.last.to_s.strip
  end

  def run(task, environment, history: nil, &log_collector)
    prior = Session.recover(history) if history
    elapsed = prior&.dig("timing", "executor_elapsed_seconds").to_f
    remaining = timeout.positive? ? timeout - elapsed : 0
    return response_for(prior, status: :agent_timeout) if timeout.positive? && remaining <= 0

    session = Session.new(environment)
    settings = { allowNonWorkspaceAccess: true }
    settings[:modelProvider] = "gemini" if @api_key
    session.prepare(@auth_file, settings, prior:)
    env = { "AGY_CLI_DISABLE_AUTO_UPDATE" => "true", "GEMINI_API_KEY" => @api_key }.compact
    finished = environment.exec(command_for(task, prior&.fetch("conversation_id")), timeout: remaining, env:)
    finished.open_output(&log_collector)
    output = finished.output.lines.map { Session.record(it) || it }
    events = output.grep(Hash)
    init = events.find { it["event"] == "init" }
    report = events.reverse_each.find { it["event"] == "result" }&.fetch("result", nil)
    reported_id = init&.fetch("conversation_id", nil) || report&.fetch("conversation_id", nil)
    id = prior&.fetch("conversation_id") || reported_id
    raw = session.collect(id, prior:)
    raw.merge!("version" => @version, "model" => model, "exit_code" => finished.exit_code,
      "streams" => [ *prior&.fetch("streams", []), events ], "timing" => { "executor_elapsed_seconds" => elapsed + finished.duration })
    raw["billed_cost_usd"] = prior ? prior["billed_cost_usd"] : 0.0 unless @api_key
    prices = prior ? prior.fetch("pricing").dup : {}
    conversations = [ raw, *raw.fetch("subagents", {}).values ]
    models = conversations.flat_map { |c| c.fetch("transcript").filter_map { it["model"] } } | [ model.split("#", 2).first ]
    models.each { |m| prices[m] = model_price(m) unless prices.key?(m) }
    raw["pricing"] = prices
    raw["pricing_unit"] = "USD per million tokens"

    if prior && reported_id && reported_id != id
      error = "antigravity: resumed a different conversation"
    elsif !report && finished.exit_code == 124 && reported_id
      status = :agent_timeout
    elsif !(init && report && report["status"] == "SUCCESS" && report["conversation_id"] == id)
      diagnostic = report&.fetch("error", nil) || output.grep(String).last(20).join.strip
      error = "antigravity: no successful result (exit #{finished.exit_code}): #{diagnostic}"
    end
    response_for(raw, status: status || :completed, error:, prior:, session:)
  ensure
    session&.close
  end

  private

  def auth_files
    override = ENV["LEMANS_ANTIGRAVITY_AUTH_FILE"]
    return [ File.expand_path(override) ] if override

    token = File.join(Dir.home, ".gemini/antigravity-cli/antigravity-oauth-token")
    [ "#{token}-unified", token ]
  end

  def command_for(task, id)
    prompt = id ? "Continue the interrupted task. The saved workspace patch has been applied. Recreate any missing local state you need." : task.instruction
    model_name, effort = model.split("#", 2)
    # Headless auto mode enables the terminal sandbox when it is available.
    args = [ "agy", "--mode=accept-edits", "--dangerously-skip-permissions", "--output-format", "stream-json",
             "--print-timeout", "0", "--model", model_name ]
    args += [ "--effort", effort ] if effort
    args += [ "--conversation", id ] if id
    args += [ "-p", prompt ]
    "#{PATH}; cd #{Shellwords.escape(task.environment.workdir)} && HOME=#{Session::HOME_DIR} exec #{args.shelljoin}"
  end

  def response_for(raw, status: :completed, error: nil, prior: nil, session: nil)
    trajectory = Trajectory.new(raw)
    usage = trajectory.usage
    if status == :completed && !error
      previous = Trajectory.new(prior) if prior
      new_responses = trajectory.response_indices - Array(previous&.response_indices)
      if new_responses.empty? || !usage.input_tokens || !usage.output_tokens
        error = "antigravity: missing new model response or recorded usage"
      elsif previous && !trajectory.measured_response?(new_responses) &&
            previous.usage.input_tokens == usage.input_tokens && previous.usage.output_tokens == usage.output_tokens
        error = "antigravity: no recorded usage for the recovered response"
      elsif !session.database?(raw["conversation_id"])
        error = "antigravity: missing native conversation database"
      end
    end
    outcome = Lemans::Result::Outcome.new(error ? :agent_error : status, error)
    session&.checkpoint!(raw) unless outcome.completed?
    raw.merge!("outcome" => outcome.status.to_s, "error" => error,
               "estimated_cost_usd" => usage.estimated_cost_usd, "billed_cost_usd" => usage.billed_cost_usd,
               "usage" => trajectory.result_usage, "model_usage" => trajectory.model_usage)
    Response.new(outcome:, usage:, trajectory: (trajectory unless trajectory.steps.empty?), raw_result: JSON.generate(raw), error:)
  end

  def model_price(model)
    begin
      info = RubyLLM.models.find(model, provider: "gemini")
    rescue RubyLLM::ModelNotFoundError
      info = RubyLLM.models.find(model.sub(/-(?:low|medium|high|xhigh|max)\z/, ""), provider: "gemini")
    end
    return unless info.price(:input) && info.price(:output)

    rates = { "model" => info.id, "input" => info.price(:input), "output" => info.price(:output), "cached" => info.price(:cache_read),
              "registry" => Miniswen.registry_revision }
    pricing = info.pricing.text_tokens
    if (tier = pricing.long_context) && pricing.long_context_threshold
      rates["long_context_threshold"] = pricing.long_context_threshold
      rates["long_context"] = { "input" => tier.input_per_million, "output" => tier.output_per_million, "cached" => tier.cache_read_input_per_million }.compact
    end
    rates
  rescue RubyLLM::ModelNotFoundError
    nil
  end
end

require_relative "antigravity/session"
require_relative "antigravity/trajectory"

Lemans::Agents.register(AntigravityAgent::NAME, AntigravityAgent)
