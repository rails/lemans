# frozen_string_literal: true

require "set"

class ClaudeCodeAgent::Trajectory
  attr_accessor :session_id
  attr_reader :steps

  def initialize(result)
    @result = result
    @session_id = result["atif_session_id"] || result["session_id"]
    @steps = []
    @messages = {}
    @calls = {}
    @completed = Set.new
    files = result.fetch("session_files") { raise ArgumentError, "Claude result has no saved native session files to replay" }
    events = []
    seen = Set.new
    files.sort_by { |path, _| [ path.include?("/subagents/") ? 1 : 0, path ] }.each do |path, records|
      child = path.include?("/subagents/")
      records.each do |record|
        next if record["uuid"] && !seen.add?(record["uuid"])
        next unless record["message"].is_a?(Hash) && %w[user assistant].include?(record["type"])

        event = record
        if child
          event = record.merge("isSidechain" => true, "agentId" => record["agentId"] || File.basename(path, ".jsonl").delete_prefix("agent-"))
        end
        events << event
      end
    end
    events = events.sort_by.with_index { |event, index| [ event["timestamp"].to_s, index ] }
    @version = events.filter_map { it["version"] }.first || "unknown"
    models = events.select { it["type"] == "assistant" && it.dig("message", "model") && it.dig("message", "model") != "<synthetic>" }
    @model = (models.find { !it["isSidechain"] } || models.first)&.dig("message", "model") || result["requested_model"].to_s.split("#").first
    @agent_extra = { cwds: events.filter_map { it["cwd"] }.uniq.sort, git_branches: events.filter_map { it["gitBranch"] }.uniq.sort,
                     agent_ids: events.filter_map { it["agentId"] }.uniq.sort }.reject { |_, v| v.empty? }
    events.each do |event|
      event["type"] == "assistant" ? assistant(event) : user(event)
    end
    @steps.each do |entry|
      results = entry.dig(:observation, :results)
      next unless results && results.size > 1
      order = entry.fetch(:tool_calls).map { it[:tool_call_id] }
      results.sort_by! { |obs| order.index(obs[:source_call_id]) }
    end
  end

  def to_atif
    {
      schema_version: "ATIF-v1.7", session_id:,
      agent: { name: ClaudeCodeAgent::NAME, version: @version, model_name: @model, extra: @agent_extra }.compact,
      steps:, final_metrics:, extra: { claude_session_id: @result["session_id"], status: @result["subtype"] }.compact
    }
  end

  def root_message_ids
    @steps.filter_map { it.dig(:extra, :message_id) if it[:llm_call_count].to_i.positive? && !it.dig(:extra, :is_sidechain) }
  end

  def usage
    totals = final_metrics
    Lemans::Result::Usage.new(input_tokens: totals[:total_prompt_tokens].to_i, output_tokens: totals[:total_completion_tokens].to_i,
                              cached_tokens: totals[:total_cached_tokens].to_i, steps: @steps.sum { it[:llm_call_count].to_i },
                              cost_usd: totals[:total_cost_usd], cost_source: @cost_source)
  end

  private

  def step(event, source)
    identity = { is_sidechain: event.fetch("isSidechain", false), agent_id: event["agentId"] }.compact
    entry = { step_id: @steps.size + 1, source:, timestamp: event["timestamp"], message: "", extra: identity }.compact
    @steps << entry
    entry
  end

  def assistant(event)
    message = event.fetch("message")
    id = message["id"]
    turn = id && @messages[id]
    unless turn
      turn = step(event, "agent")
      turn[:model_name] = message["model"] || @model
      turn[:llm_call_count] = turn[:model_name] == "<synthetic>" ? 0 : 1
      turn[:extra].merge!({ message_id: id, cwd: event["cwd"], request_id: event["requestId"] }.compact)
      @messages[id] = turn if id
    end
    turn[:extra][:stop_reason] = message["stop_reason"] if message["stop_reason"]
    if turn[:llm_call_count].positive? && message["usage"].is_a?(Hash)
      turn[:metrics] = metrics(message["usage"], turn[:model_name])
    end

    contents = message["content"]
    (contents.is_a?(Array) ? contents : [ contents ]).compact.each do |block|
      type = block.is_a?(Hash) && block["type"]
      case type
      when "tool_use"
        call_id = block["id"] || block["tool_use_id"]
        next unless call_id && !@calls.key?(call_id)
        input = block["input"]
        extra = { raw_arguments: input, tool_use_name: block["name"], status: block["status"], tool_use_is_error: block["is_error"] }.compact
        (turn[:tool_calls] ||= []) << { tool_call_id: call_id, function_name: block["name"], arguments: input.is_a?(Hash) ? input : { "input" => input },
                                       extra: }
        @calls[call_id] = turn
      when "thinking", "reasoning", "analysis"
        append_text(turn, :reasoning_content, block["text"] || block["thinking"])
      when "redacted_thinking"
        next
      else
        value = block.is_a?(Hash) ? block["text"] || block["code"] || stringify(block) : stringify(block)
        append_text(turn, :message, value)
      end
    end
  end

  def append_text(turn, key, value)
    return if value.nil?
    text = stringify(value).strip
    return if text.empty?

    turn[key] = [ turn[key], text ].compact.reject(&:empty?).join("\n\n")
  end

  def user(event)
    content = event.dig("message", "content")
    parts = (content.is_a?(Array) ? content : [ content ]).compact.filter_map do |block|
      if block.is_a?(Hash) && block["type"] == "tool_result"
        observe(event, block)
        next
      end
      text = block.is_a?(Hash) && block["type"] == "text" ? block["text"] : stringify(block)
      text unless text.to_s.strip.empty?
    end
    step(event, "user")[:message] = parts.join("\n\n") unless parts.empty?
  end

  def stringify(value) = value.is_a?(String) ? value : formatted_json(value)

  def formatted_json(value)
    case value
    when Hash then "{" + value.map { |k, v| "#{JSON.generate(k)}: #{formatted_json(v)}" }.join(", ") + "}"
    when Array then "[" + value.map { formatted_json(it) }.join(", ") + "]"
    else JSON.generate(value)
    end
  end

  def observe(event, block)
    id = block["tool_use_id"]
    return unless id && !@completed.include?(id)

    turn = @calls[id]
    unless turn
      name = block["name"] || block["tool_name"]
      return unless name
      turn = step(event, "agent")
      turn.merge!(model_name: @model, tool_calls: [ { tool_call_id: id, function_name: name, arguments: {} } ])
    end
    @completed << id
    output = block["content"]
    parts = (output.is_a?(Array) ? output : [ output ]).compact.map { stringify(it).strip }.reject(&:empty?)
    details = event["toolUseResult"]
    extra = { tool_result_is_error: block["is_error"] }.compact
    if details.is_a?(Hash)
      chunks = []
      %w[stdout stderr].each { |key| chunks << "[#{key}]\n#{details[key]}".rstrip unless details[key].to_s.empty? }
      code = details["exitCode"] || details["exit_code"]
      chunks << "[exit_code] #{code}" if code && code != 0
      chunks << "[interrupted] True" if details["interrupted"]
      chunks << "[is_image] True" if details["isImage"]
      other = details.except("stdout", "stderr", "exitCode", "exit_code", "interrupted", "isImage")
      chunks << "[metadata] #{stringify(other)}" unless other.empty?
      parts << chunks.join("\n") unless chunks.empty?
      extra[:tool_result_metadata] = { tool_use_result: details, raw_tool_result: block }
    end
    parts << "[error] tool reported failure" if block["is_error"]
    return if parts.empty?

    (turn[:observation] ||= { results: [] })[:results] << { source_call_id: id, content: parts.join("\n\n"), extra: }
  end

  def metrics(usage, model)
    cached = usage["cache_read_input_tokens"].to_i
    written = usage["cache_creation_input_tokens"].to_i
    cost = if [ nil, "standard" ].include?(usage["speed"]) && [ nil, "standard" ].include?(usage["service_tier"]) &&
              usage.dig("server_tool_use", "web_search_requests").to_i.zero?
      estimate(model, usage["input_tokens"], usage["output_tokens"], cached, written, usage.dig("cache_creation", "ephemeral_1h_input_tokens"))
    end
    extra = usage.except("input_tokens", "output_tokens")
    extra["cost_source"] = "model_registry" if cost
    { prompt_tokens: usage["input_tokens"].to_i + cached + written, completion_tokens: usage["output_tokens"].to_i,
      cached_tokens: cached, cost_usd: cost, extra: }.compact
  end

  def estimate(model, input, output, cached, written, hour)
    prices = @result.dig("pricing", model)
    return unless prices && [ input, output, cached, written ].all? { it.is_a?(Integer) && it >= 0 }

    counts = { "input" => input, "output" => output, "cache_read" => cached, "cache_write" => written - hour.to_i, "cache_write_1h" => hour.to_i }
    return unless counts.all? { |key, n| n.zero? || (n.positive? && prices[key]) }
    counts.sum { |key, n| prices[key].to_f * n } / 1_000_000.0
  end

  def total_cost
    models = @result.fetch("modelUsage", {})
    recovery = @result["recovery_cost"]
    return if recovery && recovery["prior_usd"].nil?

    source = :model_registry
    if models.any? { |_, u| u["costBasis"] == "unknown" }
      costs = models.map do |model, u|
        checkpoint = recovery&.dig("checkpoint_model_usage", model) || {}
        next unless u["webSearchRequests"].to_i == checkpoint["webSearchRequests"].to_i
        counts = %w[inputTokens outputTokens cacheReadInputTokens cacheCreationInputTokens cacheCreationEphemeral1hInputTokens].map do |key|
          u[key] - checkpoint[key].to_i if u[key]
        end
        estimate(model, *counts)
      end
    elsif @result["total_cost_usd"]
      # On resume Claude's receipt includes the last cost-state it restored.
      costs = [ @result["total_cost_usd"] - recovery&.fetch("checkpoint_usd").to_f ]
      source = :claude_code
    else
      prior_ids = Array(recovery&.fetch("prior_message_ids")).to_set
      calls = @steps.select { it[:llm_call_count].to_i.positive? && !prior_ids.include?(it.dig(:extra, :message_id)) }
      costs = calls.map { it.dig(:metrics, :cost_usd) }
    end
    return if (costs.empty? && !recovery) || costs.any?(&:nil?)

    prior = recovery&.fetch("prior_usd").to_f
    previous_source = recovery&.fetch("prior_source", nil)&.to_sym
    if prior.positive? && previous_source && previous_source != source
      source = costs.sum.zero? ? previous_source : :mixed
    end
    registry = @result.dig("pricing", @model, "registry") unless source == :claude_code
    @cost_source = Lemans::Result::CostSource.build(name: source, model: @model, registry:)
    prior + costs.sum
  end

  def final_metrics
    @final_metrics ||= begin
      recorded = @steps.filter_map { it[:metrics] }
      cost = total_cost
      extra = {}
      %w[cache_creation_input_tokens cache_read_input_tokens].each do |key|
        values = recorded.filter_map { it[:extra][key] }
        extra["total_#{key}"] = values.sum unless values.empty?
      end
      tiers = recorded.filter_map { it[:extra]["service_tier"] }.uniq.sort
      extra[:service_tiers] = tiers unless tiers.empty?
      extra[:cost_source] = @cost_source.name == :claude_code ? "claude_code_estimate" : @cost_source.name.to_s if @cost_source
      extra[:cost_from_cli_result] = true if @cost_source&.name == :claude_code && cost == @result["total_cost_usd"]
      { total_steps: @steps.size, total_prompt_tokens: (recorded.sum { it[:prompt_tokens] } unless recorded.empty?),
        total_completion_tokens: (recorded.sum { it[:completion_tokens] } unless recorded.empty?),
        total_cached_tokens: (recorded.sum { it[:cached_tokens] } unless recorded.empty?), total_cost_usd: cost,
        extra: }.compact
    end
  end
end
