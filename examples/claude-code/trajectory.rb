# frozen_string_literal: true

require "set"

class ClaudeCodeAgent::Trajectory
  DETAIL_COUNTERS = { "uncached_input_tokens" => "inputTokens", "cache_write_tokens" => "cacheCreationInputTokens",
                      "cache_write_5m_tokens" => "cacheCreationEphemeral5mInputTokens", "cache_write_1h_tokens" => "cacheCreationEphemeral1hInputTokens",
                      "reasoning_tokens" => "thinkingTokens", "web_search_requests" => "webSearchRequests", "web_fetch_requests" => "webFetchRequests" }.freeze

  attr_accessor :session_id
  attr_reader :steps, :estimated_cost_source

  def initialize(result)
    @result = result
    @billed_call_cost_usd = 0.0 if result["billed_cost_usd"] == 0
    @session_id = result["atif_session_id"] || result["session_id"]
    @steps = []
    @messages = {}
    @response_models = {}
    @usage_by_message = {}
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
    observed_children = files.keys.count { it.include?("/subagents/") && files[it].any? { |record| record["type"] == "assistant" } }
    @missing_children = result.dig("subagent_stats", "spawned").to_i > observed_children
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
      steps:, final_metrics:, notes: "Steps count model responses, including delegated conversations.", extra: { claude_session_id: @result["session_id"], status: @result["subtype"] }.compact
    }
  end

  def root_message_ids
    @steps.filter_map { it.dig(:extra, :message_id) if it[:llm_call_count].to_i.positive? && !it.dig(:extra, :is_sidechain) }
  end

  def measured_response?(ids) = ids.any? { @usage_by_message.key?(it) }

  def usage
    totals = final_metrics
    Lemans::Result::Usage.new(input_tokens: totals[:total_prompt_tokens], output_tokens: totals[:total_completion_tokens],
                              cached_tokens: totals[:total_cached_tokens], steps: totals[:total_steps],
                              estimated_cost_usd: totals.dig(:extra, :estimated_cost_usd), billed_cost_usd: @result["billed_cost_usd"])
  end

  def model_usage
    rows = recorded_model_usage.transform_values(&:dup)
    base = @result["recovery_tokens"]
    prior = base&.fetch("prior_model_usage", nil) || {}
    prior.each { |model, counts| rows[model] ||= counts.transform_keys(&:to_sym) }
    reported = @result.fetch("modelUsage", {})
    receipt_fields = receipt_tokens.to_h.keys
    rows.except(*reported.keys).each do |model, row|
      receipt_fields.each { |field| row[field.to_sym] = prior.dig(model, field) }
    end
    reported.each do |model, entry|
      row = rows[model] ||= Lemans::Result::Usage.from_json(billed_cost_usd: @billed_call_cost_usd).as_json
      tokens = receipt_tokens(model:).to_h
      row.merge!(detail_totals(row, tokens))
      row.merge!(tokens.slice("input_tokens", "output_tokens", "cached_tokens").transform_keys(&:to_sym))
      cost = receipt_model_cost(model, entry, base, prior[model])
      row[:estimated_cost_usd] = cost unless cost.nil?
    end
    if rows.one?
      rows.values.first.merge!(result_usage.compact)
    elsif rows.size > 1
      result_usage.compact.each do |field, total|
        missing, measured = rows.values.partition { it[field].nil? }
        remainder = total - measured.sum { it.fetch(field) }
        next if remainder.zero? || (total.is_a?(Float) && remainder.abs <= total.abs * 1e-12)
        if missing.one? && remainder.positive?
          missing.first[field] = remainder
        elsif missing.empty? || remainder.negative?
          rows.each_value { it[field] = nil }
        end
      end
    end
    rows.except(nil)
  end

  def result_usage
    recorded = sum_message_usage(recorded_model_usage.values)
    details = detail_totals(recorded, receipt_tokens.to_h)
    models = @result.fetch("modelUsage", {}).values
    DETAIL_COUNTERS.each do |field, native|
      details[field.to_sym] = nil if !details.key?(field.to_sym) && models.any? { it.key?(native) }
    end
    usage.as_json.merge(details)
  end

  private

  def recorded_model_usage
    @recorded_model_usage ||= begin
      calls = @steps.select { it[:llm_call_count] == 1 }
      calls.group_by { @response_models[it[:step_id]] }.transform_values do |steps|
        messages = steps.map do |step|
          metrics = step[:metrics] || {}
          { input_tokens: metrics[:prompt_tokens], output_tokens: metrics[:completion_tokens], cached_tokens: metrics[:cached_tokens],
            steps: 1, estimated_cost_usd: metrics.dig(:extra, :estimated_cost_usd), billed_cost_usd: @billed_call_cost_usd }.merge(call_details(step))
        end
        sum_message_usage(messages)
      end
    end
  end

  def sum_message_usage(messages)
    messages.flat_map(&:keys).uniq.to_h do |field|
      counts = messages.map { it[field] }
      [ field, (counts.sum if counts.all?) ]
    end
  end

  def detail_totals(recorded, receipt)
    details = recorded.slice(*DETAIL_COUNTERS.keys.map(&:to_sym))
    counts = receipt.slice("input_tokens", "output_tokens", "cached_tokens")
    if counts.any? { |key, value| recorded[key.to_sym] != value } || (@missing_children && !counts.key?("input_tokens"))
      details.transform_values! { nil }
    end
    details.merge(receipt.slice(*DETAIL_COUNTERS.keys).transform_keys(&:to_sym))
  end

  def call_details(step)
    native = @usage_by_message.fetch(step.dig(:extra, :message_id) || step[:step_id], {})
    { uncached_input_tokens: native["input_tokens"], cache_write_tokens: native["cache_creation_input_tokens"],
      cache_write_5m_tokens: native.dig("cache_creation", "ephemeral_5m_input_tokens"),
      cache_write_1h_tokens: native.dig("cache_creation", "ephemeral_1h_input_tokens"),
      reasoning_tokens: native.dig("output_tokens_details", "thinking_tokens"),
      web_search_requests: native.dig("server_tool_use", "web_search_requests"),
      web_fetch_requests: native.dig("server_tool_use", "web_fetch_requests") }.compact
  end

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
      turn[:metrics] = { cost_usd: @billed_call_cost_usd } if @billed_call_cost_usd && turn[:llm_call_count].positive?
      turn[:extra].merge!({ message_id: id, cwd: event["cwd"], request_id: event["requestId"] }.compact)
      @messages[id] = turn if id
    end
    @response_models[turn[:step_id]] ||= message["model"] || (@model unless event["isSidechain"])
    turn[:extra][:stop_reason] = message["stop_reason"] if message["stop_reason"]
    if turn[:llm_call_count].positive? && message["usage"].is_a?(Hash) && message["usage"].any?
      usage = message["usage"]
      key = id || turn.fetch(:step_id)
      usage = @usage_by_message[key] = @usage_by_message.fetch(key, {}).merge(usage)
      turn[:metrics] = metrics(usage, turn[:model_name])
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
    input, output = usage.values_at("input_tokens", "output_tokens")
    cached, written = usage.values_at("cache_read_input_tokens", "cache_creation_input_tokens")
    if [ nil, "standard" ].include?(usage["speed"]) && [ nil, "standard" ].include?(usage["service_tier"]) &&
       usage.dig("server_tool_use", "web_search_requests").to_i.zero?
      estimated_cost_usd = estimate(model, input, output, cached, written, usage.dig("cache_creation", "ephemeral_1h_input_tokens"))
    end
    extra = usage.except("input_tokens", "output_tokens")
    if estimated_cost_usd
      extra[:estimated_cost_usd] = estimated_cost_usd
      extra["estimated_cost_source"] = "model_registry"
    end
    { prompt_tokens: (input + cached + written if input && cached && written), completion_tokens: output,
      cached_tokens: cached, cost_usd: @billed_call_cost_usd || estimated_cost_usd, extra: }.compact
  end

  def estimate(model, input, output, cached, written, hour)
    prices = @result.dig("pricing", model)
    return unless prices && [ input, output, cached, written ].all? { it.is_a?(Integer) && it >= 0 }

    if (threshold = prices["long_context_threshold"]) && input + cached + written > threshold
      prices = prices.merge(prices.fetch("long_context"))
    end
    counts = { "input" => input, "output" => output, "cache_read" => cached, "cache_write" => written - hour.to_i, "cache_write_1h" => hour.to_i }
    return unless counts.all? { |key, n| n.zero? || (n.positive? && prices[key]) }
    counts.sum { |key, n| prices[key].to_f * n } / 1_000_000.0
  end

  def self.list_receipt?(result)
    models = result.fetch("modelUsage", {})
    result["total_cost_usd"] && models.any? && models.values.all? { it["costBasis"] == "list" }
  end

  def self.reprice_receipt?(result)
    result.fetch("modelUsage", {}).any? { |_, entry| entry["costBasis"] != "list" }
  end

  def receipt_tokens(model: nil)
    reported = @result.fetch("modelUsage", {})
    models = model ? [ reported.fetch(model) ] : reported.values
    return if models.empty?

    base = @result["recovery_tokens"]
    return if @result["recovery_cost"] && !base
    return if model && base && !base["prior_model_usage"]
    prior = if model && base
      base.fetch("prior_model_usage").fetch(model) { Hash.new(0) }
    else
      base&.fetch("prior_usage")
    end
    checkpoint = base&.fetch("checkpoint_models", {}) || {}
    restored = model ? checkpoint.values_at(model).compact : checkpoint.values
    fields = DETAIL_COUNTERS.merge("cached_tokens" => "cacheReadInputTokens", "output_tokens" => "outputTokens")
    counts = fields.filter_map do |field, key|
      next unless (models + restored).all? { it[key].is_a?(Integer) }

      delta = models.sum { it.fetch(key) } - restored.sum { it.fetch(key) }
      [ field, delta ] unless delta.negative?
    end.to_h
    prompt = counts.values_at("uncached_input_tokens", "cached_tokens", "cache_write_tokens")
    counts["input_tokens"] = prompt.sum if prompt.all?
    return counts unless base

    if !prior.key?("uncached_input_tokens") && prior.values_at("input_tokens", "cached_tokens", "cache_write_tokens").all?
      prior = prior.merge("uncached_input_tokens" => prior["input_tokens"] - prior["cached_tokens"] - prior["cache_write_tokens"])
    end
    counts.filter_map { |field, count| [ field, prior[field] + count ] if prior[field] }.to_h
  end

  def receipt_model_cost(model, entry, base, prior)
    return if @result["recovery_cost"] && !base&.key?("prior_model_usage")

    if self.class.list_receipt?(@result)
      return unless entry["costUSD"]
      checkpoint = base&.dig("checkpoint_models", model)
      return if checkpoint && !checkpoint["costUSD"]
      delta = entry["costUSD"] - checkpoint&.fetch("costUSD").to_f
    elsif self.class.reprice_receipt?(@result)
      delta = reprice_receipt(model, entry, @result["recovery_cost"])
    end
    return unless delta && delta >= 0
    return delta unless prior
    prior["estimated_cost_usd"] + delta if prior["estimated_cost_usd"]
  end

  def new_calls(recovery)
    prior_ids = Array(recovery&.fetch("prior_message_ids", nil)).to_set
    @steps.select { it[:llm_call_count].to_i.positive? && !prior_ids.include?(it.dig(:extra, :message_id)) }
  end

  def reprice_receipt(model, entry, recovery)
    checkpoint = recovery&.dig("checkpoint_model_usage", model) || {}
    return unless entry["webSearchRequests"].to_i == checkpoint["webSearchRequests"].to_i

    input, output, cached, written, hour = %w[inputTokens outputTokens cacheReadInputTokens cacheCreationInputTokens cacheCreationEphemeral1hInputTokens].map do |key|
      entry[key] - checkpoint[key].to_i if entry[key]
    end
    return unless [ input, output, cached, written ].all? { it.is_a?(Integer) && it >= 0 }

    prompt = input + cached + written
    threshold = @result.dig("pricing", model, "long_context_threshold")
    if (!threshold || prompt <= threshold) && (written.zero? || hour)
      return estimate(model, input, output, cached, written, hour)
    end
    return if recovery && !recovery["prior_message_ids"]

    calls = new_calls(recovery).select { it[:model_name] == model }
    metrics = calls.filter_map { it[:metrics] }
    estimates = metrics.map { it.dig(:extra, :estimated_cost_usd) }
    return unless calls.any? && calls.size == metrics.size && estimates.all?
    return unless metrics.sum { it[:prompt_tokens] } == prompt && metrics.sum { it[:completion_tokens] } == output &&
      metrics.sum { it[:cached_tokens] } == cached && metrics.sum { it[:extra]["cache_creation_input_tokens"].to_i } == written

    estimates.sum
  end

  def total_cost
    models = @result.fetch("modelUsage", {})
    recovery = @result["recovery_cost"]
    return if recovery && recovery["prior_usd"].nil?

    source = :model_registry
    if self.class.reprice_receipt?(@result)
      costs = models.map { |model, entry| reprice_receipt(model, entry, recovery) }
    elsif self.class.list_receipt?(@result)
      # On resume Claude's receipt includes the last cost-state it restored.
      costs = [ @result["total_cost_usd"] - recovery&.fetch("checkpoint_usd").to_f ]
      source = :claude_code
    else
      costs = new_calls(recovery).map { it.dig(:metrics, :extra, :estimated_cost_usd) }
    end
    return if (costs.empty? && !recovery) || costs.any?(&:nil?)

    prior = recovery&.fetch("prior_usd").to_f
    previous_source = recovery&.fetch("prior_source", nil)&.to_sym
    if prior.positive? && previous_source && previous_source != source
      source = costs.sum.zero? ? previous_source : :mixed
    end
    @estimated_cost_source = source
    prior + costs.sum
  end

  public def final_metrics
    @final_metrics ||= begin
      recorded = @steps.filter_map { it[:metrics] }
      calls = @steps.sum { it[:llm_call_count].to_i }
      complete = calls.positive? && !@missing_children && calls == recorded.size
      totals = {}
      if complete
        %i[prompt_tokens completion_tokens cached_tokens].each do |key|
          values = recorded.map { it[key] }
          totals[key] = values.sum if values.all?
        end
      end
      cost = total_cost unless @missing_children && @result.fetch("modelUsage", {}).empty?
      extra = { estimated_cost_usd: cost }.compact
      %w[cache_creation_input_tokens cache_read_input_tokens].each do |key|
        values = recorded.map { it.dig(:extra, key) }
        extra["total_#{key}"] = values.sum if complete && values.all?
      end
      tiers = recorded.filter_map { it.dig(:extra, "service_tier") }.uniq.sort
      extra[:service_tiers] = tiers unless tiers.empty?
      extra[:estimated_cost_source] = @estimated_cost_source == :claude_code ? "claude_code_estimate" : @estimated_cost_source.to_s if @estimated_cost_source
      if @result["billed_cost_usd"].nil? && @estimated_cost_source == :claude_code && cost == @result["total_cost_usd"]
        extra[:cost_from_cli_result] = true
      end
      receipt = receipt_tokens.to_h
      reasoning = recorded.map { it.dig(:extra, "output_tokens_details", "thinking_tokens") }
      extra[:total_reasoning_tokens] = reasoning.sum if complete && reasoning.all?
      extra[:total_reasoning_tokens] = receipt["reasoning_tokens"] if receipt["reasoning_tokens"]
      extra["total_cache_creation_input_tokens"] = receipt["cache_write_tokens"] if receipt["cache_write_tokens"]
      extra["total_cache_read_input_tokens"] = receipt["cached_tokens"] if receipt["cached_tokens"]
      { total_steps: (calls if calls.positive? && !@missing_children), total_prompt_tokens: receipt["input_tokens"] || totals[:prompt_tokens],
        total_completion_tokens: receipt["output_tokens"] || totals[:completion_tokens],
        total_cached_tokens: receipt["cached_tokens"] || totals[:cached_tokens], total_cost_usd: @result["billed_cost_usd"] || cost, extra: }.compact
    end
  end
end
