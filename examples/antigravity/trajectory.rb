# frozen_string_literal: true

require "time"

class AntigravityAgent::Trajectory
  attr_accessor :session_id
  attr_reader :steps, :response_indices

  def initialize(result)
    @result = result
    @session_id = result["atif_session_id"] || result["conversation_id"]
    @steps = []
    @response_indices = []
    @model = result.fetch("model").split("#", 2).first
    @counts = {}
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
        entry[:metrics] = metrics(@counts[index], entry[:model_name]) if @counts[index]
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
          (@steps.last[:observation] ||= { results: [] })[:results] << observation
        elsif record["content"] || record["error"] || %w[ERROR FAILED].include?(record["status"])
          add_step(record, "system")[:extra] = record.slice("type", "status")
        end
      end
    end
  end

  def to_atif
    { schema_version: "ATIF-v1.7", session_id:, agent: { name: AntigravityAgent::NAME, version: @result["version"], model_name: @model },
      steps:, final_metrics: totals, extra: { conversation_id: @result["conversation_id"], outcome: @result["outcome"], error: @result["error"] }.compact }
  end

  def measured_response?(indices) = indices.any? { @counts.key?(it) }

  def usage
    return unless totals[:total_prompt_tokens]

    Lemans::Result::Usage.new(input_tokens: totals[:total_prompt_tokens], output_tokens: totals[:total_completion_tokens],
                              cached_tokens: totals[:total_cached_tokens], steps: (response_indices | @counts.keys).size,
                              cost_usd: totals[:total_cost_usd], cost_source: @cost_source)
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
          counts = payload["usage"]
          next unless counts && counts.key?("input_tokens") && counts.key?("output_tokens")

          @receipt = @receipt.to_h.merge(counts.compact) { |_, old, current| [ old, current ].max }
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
    return unless counts && counts.key?("input_tokens") && counts.key?("output_tokens")

    @counts[index] = @counts.fetch(index, {}).merge(counts.compact) { |_, old, current| [ old, current ].max }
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
    cached = counts["cache_read_tokens"].to_i
    price = @result.dig("pricing", model)
    if price && (cached.zero? || price["cached"])
      cost = (input * price.fetch("input") + output * price.fetch("output") + cached * price["cached"].to_f) / 1_000_000.0
    end
    { prompt_tokens: input + cached, completion_tokens: output, cached_tokens: cached, cost_usd: cost, extra: counts.slice("thinking_tokens") }.compact
  end

  def totals
    @totals ||= begin
      totals = { total_steps: steps.size }
      counts = aggregate_counts
      if counts
        models = steps.filter_map { it[:model_name] }.uniq
        summary = metrics(counts, models.size == 1 ? models.first : @model)
        totals.merge!(total_prompt_tokens: summary[:prompt_tokens], total_completion_tokens: summary[:completion_tokens],
                      total_cached_tokens: summary[:cached_tokens])
        cost = summary[:cost_usd] if models.size <= 1
        if models.size > 1
          entries = steps.filter_map { it[:metrics] }
          if entries.size == response_indices.size && entries.all? { it[:cost_usd] } &&
             %i[prompt_tokens completion_tokens cached_tokens].all? { |key| entries.sum { it[key] } == summary[key] }
            cost = entries.sum { it[:cost_usd] }
          end
        end
        if cost
          prices = (models.empty? ? [ @model ] : models).map { @result.fetch("pricing").fetch(it) }
          @cost_source = Lemans::Result::CostSource.build(name: :model_registry, model: @model, priced_as: prices.map { it["model"] }.uniq.join(", "),
                                                         registry: prices.first["registry"])
          totals.merge!(total_cost_usd: cost, extra: { cost_source: @cost_source.to_h })
        end
      end
      totals
    end
  end

  def aggregate_counts
    boundary = @receipt ? (@receipt_index || Float::INFINITY) : -1
    return if response_indices.any? { |index| index > boundary && !@counts.key?(index) }
    return if !@receipt && @counts.empty?

    earlier, later = @counts.partition { |index, _| index <= boundary }
    %w[input_tokens output_tokens cache_read_tokens].to_h do |key|
      recorded = earlier.sum { |_, counts| counts[key].to_i }
      baseline = [ @receipt&.fetch(key, nil).to_i, recorded ].max
      [ key, baseline + later.sum { |_, counts| counts[key].to_i } ]
    end
  end
end
