# frozen_string_literal: true

require "time"

class AntigravityAgent::Trajectory
  attr_accessor :session_id
  attr_reader :steps, :response_indices

  def initialize(result, conversation_ids: nil)
    @result = result
    @billed_call_cost_usd = 0.0 if result["billed_cost_usd"] == 0
    @session_id = result["atif_session_id"] || result["conversation_id"]
    @steps = []
    @response_indices = []
    @model = result.fetch("model").split("#", 2).first
    @counts = {}
    children = result.fetch("subagents", {})
    conversation_ids ||= children.keys
    @children = children.map do |id, checkpoint|
      child = result.slice("model", "pricing", "version", "streams").merge(checkpoint, "conversation_id" => id)
      child["billed_cost_usd"] = @billed_call_cost_usd if @billed_call_cost_usd
      self.class.new(child, conversation_ids:)
    end
    read_streams(result.fetch("streams"))
    pending = []
    records.each do |record|
      type = record["type"]
      next if %w[CHECKPOINT CONVERSATION_HISTORY EPHEMERAL_MESSAGE].include?(type)

      case type
      when "USER_INPUT"
        pending.clear
        add_step(record, "user")
      when "PLANNER_RESPONSE"
        entry = add_step(record, "agent")
        index = record.fetch("step_index")
        @response_indices << index
        entry[:model_name] = record["model"] || @model
        entry[:reasoning_content] = text(record["thinking"]) if record["thinking"]
        entry[:llm_call_count] = 1
        counts = record.slice("input_tokens", "cache_read_tokens", "output_tokens", "thinking_tokens")
        record_usage(index, counts)
        entry[:metrics] = metrics(@counts.fetch(index, {}), entry[:model_name]) if @counts[index] || @billed_call_cost_usd
        calls = Array(record["tool_calls"]).map.with_index do |call, i|
          args = call["args"]
          { tool_call_id: "antigravity-#{index}-#{i}", function_name: call["name"] || "unknown", arguments: args.is_a?(Hash) ? args : { value: args } }
        end
        entry[:tool_calls] = calls unless calls.empty?
        pending = calls.dup
      else
        if (call = pending.shift)
          observation = { source_call_id: call.fetch(:tool_call_id), content: message(record),
                          extra: record.slice("type", "status", "exit_code", "exitCode", "error") }
          if call[:function_name] == "invoke_subagent" && (child = observation[:content][/"conversationId"\s*:\s*"([\da-f-]+)"/i, 1])
            if conversation_ids.include?(child)
              observation[:subagent_trajectory_ref] = [ { trajectory_id: child } ]
            else
              @missing_child = true
            end
          end
          (@steps.last[:observation] ||= { results: [] })[:results] << observation
        elsif record["content"] || record["error"] || %w[ERROR FAILED].include?(record["status"])
          add_step(record, "system")[:extra] = record.slice("type", "status")
        end
      end
    end
  end

  def to_atif
    measured = usage
    metrics = { total_steps: measured.steps, total_prompt_tokens: measured.input_tokens, total_completion_tokens: measured.output_tokens,
                total_cached_tokens: measured.cached_tokens, total_cost_usd: measured.billed_cost_usd || measured.estimated_cost_usd }.compact
    extra = { estimated_cost_usd: measured.estimated_cost_usd, total_reasoning_tokens: reasoning_tokens }.compact
    metrics[:extra] = extra unless extra.empty?
    { schema_version: "ATIF-v1.7", session_id:, trajectory_id: @result["conversation_id"],
      agent: { name: AntigravityAgent::NAME, version: @result["version"], model_name: @model }, steps:, final_metrics: metrics,
      notes: "Steps count model calls. The root totals include all delegated conversations.",
      subagent_trajectories: (@children.reject { it.steps.empty? }.map(&:to_atif) if @children.any?),
      extra: { conversation_id: @result["conversation_id"], outcome: @result["outcome"], error: @result["error"] }.compact }.compact
  end

  def measured_response?(indices) = indices.any? { @counts.key?(it) }

  def usage
    return Lemans::Result::Usage.from_json(billed_cost_usd: @result["billed_cost_usd"]) if @missing_child

    calls = response_indices | @counts.keys
    local = Lemans::Result::Usage.new(input_tokens: totals[:total_prompt_tokens], output_tokens: totals[:total_completion_tokens],
                                      cached_tokens: totals[:total_cached_tokens], steps: (calls.size unless calls.empty?),
                                      estimated_cost_usd: totals[:estimated_cost_usd], billed_cost_usd: nil)
    @children.sum(local, &:usage).with(billed_cost_usd: @result["billed_cost_usd"])
  end

  def reasoning_tokens
    return if @missing_child

    counts = [ totals[:total_reasoning_tokens], *@children.map(&:reasoning_tokens) ]
    counts.sum if counts.all?
  end

  private

  def read_streams(streams)
    last_index = -1
    streams.each_with_index do |stream, stream_index|
      stream.each do |event|
        payload = event[event["event"]]
        next unless payload.is_a?(Hash) && payload["conversation_id"] == @result["conversation_id"]

        case event["event"]
        when "step_update"
          index = payload["step_index"]
          next unless index.is_a?(Integer)

          @receipt_index ||= index - 1 if @receipt
          last_index = [ last_index, index ].max
          record_usage(index, payload["usage"]) if payload["step_type"] == "agent_response"
        when "result"
          # agy reports cumulative conversation usage, including on --conversation.
          counts = counters(payload["usage"])
          next if counts.empty?

          @receipt = counts
          @receipt_index = if stream_index == streams.size - 1
            Float::INFINITY
          elsif last_index >= 0
            last_index
          end
        end
      end
    end
  end

  def record_usage(index, counts)
    counts = counters(counts)
    return if counts.empty?

    @counts[index] = @counts.fetch(index, {}).merge(counts) { |_, old, current| [ old, current ].max }
  end

  def counters(usage)
    usage.to_h.slice("input_tokens", "output_tokens", "cache_read_tokens", "thinking_tokens").compact
  end

  def records
    entries = []
    last = {}
    @result.fetch("transcript").each do |record|
      index = record["step_index"]
      next unless index.is_a?(Integer)
      key = [ index, record["type"], record["source"] ]
      if (i = last[key])
        previous = entries[i]
        entries[i] = nil if previous == record || record["type"] == "PLANNER_RESPONSE" || !%w[DONE ERROR FAILED].include?(previous["status"])
      end
      last[key] = entries.size
      entries << record
    end
    entries.compact.sort_by.with_index { |r, i| [ r["step_index"], i ] }
  end

  def add_step(record, source)
    entry = { step_id: steps.size + 1, source:, timestamp: timestamp(record["created_at"]),
              message: message(record) }.compact
    @steps << entry
    entry
  end

  def message(record)
    content = text(record["content"])
    return content unless content.empty?
    return text(record["error"]) if record["error"]

    %w[ERROR FAILED].include?(record["status"]) ? "#{record['type']} failed" : ""
  end

  def text(value) = value.nil? || value.is_a?(String) ? value.to_s : JSON.generate(value)

  def timestamp(value)
    case value
    when Numeric then Time.at(value.abs >= 100_000_000_000 ? value / 1000.0 : value).utc.iso8601(3)
    when String then Time.iso8601(value).iso8601(3)
    end
  rescue ArgumentError, RangeError
    nil
  end

  def metrics(counts, model)
    input, output = counts.values_at("input_tokens", "output_tokens")
    cached = counts["cache_read_tokens"]
    prompt = input + cached if input && cached
    price = @result.dig("pricing", model)
    if price && (threshold = price["long_context_threshold"]) && prompt && prompt > threshold
      price = price.merge(price.fetch("long_context"))
    end
    if price && prompt && output && (cached.zero? || price["cached"])
      estimated_cost_usd = (input * price.fetch("input") + output * price.fetch("output") + cached * price["cached"].to_f) / 1_000_000.0
    end
    extra = counts.slice("thinking_tokens")
    extra[:estimated_cost_usd] = estimated_cost_usd if estimated_cost_usd
    { prompt_tokens: prompt, completion_tokens: output, cached_tokens: cached, cost_usd: @billed_call_cost_usd || estimated_cost_usd, extra: }.compact
  end

  def totals
    @totals ||= begin
      totals = {}
      counts = aggregate_counts
      if counts
        models = steps.filter_map { it[:model_name] }.uniq
        model = models.first || @model
        summary = metrics(counts, model)
        totals.merge!(total_prompt_tokens: summary[:prompt_tokens], total_completion_tokens: summary[:completion_tokens],
                      total_cached_tokens: summary[:cached_tokens], total_reasoning_tokens: counts["thinking_tokens"])
        threshold = @result.dig("pricing", model, "long_context_threshold")
        if models.size > 1 || (threshold && summary[:prompt_tokens] && summary[:prompt_tokens] > threshold)
          entries = steps.filter_map { it[:metrics] }
          estimates = entries.map { it.dig(:extra, :estimated_cost_usd) }
          if entries.size == response_indices.size && estimates.all? &&
             %i[prompt_tokens completion_tokens cached_tokens].all? { |key| entries.sum { it[key] } == summary[key] }
            cost = estimates.sum
          end
        else
          cost = summary.dig(:extra, :estimated_cost_usd)
        end
        totals[:estimated_cost_usd] = cost if cost
      end
      totals
    end
  end

  def aggregate_counts
    boundary = @receipt ? (@receipt_index || Float::INFINITY) : -1
    return if response_indices.any? { |index| index > boundary && !@counts.key?(index) }
    return if !@receipt && @counts.empty?

    earlier, later = @counts.partition { |index, _| index <= boundary }.map { it.map(&:last) }
    %w[input_tokens output_tokens cache_read_tokens thinking_tokens].filter_map do |key|
      baseline = @receipt ? @receipt[key] : 0
      next unless baseline && later.all? { it.key?(key) }

      baseline = [ baseline, earlier.sum { it[key].to_i } ].max
      [ key, baseline + later.sum { it.fetch(key) } ]
    end.to_h
  end
end
