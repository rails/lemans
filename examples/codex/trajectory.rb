# frozen_string_literal: true

class CodexAgent::Trajectory
  attr_accessor :session_id

  def initialize(result)
    @result = result
    @root_id = result["thread_id"]
    @session_id = result["session_id"] || @root_id
    @prices = result.fetch("pricing", {})
    records = result.fetch("rollouts") { raise ArgumentError, "Codex result has no saved rollouts to replay" }
    @children = records.keys.reject { it == @root_id }.group_by do |id|
      CodexAgent::Rollout.spawn(CodexAgent::Rollout.metadata(records.fetch(id)))&.dig("parent_thread_id")
    end
    @document, = build(@root_id)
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

  private

  def build(id)
    root = id == @root_id
    records = @result.fetch("rollouts").fetch(id, [])
    billed_call_cost_usd = 0.0 if @result["billed_cost_usd"] == 0
    rollout = CodexAgent::Rollout.new(records, id:, prices: @prices, billed_call_cost_usd:, model: (@result.fetch("model").split("#", 2).first if root),
                                      instruction: (@result["instruction"] if root), fallback_usage: (fallback_usage if root))
    tokens = rollout.totals
    totals = {
      total_prompt_tokens: tokens&.fetch("input_tokens", nil), total_completion_tokens: tokens&.fetch("output_tokens", nil),
      total_cached_tokens: tokens&.fetch("cached_input_tokens", nil), estimated_cost_usd: rollout.cost(tokens),
      total_reasoning_tokens: tokens&.fetch("reasoning_output_tokens", nil),
      total_cache_write_tokens: tokens&.fetch("cache_write_input_tokens", nil)
    }

    calls = rollout.response_ids
    targets = {}
    children = @children.fetch(id, []).map do |child_id|
      child, child_calls = build(child_id)
      child_metrics = child.fetch(:final_metrics)
      totals.each_key do |key|
        count = child_metrics[key] || child_metrics[:extra][key]
        totals[key] = totals[key] && count && totals[key] + count
      end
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
    extra = totals.slice(:total_reasoning_tokens, :total_cache_write_tokens, :estimated_cost_usd).compact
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
    [ document, calls ]
  end

  def fallback_usage
    @result["turn_usage"] || @result["rpc_usage"]&.transform_keys { |key| key.gsub(/[A-Z]/) { |letter| "_#{letter.downcase}" } }
  end
end
