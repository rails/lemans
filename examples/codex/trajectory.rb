# frozen_string_literal: true

class CodexAgent::Trajectory
  attr_accessor :session_id

  def initialize(result)
    @result = result
    @root_id = result["thread_id"]
    @session_id = result["session_id"] || @root_id
    @prices = result.fetch("pricing", {})
    @priced_models = []
    records = result.fetch("rollouts") { raise ArgumentError, "Codex result has no saved rollouts to replay" }
    @children = records.keys.reject { it == @root_id }.group_by do |id|
      CodexAgent::Rollout.spawn(CodexAgent::Rollout.metadata(records.fetch(id)))&.dig("parent_thread_id")
    end
    @document, = build(@root_id)
    if @document.dig(:final_metrics, :total_cost_usd) && @priced_models.any?
      rates = @priced_models.uniq.map { @prices.fetch(it) }
      @cost_source = Lemans::Result::CostSource.build(name: :model_registry, model: @result["model"],
                                                      priced_as: rates.map { it.fetch("priced_as") }.join(", "),
                                                      registry: rates.first.fetch("registry"))
      @document[:final_metrics][:extra][:cost_source] = @cost_source.to_h
    end
  end

  def to_atif
    outcome = @result["outcome"]
    exit_code = @result["exit_code"] || { "completed" => 0, "agent_timeout" => 124, "agent_error" => 1 }[outcome]
    extra = { codex_thread_id: @root_id, status: outcome == "completed" ? "turn.completed" : "incomplete",
              turn_status: @result["status"], outcome:, exit_code:, error: @result["error"] }.compact
    @document.merge(session_id:, extra: @document.fetch(:extra, {}).merge(extra),
                    notes: "Token and cost totals include subagents. Costs are estimates using the recorded model prices.").compact
  end

  def usage
    metrics = @document.fetch(:final_metrics)
    input, output, cached, cost = metrics.values_at(:total_prompt_tokens, :total_completion_tokens, :total_cached_tokens, :total_cost_usd)
    calls = metrics.dig(:extra, :model_calls)
    return unless input && output && cached && calls

    Lemans::Result::Usage.new(input_tokens: input, output_tokens: output, cached_tokens: cached,
                              steps: calls, cost_usd: cost, cost_source: @cost_source)
  end

  private

  def build(id)
    root = id == @root_id
    records = @result.fetch("rollouts").fetch(id, [])
    rollout = CodexAgent::Rollout.new(records, id:, prices: @prices, model: (@result.fetch("model").split("#", 2).first if root),
                                      instruction: (@result["instruction"] if root), rpc_usage: (rpc_usage if root))
    tokens = rollout.totals
    @priced_models.concat(rollout.priced_models)
    totals = {
      total_prompt_tokens: tokens&.fetch("input_tokens", nil), total_completion_tokens: tokens&.fetch("output_tokens", nil),
      total_cached_tokens: tokens&.fetch("cached_input_tokens", nil), total_cost_usd: rollout.cost(tokens),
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
    extra = totals.slice(:total_reasoning_tokens, :total_cache_write_tokens).compact
    extra[:model_calls] = calls.size if calls
    metrics = totals.except(:total_reasoning_tokens, :total_cache_write_tokens).compact.merge(total_steps: rollout.steps.size, extra:)
    identity = rollout.metadata.merge(rollout.spawn || {}).slice("agent_path", "agent_nickname", "agent_role")
    identity["adapter_version"] = @result["adapter_version"]
    document = {
      schema_version: "ATIF-v1.7", trajectory_id: id,
      agent: { name: CodexAgent::NAME, version: rollout.metadata["cli_version"] || @result["version"] || "unknown",
               model_name: root ? @result["model"] : rollout.model, extra: identity.compact }.compact,
      steps: rollout.steps, final_metrics: metrics
    }.compact
    document[:subagent_trajectories] = children unless children.empty?
    document[:extra] = { missing_subagents: missing } unless missing.empty?
    [ document, calls ]
  end

  def rpc_usage
    @result["rpc_usage"]&.transform_keys { |key| key.gsub(/[A-Z]/) { |letter| "_#{letter.downcase}" } }
  end
end
