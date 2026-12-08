# frozen_string_literal: true

require "time"

class ClaudeCodeAgent::Recovery
  attr_reader :result, :id, :trajectory, :usage, :elapsed

  def self.session_path?(path, id)
    return false if path.include?("\0") || (path.split("/") & %w[. ..]).any?

    path.match?(%r{\A[^/]+/(?:#{Regexp.escape(id)}\.jsonl|#{Regexp.escape(id)}/(?:session\.jsonl|(?:[^/]+/)*subagents/[^/]+\.jsonl))\z})
  end

  def initialize(history)
    @result = JSON.parse(history)
    @id = @result["session_id"] if @result.is_a?(Hash)
    unless @id.is_a?(String) && @id.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i)
      raise Lemans::ConfigError, "claude-code: invalid native session ID in recovery history"
    end
    files = @result["session_files"]
    unless files.is_a?(Hash) && files.all? { |path, rows| self.class.session_path?(path, id) && rows.is_a?(Array) && rows.all?(Hash) }
      raise Lemans::ConfigError, "claude-code: missing or invalid native session files in recovery history"
    end
    root = files.reject { |path, _| path.include?("/subagents/") }.values.flatten(1)
    unless root.any? { |r| %w[user assistant].include?(r["type"]) && r["message"].is_a?(Hash) && !r["isSidechain"] }
      raise Lemans::ConfigError, "claude-code: no saved root conversation to recover"
    end

    @trajectory = ClaudeCodeAgent::Trajectory.new(@result)
    @checkpoint = root.reverse_each.find { it["type"] == "cost-state" } || {}
    @usage = @trajectory.usage
    @elapsed = @result.dig("timing", "executor_elapsed_seconds") || legacy_elapsed(root)
  rescue JSON::ParserError
    raise Lemans::ConfigError, "claude-code: invalid JSON in recovery history"
  rescue ArgumentError, TypeError => e
    raise Lemans::ConfigError, "claude-code: invalid recovery history: #{e.message}"
  end

  def restore(environment, projects)
    result.fetch("session_files").each do |relative, records|
      Tempfile.create("lemans-claude-resume") do |file|
        records.each { file.puts(JSON.generate(it)) }
        file.flush
        environment.upload(file.path, File.join(projects, relative))
      end
    end
  end

  def token_baseline
    extra = trajectory.final_metrics.fetch(:extra)
    counts = usage.to_h.slice(:input_tokens, :output_tokens, :cached_tokens).merge(
      cache_write_tokens: extra["total_cache_creation_input_tokens"], reasoning_tokens: extra[:total_reasoning_tokens]
    ).compact
    { "prior_usage" => counts.transform_keys(&:to_s), "checkpoint_models" => @checkpoint.fetch("modelUsage", {}) }
  end

  def cost_baseline(report)
    cost = usage.estimated_cost_usd
    baseline = { "prior_usd" => cost, "prior_source" => trajectory.estimated_cost_source }
    unless ClaudeCodeAgent::Trajectory.list_receipt?(report)
      baseline["prior_message_ids"] = trajectory.steps.filter_map { it.dig(:extra, :message_id) }
    end
    if ClaudeCodeAgent::Trajectory.reprice_receipt?(report)
      baseline["checkpoint_model_usage"] = @checkpoint.fetch("modelUsage", {})
    elsif ClaudeCodeAgent::Trajectory.list_receipt?(report)
      baseline["checkpoint_usd"] = @checkpoint["totalCostUSD"].to_f
    end
    baseline
  end

  private

  def legacy_elapsed(root)
    return result["duration_ms"] / 1000.0 if result["duration_ms"]
    timestamps = root.filter_map { |r| Time.iso8601(r["timestamp"]) if r["timestamp"] }
    timestamps.empty? ? 0.0 : timestamps.max - timestamps.min
  end
end
