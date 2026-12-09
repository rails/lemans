# frozen_string_literal: true

require "set"
require "time"

class CodexAgent::Rollout
  def self.metadata(records)
    records.find { it["type"] == "session_meta" }&.fetch("payload") || {}
  end

  def self.spawn(metadata)
    source = metadata["source"]
    source.dig("subagent", "thread_spawn") if source.is_a?(Hash) && source["subagent"].is_a?(Hash)
  end

  def self.recover(history)
    result = JSON.parse(history)
    rollouts = result["rollouts"] if result.is_a?(Hash)
    unless rollouts.is_a?(Hash) && rollouts.key?(result["thread_id"])
      raise Lemans::ConfigError, "codex: agent.result.json has no saved root rollout to recover"
    end

    result
  rescue JSON::ParserError => e
    raise Lemans::ConfigError, "codex: invalid recovery history: #{e.message}"
  end

  def self.restore(environment, result)
    result.fetch("rollouts").each do |id, records|
      meta = metadata(records)
      unless meta["id"] == id && id.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i)
        raise Lemans::ConfigError, "codex: invalid thread ID in saved rollout"
      end
      time = Time.iso8601(meta.fetch("timestamp")).utc
      dir = File.join(CodexAgent::STATE, "sessions", time.strftime("%Y/%m/%d"))
      path = File.join(dir, "rollout-#{time.strftime("%Y-%m-%dT%H-%M-%S")}-#{id}.jsonl")
      Tempfile.create("lemans-codex-rollout") do |file|
        records.each { file.puts(JSON.generate(it)) }
        file.flush
        environment.upload(file.path, path)
      end
    end
  rescue JSON::ParserError, KeyError, ArgumentError => e
    raise Lemans::ConfigError, "codex: invalid recovery history: #{e.message}"
  end

  def self.collect(environment, root_id)
    return {} unless root_id

    files = {}
    children = Hash.new { |hash, parent| hash[parent] = [] }
    listing = environment.exec!("find #{CodexAgent::STATE}/sessions -type f -name '*.jsonl' -print0")
    listing.output.split("\0").sort.each do |path|
      records = Tempfile.create("lemans-codex-rollout") do |file|
        environment.download(path, file.path)
        File.foreach(file.path).filter_map do |line|
          JSON.parse(line)
        rescue JSON::ParserError
          nil # A terminated process can leave its last line incomplete.
        end
      end
      meta = metadata(records)
      id = meta["id"] || (root_id if File.basename(path).end_with?("-#{root_id}.jsonl"))
      next unless id

      files[id] = records
      children[spawn(meta)&.dig("parent_thread_id")] << id
    end

    rollouts = {}
    pending = [ root_id ]
    until pending.empty?
      id = pending.pop
      rollouts[id] = files.fetch(id) if files.key?(id)
      pending.concat(children.delete(id) || [])
    end
    rollouts
  end

  attr_reader :steps, :spawn, :model, :metadata, :context_models, :step_usage

  def initialize(records, id:, model:, prices:, instruction: nil, fallback_usage: nil, billed_call_cost_usd: nil)
    @metadata = self.class.metadata(records)
    @spawn = self.class.spawn(@metadata)
    @model = model
    @prices = prices
    @billed_call_cost_usd = billed_call_cost_usd
    @steps = []
    @step_usage = {}.compare_by_identity
    @calls = {}
    @spawns = {}
    @responses = {}
    @context_models = Set.new
    @fallback_usage = fallback_usage
    boundary = @metadata["subagent_history_start_ordinal"] if @spawn
    records = records.select { it["ordinal"] && it["ordinal"] >= boundary } if boundary
    native_usage = records.any? { it["type"] == "token_usage_record" }
    calls_in_history = records.filter_map do |record|
      record.dig("payload", "call_id") if record["type"] == "response_item" && %w[function_call custom_tool_call].include?(record.dig("payload", "type"))
    end.to_set

    records.each do |record|
      payload = record["payload"]
      case record["type"]
      when "turn_context"
        @model = payload["model"] || @model
        @context_models << @model if @model
      when "response_item"
        response_item(payload, record["timestamp"])
      when "token_usage_record"
        next if payload["thread_id"] && payload["thread_id"] != id

        response_id = payload["response_id"]
        next if response_id && @responses.key?(response_id)

        @reported_total = payload["thread_token_usage"]
        if response_id
          @responses[response_id] = [ @model, payload["usage"] ]
        else
          @missing_response_id = true
        end
        finish_response(payload["usage"], record["timestamp"], response_id)
      when "event_msg"
        if payload["type"] == "token_count" && (info = payload["info"])
          @legacy_total = info["total_token_usage"] if info["total_token_usage"]
          finish_response(info["last_token_usage"], record["timestamp"], nil) if !native_usage && @step
        elsif payload["type"] == "item_completed" && payload.dig("item", "type") == "CollabAgentToolCall"
          collaboration_item(payload.fetch("item"), record["timestamp"], calls_in_history)
        end
      end
    end
    if instruction && @steps.none? { it[:source] == "user" }
      @steps.unshift({ source: "user", message: instruction })
    elsif @steps.empty?
      @steps << { source: "system", message: "No conversation items were recorded for this thread." }
    end
    @steps.each_with_index { |step, index| step[:step_id] = index + 1 }
  end

  def response_ids
    @responses.keys unless @missing_response_id || @responses.empty?
  end

  def link_children(targets)
    @steps.each do |step|
      step.dig(:observation, :results)&.each do |observation|
        target = @spawns[observation[:source_call_id]]
        observation[:subagent_trajectory_ref] = [ { trajectory_id: targets.fetch(target) } ] if targets.key?(target)
      end
    end
    @spawns.values - targets.keys
  end

  def totals
    return @reported_total if @reported_total
    usages = @responses.values.map(&:last)
    if !@missing_response_id && usages.any? && usages.all?
      return usages.flat_map(&:keys).uniq.to_h do |key|
        values = usages.map { it[key] }
        [ key, (values.sum if values.all?) ]
      end.compact
    end
    @legacy_total || @fallback_usage
  end

  def cost(tokens)
    return if @missing_response_id

    costs = @responses.values.map { |model, usage| price(model, usage) }
    return costs.sum if costs.any? && costs.all?

    models = @responses.values.map(&:first).uniq
    model = models.first || @model
    price(model, tokens) if models.size <= 1 && !@prices.dig(model, "long_context")
  end

  private

  def collaboration_item(item, timestamp, calls_in_history)
    id = item.fetch("id")
    tool = item.fetch("tool")
    if tool == "spawn_agent" && (target = item["receiver_thread_ids"]&.first)
      @spawns[id] = target
    end
    return if calls_in_history.include?(id)

    # Code-mode can dispatch a subagent tool inside a single model tool call.
    @steps << { source: "agent", message: "", timestamp:, llm_call_count: 0,
                tool_calls: [ { tool_call_id: id, function_name: tool, arguments: item.slice("prompt", "model", "receiver_thread_ids") } ],
                observation: { results: [ { source_call_id: id, content: JSON.generate(item.slice("status", "agents_states")) } ] } }.compact
  end

  def price(model, usage)
    rates = @prices[model]
    return unless rates && usage && usage["input_tokens"] && usage["output_tokens"]

    if rates["long_context_threshold"] && usage["input_tokens"] > rates.fetch("long_context_threshold")
      rates = rates.merge(rates.fetch("long_context"))
    end
    cached = usage["cached_input_tokens"]
    return unless cached
    written = usage["cache_write_input_tokens"].to_i
    # Codex includes cache reads/writes in input and reasoning in output.
    uncached = usage.fetch("input_tokens") - cached - written
    (uncached * rates.fetch("input") + cached * rates.fetch("cache_read") +
      written * rates.fetch("cache_write") + usage.fetch("output_tokens") * rates.fetch("output")) / 1_000_000.0
  end

  def agent_step(timestamp)
    @step ||= begin
      step = { source: "agent", message: "", model_name: @model, timestamp: }.compact
      step[:metrics] = { cost_usd: @billed_call_cost_usd } if @billed_call_cost_usd
      @steps << step
      step
    end
  end

  def finish_response(usage, timestamp, id)
    step = agent_step(timestamp)
    step[:llm_call_count] = 1
    step[:extra] = { response_id: id } if id
    if usage
      @step_usage[step] = usage
      estimated_cost_usd = price(@model, usage)
      step[:metrics] = { prompt_tokens: usage["input_tokens"], completion_tokens: usage["output_tokens"],
                         cached_tokens: usage["cached_input_tokens"], cost_usd: @billed_call_cost_usd || estimated_cost_usd }.compact
      detail = usage.slice("reasoning_output_tokens", "cache_write_input_tokens")
      detail[:estimated_cost_usd] = estimated_cost_usd if estimated_cost_usd
      step[:metrics][:extra] = detail unless detail.empty?
    end
    @step = nil
  end

  def response_item(item, timestamp)
    case item["type"]
    when "message"
      text = content(item["content"])
      if item["role"] == "assistant"
        step = agent_step(timestamp)
        step[:message] = [ step[:message], text ].reject(&:empty?).join("\n\n")
      else
        @step = nil
        source = item["role"] == "user" ? "user" : "system"
        @steps << { source:, message: text, timestamp: }.compact
      end
    when "reasoning"
      summary = content(item["summary"] || [])
      return if summary.empty?

      step = agent_step(timestamp)
      step[:reasoning_content] = [ step[:reasoning_content], summary ].compact.join("\n")
    when "function_call", "custom_tool_call", "web_search_call", "local_shell_call", "tool_search_call"
      step = agent_step(timestamp)
      id = item["call_id"] || item["id"] || "call-#{@calls.size + 1}"
      name = item["name"] || item.fetch("type")
      arguments = parse_json(item["arguments"] || item["input"] || item["action"] || {})
      arguments = { input: arguments } unless arguments.is_a?(Hash)
      call = { tool_call_id: id, function_name: [ item["namespace"], name ].compact.join("."), arguments: }
      (step[:tool_calls] ||= []) << call
      @calls[id] = [ step, name ]
    when "function_call_output", "custom_tool_call_output", "tool_search_output"
      id = item["call_id"]
      step, name = @calls[id]
      return unless step

      output = content(item["output"] || item["tools"])
      observation = step[:observation] ||= { results: [] }
      observation[:results] << { source_call_id: id, content: output }
      if name == "spawn_agent" && (result = parse_json(output)).is_a?(Hash)
        target = result["agent_id"] || result["task_name"]
        @spawns[id] ||= target if target
      end
    end
  end

  def content(value)
    return value if value.is_a?(String)
    return JSON.generate(value) unless value.is_a?(Array)

    value.map do |part|
      case part
      when String then part
      when Hash then part["text"] || JSON.generate(part)
      else JSON.generate(part)
      end
    end.join("\n")
  end

  def parse_json(value)
    value.is_a?(String) ? JSON.parse(value) : value
  rescue JSON::ParserError
    value
  end
end
