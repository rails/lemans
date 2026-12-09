# frozen_string_literal: true

class CodexAgent::Trajectory
  TOKEN_DETAILS = { "cache_write_input_tokens" => :cache_write_input_tokens, "reasoning_output_tokens" => :reasoning_output_tokens,
                    "total_tokens" => :native_total_tokens }.freeze

  attr_accessor :session_id
  attr_reader :model_usage

  def initialize(result)
    @result = result
    @root_id = result["thread_id"]
    @session_id = result["session_id"] || @root_id
    @prices = result.fetch("pricing", {})
    records = result.fetch("rollouts") { raise ArgumentError, "Codex result has no saved rollouts to replay" }
    @children = records.keys.reject { it == @root_id }.group_by do |id|
      CodexAgent::Rollout.spawn(CodexAgent::Rollout.metadata(records.fetch(id)))&.dig("parent_thread_id")
    end
    @model_usage = {}
    @document, _, @totals = build(@root_id)
  end

  def to_atif
    outcome = @result["outcome"]
    exit_code = @result["exit_code"] || { "completed" => 0, "agent_timeout" => 124, "agent_error" => 1 }[outcome]
    extra = { codex_thread_id: @root_id, status: outcome == "completed" ? "turn.completed" : "incomplete",
              turn_status: @result["status"], outcome:, exit_code:, error: @result["error"] }.compact
    @document.merge(session_id:, extra: @document.fetch(:extra, {}).merge(extra),
                    notes: "Steps count model calls across this thread and its subagents. Estimates use the recorded API list prices.").compact
  end

  def usage
    metrics = @document.fetch(:final_metrics)
    input, output, cached = metrics.values_at(:total_prompt_tokens, :total_completion_tokens, :total_cached_tokens)
    calls = metrics.dig(:extra, :model_calls)
    Lemans::Result::Usage.new(input_tokens: input, output_tokens: output, cached_tokens: cached, steps: calls,
                              estimated_cost_usd: metrics.dig(:extra, :estimated_cost_usd), billed_cost_usd: @result["billed_cost_usd"])
  end

  def result_usage = usage.as_json.merge(@totals.slice(*TOKEN_DETAILS.values))

  private

  def token_details(tokens) = tokens.to_h.slice(*TOKEN_DETAILS.keys).transform_keys(TOKEN_DETAILS)

  def sum_counters(rows)
    rows.flat_map(&:keys).uniq.to_h do |field|
      counts = rows.map { it[field] }
      [ field, (counts.sum if counts.all?) ]
    end
  end

  def record_thread_usage(rollout, tokens, local)
    responses = rollout.steps.select { it[:source] == "agent" && it[:llm_call_count] != 0 }
    rows = responses.group_by { it[:model_name] }.transform_values do |steps|
      receipts = steps.map do |step|
        counts = rollout.step_usage[step].to_h
        { input_tokens: counts["input_tokens"], output_tokens: counts["output_tokens"], cached_tokens: counts["cached_input_tokens"],
          steps: step[:llm_call_count], estimated_cost_usd: step.dig(:metrics, :extra, :estimated_cost_usd),
          billed_cost_usd: local[:billed_cost_usd] }.merge(token_details(counts))
      end
      sum_counters(receipts)
    end
    recorded = sum_counters(rows.values)
    details = recorded.slice(*TOKEN_DETAILS.values)
    unless %i[input_tokens output_tokens].all? { |key| local[key] && recorded[key] == local[key] }
      details.transform_values! { nil }
    end
    details.merge!(token_details(tokens))
    thread_totals = local.merge(details)
    if rows.empty? && tokens && rollout.context_models.size <= 1
      rows[rollout.model] = thread_totals.dup
    elsif rollout.context_models.any? { |model| !rows.key?(model) }
      rows[nil] ||= {}
    end
    if rows.one?
      rows.values.first.merge!(thread_totals.compact)
    else
      thread_totals.compact.each do |field, total|
        missing, known = rows.values.partition { it[field].nil? }
        remainder = total - known.sum { it.fetch(field) }
        next if remainder.zero? || (total.is_a?(Float) && remainder.abs <= total.abs * 1e-12)
        if missing.one? && remainder.positive?
          missing.first[field] = remainder
        elsif missing.empty? || remainder.negative?
          rows.each_value { it[field] = nil }
        end
      end
    end
    @model_usage.merge!(rows.except(nil)) { |_, previous, current| sum_counters([ previous, current ]) }
    details
  end

  def build(id)
    root = id == @root_id
    records = @result.fetch("rollouts").fetch(id, [])
    billed_call_cost_usd = 0.0 if @result["billed_cost_usd"] == 0
    rollout = CodexAgent::Rollout.new(records, id:, prices: @prices, billed_call_cost_usd:, model: (@result.fetch("model").split("#", 2).first if root),
                                      instruction: (@result["instruction"] if root), fallback_usage: (fallback_usage if root))
    tokens = rollout.totals
    totals = {
      total_prompt_tokens: tokens&.fetch("input_tokens", nil), total_completion_tokens: tokens&.fetch("output_tokens", nil),
      total_cached_tokens: tokens&.fetch("cached_input_tokens", nil), estimated_cost_usd: rollout.cost(tokens)
    }

    calls = rollout.response_ids
    local = { input_tokens: totals[:total_prompt_tokens], output_tokens: totals[:total_completion_tokens], cached_tokens: totals[:total_cached_tokens],
              steps: calls&.size, estimated_cost_usd: totals[:estimated_cost_usd], billed_cost_usd: billed_call_cost_usd }
    totals.merge!(record_thread_usage(rollout, tokens, local))
    targets = {}
    children = @children.fetch(id, []).map do |child_id|
      child, child_calls, child_totals = build(child_id)
      totals = sum_counters([ totals, child_totals ])
      calls = calls && child_calls && (calls | child_calls)
      targets[child_id] = child_id
      path = child.dig(:agent, :extra, "agent_path")
      targets[path] = child_id if path
      child
    end
    missing = rollout.link_children(targets)
    unless missing.empty?
      totals.transform_values! { nil }
      calls = nil
    end
    extra = { total_reasoning_tokens: totals[:reasoning_output_tokens], total_cache_write_tokens: totals[:cache_write_input_tokens],
              estimated_cost_usd: totals[:estimated_cost_usd] }.compact
    extra[:model_calls] = calls.size if calls
    billed_cost_usd = root ? @result["billed_cost_usd"] : billed_call_cost_usd
    metrics = totals.slice(:total_prompt_tokens, :total_completion_tokens, :total_cached_tokens)
                    .merge(total_steps: calls&.size, total_cost_usd: billed_cost_usd || totals[:estimated_cost_usd], extra:).compact
    identity = rollout.metadata.merge(rollout.spawn || {}).slice("agent_path", "agent_nickname", "agent_role")
    identity["adapter_version"] = @result["adapter_version"]
    document = {
      schema_version: "ATIF-v1.7", trajectory_id: id,
      agent: { name: CodexAgent::NAME, version: rollout.metadata["cli_version"] || @result["version"] || "unknown",
               model_name: root ? @result["model"] : rollout.model, extra: identity.compact }.compact,
      steps: rollout.steps, final_metrics: metrics, notes: "Steps count model calls across this thread and its subagents."
    }.compact
    document[:subagent_trajectories] = children unless children.empty?
    document[:extra] = { missing_subagents: missing } unless missing.empty?
    [ document, calls, totals ]
  end

  def fallback_usage
    @result["turn_usage"] || @result["rpc_usage"]&.transform_keys { |key| key.gsub(/[A-Z]/) { |letter| "_#{letter.downcase}" } }
  end
end
