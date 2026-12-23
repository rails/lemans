# frozen_string_literal: true

require "test_helper"
require_relative "../../examples/claude-code"

class ClaudeCodeTest < Minitest::Test
  include BenchFixture

  class TestClaudeEnvironment < TestEnvironment
    attr_accessor :report, :status, :diagnostic, :sessions, :duration
    attr_reader :args, :launch_env

    def upload(local_path, remote_path)
      super
      files[remote_path] = File.read(local_path)
    end

    def exec(command, env: {}, **)
      result = super
      case command
      when /claude -p /
        @args = Shellwords.split(command)
        @launch_env = command_envs.last
        id = args.fetch((args.index("--resume") || args.index("--session-id")) + 1)
        sessions.each do |path, text|
          remote = "#{launch_env.fetch('CLAUDE_CONFIG_DIR')}/projects/#{path.gsub('SESSION', id)}"
          files[remote] = files[remote].to_s + text
        end
        reports = [ report ].flatten.compact.map { { modelUsage: { "test-model" => { costBasis: "list" } } }.merge(it, session_id: id) }
        events = [ { type: "system", subtype: "init" }, *reports ].map { JSON.generate(it) }
        result.with(output: "#{events.join("\n#{diagnostic}")}\n#{diagnostic}", exit_code: status || 0, duration: duration || 0)
      when /find .* -print0/ then result.with(output: files.keys.join("\0"))
      else result
      end
    end
  end

  def sandbox = TestClaudeEnvironment.new(env: @agent.env)

  def setup
    @previous_key = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "disposable-claude-test-key"
    @profile = Lemans::Config::Agent.new("claude-code", "test-model")
    @agent = Lemans::Agents.build("claude-code", profile: @profile)
    @task = load_task
    @environment = sandbox
    @environment.report = { type: "result", subtype: "success", total_cost_usd: 0.01 }
    @environment.sessions = { "-app/SESSION.jsonl" => JSON.generate(type: "user", message: { content: "Fix this.\n" }) }
  end

  def teardown
    ENV["ANTHROPIC_API_KEY"] = @previous_key
  end

  def test_executor_requirements
    assert_predicate ClaudeCodeAgent, :recoverable?
    assert_equal @profile.model, @agent.model
  end

  def test_subscription_and_api_key_costs
    @environment.sessions["-app/SESSION.jsonl"] = JSON.generate(assistant("one"))
    rates = { "input" => 1, "output" => 2 }
    credentials = { "CLAUDE_CODE_OAUTH_TOKEN" => "test-oauth" }
    @agent.stub(:model_price, rates) do
      response = ENV.stub(:slice, credentials) { @agent.run(@task, @environment) }
      raw = JSON.parse(response.raw_result)
      replay = ClaudeCodeAgent::Trajectory.new(raw)
      atif = replay.to_atif

      assert_equal [ 0.0, 0.01 ], raw.fetch_values("billed_cost_usd", "estimated_cost_usd")
      assert_equal response.usage, replay.usage
      assert_equal 0.0, atif.dig(:final_metrics, :total_cost_usd)
      assert_equal 0.01, atif.dig(:final_metrics, :extra, :estimated_cost_usd)
      assert_equal "claude_code_estimate", atif.dig(:final_metrics, :extra, :estimated_cost_source)
      refute atif.dig(:final_metrics, :extra, :cost_from_cli_result)
      assert_equal 0.0, atif.dig(:steps, 0, :metrics, :cost_usd)
      assert_in_delta 0.000002, atif.dig(:steps, 0, :metrics, :extra, :estimated_cost_usd), 1e-12
      assert_empty ATIFSchema.errors(atif)

      credentials["ANTHROPIC_API_KEY"] = "test-key"
      api_run = ENV.stub(:slice, credentials) { @agent.run(@task, @environment) }
      assert_nil api_run.usage.billed_cost_usd
      assert_equal 0.01, api_run.trajectory.to_atif.dig(:final_metrics, :total_cost_usd)
      assert api_run.trajectory.to_atif.dig(:final_metrics, :extra, :cost_from_cli_result)
    end
  end

  def test_native_limits
    @profile.step_limit = 3
    @profile.max_output_tokens = 4096
    @profile.exec_timeout = 4
    @profile.cost_limit = 0.25
    _, warning = capture_io { @agent = Lemans::Agents.build("claude-code", profile: @profile) }
    @agent.run(@task, @environment)

    assert_equal "claude-code plugin does not support agent.cost_limit during execution.\n", warning
    assert_equal "3", @environment.args.fetch(@environment.args.index("--max-turns") + 1)
    refute_includes @environment.args, "--max-budget-usd"
    assert_equal %w[4000 4000 4096], @environment.launch_env.values_at("BASH_DEFAULT_TIMEOUT_MS", "BASH_MAX_TIMEOUT_MS", "CLAUDE_CODE_MAX_OUTPUT_TOKENS")
  end

  def test_usage_by_model_includes_receipted_subagent
    counts = { "inputTokens" => 3, "cacheReadInputTokens" => 5, "cacheCreationInputTokens" => 2, "outputTokens" => 1,
               "costBasis" => "list", "costUSD" => 0.02, "cacheCreationEphemeral5mInputTokens" => 2,
               "cacheCreationEphemeral1hInputTokens" => 0, "thinkingTokens" => 0, "webSearchRequests" => 0 }
    @environment.sessions["-app/SESSION.jsonl"] = JSON.generate(assistant("one"))
    @environment.report = { type: "result", subtype: "success", total_cost_usd: 0.07, usage: { output_tokens: 1 },
                            subagent_stats: { spawned: 1 }, modelUsage: { "test-model" => counts,
                            "child-model" => counts.merge("inputTokens" => 10, "outputTokens" => 4, "costUSD" => 0.05, "thinkingTokens" => 3,
                                                         "cacheCreationEphemeral5mInputTokens" => 0, "cacheCreationEphemeral1hInputTokens" => 2,
                                                         "webSearchRequests" => 1) } }
    response = @agent.run(@task, @environment)
    raw = JSON.parse(response.raw_result)

    assert_equal({ "output_tokens" => 1 }, raw.fetch("native_usage"))
    core = response.usage.as_json.transform_keys(&:to_s)
    assert_equal core, raw.fetch("usage").slice(*core.keys)
    assert_equal [ 27, 5, 10 ], raw.fetch("usage").fetch_values("input_tokens", "output_tokens", "cached_tokens")
    models = raw.fetch("model_usage")
    assert_equal [ 10, 1, 5, 0.02 ], models.fetch("test-model").fetch_values("input_tokens", "output_tokens", "cached_tokens", "estimated_cost_usd")
    assert_equal [ 17, 4, 5, 0.05 ], models.fetch("child-model").fetch_values("input_tokens", "output_tokens", "cached_tokens", "estimated_cost_usd")
    assert_nil models.fetch("child-model").fetch("steps")
    details = %w[uncached_input_tokens cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens reasoning_tokens web_search_requests]
    assert_equal [ 13, 4, 2, 2, 3, 1 ], raw.fetch("usage").fetch_values(*details)
    assert_equal [ 3, 2, 2, 0, 0, 0 ], models.fetch("test-model").fetch_values(*details)
    assert_equal [ 10, 2, 0, 2, 3, 1 ], models.fetch("child-model").fetch_values(*details)
    refute raw.fetch("usage").key?("web_fetch_requests")
  end

  def test_native_recovery
    @profile.step_limit = 1
    @profile.timeout = 90
    @profile.cost_limit = 0.1
    @environment.report = { type: "result", subtype: "error_max_turns", num_turns: 2, total_cost_usd: 0.25, duration_ms: 10_000 }
    @environment.sessions = {
      "-app/SESSION.jsonl" => [ { type: "user", message: { content: @task.instruction } }, assistant("first"),
                                { type: "cost-state", totalCostUSD: 0.25 } ].map { JSON.generate(it) }.join("\n"),
      "-app/SESSION/subagents/agent-worker.jsonl" => JSON.generate(assistant("child"))
    }
    @environment.duration = 12
    first = @agent.run(@task, @environment)
    previous = JSON.parse(first.raw_result)
    previous.delete("timing")
    previous["pricing"] = { "test-model" => { "registry" => "original" } }
    restarted = sandbox
    restarted.report = { type: "result", subtype: "success", total_cost_usd: 0.4, num_turns: 1 }
    restarted.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("second")) }
    restarted.duration = 7
    response = ENV.stub(:slice, { "CLAUDE_CODE_OAUTH_TOKEN" => "test-oauth" }) { @agent.run(@task, restarted, history: JSON.generate(previous)) }
    raw = JSON.parse(response.raw_result)
    args = restarted.args
    id = previous.fetch("session_id")

    assert_equal :completed, response.outcome.status
    assert_equal id, args.fetch(args.index("--resume") + 1)
    refute_includes args, "--session-id"
    assert_includes args.fetch(args.index("-p") + 1), "Continue the interrupted task"
    refute_includes args, @task.instruction
    [ @environment.args, args ].each do |argv|
      assert_includes argv, "--dangerously-skip-permissions"
      assert_equal "1", argv.fetch(argv.index("--max-turns") + 1)
      refute_includes argv, "--max-budget-usd"
    end
    assert_equal 80, restarted.timeouts.first
    assert_equal previous["session_files"].keys.sort, restarted.uploads.map { it.last.delete_prefix("#{ClaudeCodeAgent::PROJECTS}/") }.sort
    previous["session_files"].each { |path, rows| assert_equal rows, raw.fetch("session_files").fetch(path).first(rows.size) }
    assert_equal previous["pricing"], raw["pricing"]
    assert_equal 17, raw.dig("timing", "executor_elapsed_seconds")
    assert_equal [ 3, 3, 0.4 ], response.usage.to_h.values_at(:steps, :output_tokens, :estimated_cost_usd)
    assert_nil response.usage.billed_cost_usd
    replay = ClaudeCodeAgent::Trajectory.new(raw)
    assert_equal response.usage, replay.usage
    assert_equal response.trajectory.to_atif, replay.to_atif
  end

  def test_interrupted_recoveries
    @environment.sessions["-app/SESSION.jsonl"] += "\n" + JSON.generate(assistant("one"))
    @environment.report = nil
    @environment.status = 137
    @environment.duration = 2
    first = JSON.parse(@agent.run(@task, @environment).raw_result)
    first["pricing"] = { "test-model" => { "output" => 10 } }

    interrupted = sandbox
    interrupted.sessions = { "-app/SESSION.jsonl" => [ assistant("two"), assistant("two") ].map { JSON.generate(it) }.join("\n") }
    interrupted.status = 137
    interrupted.duration = 3
    second = @agent.run(@task, interrupted, history: JSON.generate(first))
    assert_equal :agent_error, second.outcome.status
    assert_in_delta 0.00002, second.usage.estimated_cost_usd, 1e-12

    resumed = sandbox
    resumed.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("three")) }
    resumed.report = { type: "result", subtype: "success", total_cost_usd: 0.01, num_turns: 1 }
    resumed.duration = 4
    third = @agent.run(@task, resumed, history: second.raw_result)
    raw = JSON.parse(third.raw_result)
    assert_equal :completed, third.outcome.status
    assert_equal 9, raw.dig("timing", "executor_elapsed_seconds")
    assert_equal [ 3, 3 ], third.usage.to_h.values_at(:steps, :output_tokens)
    assert_in_delta 0.01002, third.usage.estimated_cost_usd, 1e-12
    assert_equal "mixed", raw["estimated_cost_source"]
    assert_equal third.usage.estimated_cost_usd, raw["estimated_cost_usd"]
  end

  def test_recovery_timeout
    @profile.timeout = 10
    @environment.duration = 10
    prior = @agent.run(@task, @environment)
    fresh = sandbox
    response = @agent.run(@task, fresh, history: prior.raw_result)

    assert_equal :agent_timeout, response.outcome.status
    assert_equal prior.usage, response.usage
    assert_equal prior.raw_result, response.raw_result
    assert_empty fresh.commands
    assert_empty fresh.uploads
  end

  def test_recovery_with_unknown_cost
    @profile.cost_limit = 0.1
    @environment.report = nil
    @environment.status = 124
    @environment.sessions["-app/SESSION.jsonl"] = JSON.generate(assistant("unpriced"))
    unpriced = @agent.run(@task, @environment)
    fresh = sandbox
    fresh.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("continued")) }
    fresh.report = { type: "result", subtype: "success", total_cost_usd: 0.01 }
    response = @agent.run(@task, fresh, history: unpriced.raw_result)

    assert_equal :completed, response.outcome.status
    assert_nil response.usage.estimated_cost_usd
    assert_equal 2, response.usage.steps
  end

  def test_unusable_recovery
    prior = JSON.parse(@agent.run(@task, @environment).raw_result)
    id = prior.fetch("session_id")
    invalid = [ "invalid", "{}", JSON.generate(prior.except("session_files")),
                JSON.generate(prior.merge("session_files" => { "-app/#{id}/subagents/agent-orphan.jsonl" => [] })),
                JSON.generate(prior.merge("session_files" => prior["session_files"].merge("../#{id}.jsonl" => []))) ]
    fresh = sandbox
    invalid.each { |history| assert_raises(Lemans::ConfigError) { @agent.run(@task, fresh, history:) } }
    assert_empty fresh.uploads
    assert_empty fresh.commands

    fresh.sessions = { "-app/SESSION/subagents/agent-worker.jsonl" => JSON.generate(assistant("child")) }
    fresh.report = { type: "result", subtype: "success" }
    response = @agent.run(@task, fresh, history: JSON.generate(prior))
    assert_includes response.error, "no new assistant response"
    assert_equal :agent_error, response.outcome.status

    record = assistant("missing-usage")
    record[:message].delete(:usage)
    fresh.sessions = { "-app/SESSION.jsonl" => JSON.generate(record) }
    prior["billed_cost_usd"] = 0.0
    response = ENV.stub(:slice, { "CLAUDE_CODE_OAUTH_TOKEN" => "test-oauth" }) { @agent.run(@task, fresh, history: JSON.generate(prior)) }
    assert_includes response.error, "no recorded usage"
    missing_usage = response.trajectory.steps.find { it.dig(:extra, :message_id) == "missing-usage" }
    assert_equal({ cost_usd: 0.0 }, missing_usage.fetch(:metrics))
  end

  def test_session_isolation_and_recording
    @environment.sessions["-app/another-session.jsonl"] = "{}"
    @agent.install(@task, @environment)
    install_env = @environment.command_envs.last
    response = @agent.run(@task, @environment)
    args = @environment.args

    refute_includes args, "--settings"
    assert_equal({ "CLAUDE_CONFIG_DIR" => ClaudeCodeAgent::CONFIG }, install_env)
    assert_equal install_env, @environment.launch_env.slice(*install_env.keys)
    refute @environment.launch_env.key?("HOME")
    assert_equal "1", @environment.launch_env.fetch("IS_SANDBOX")
    assert_equal "disposable-claude-test-key", @environment.launch_env["ANTHROPIC_API_KEY"]
    refute_includes args, "disposable-claude-test-key"
    refute_includes args, "--no-session-persistence"
    assert_equal :completed, response.outcome.status
    assert_empty response.artifacts
    raw = JSON.parse(response.raw_result)
    assert_equal [ "-app/#{raw.fetch('session_id')}.jsonl" ], raw.fetch("session_files").keys
    replay = ClaudeCodeAgent::Trajectory.new(raw)
    assert_equal response.trajectory.to_atif, replay.to_atif
    assert_equal response.usage, replay.usage
  end

  def test_native_trajectory
    user = { type: "user", timestamp: "1", message: { content: "  fix it\n" } }
    assistant = { type: "assistant", uuid: "a1", timestamp: "2", message: { id: "m", model: "main", role: "assistant",
                  content: [ { type: "thinking", thinking: "think" }, { type: "text", text: "go" } ], usage: { output_tokens: 1 } } }
    call = { type: "tool_use", id: "call", name: "Read", input: { file_path: "/app/file" } }
    chunk = assistant.merge(uuid: "a2", timestamp: "3", message: assistant[:message].merge(content: [ call ],
                            usage: { input_tokens: 5, cache_creation_input_tokens: 4, cache_read_input_tokens: 8, output_tokens: 7,
                                     server_tool_use: { web_fetch_requests: 1 } }))
    observation = { type: "user", uuid: "u", timestamp: "5", toolUseResult: { stdout: "one" }, message: { content: [
      { type: "tool_result", tool_use_id: "call", content: "one" }, { type: "text", text: " revision\n" }
    ] } }
    child = assistant.merge(timestamp: "4", uuid: "c", message: { id: "c1", model: "child", content: "done", usage: { input_tokens: 2, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 1 } })
    jsonl = ->(*events) { events.map { JSON.generate(it) }.join("\n") + "\n" }
    @environment.sessions = { "-app/SESSION/session.jsonl" => jsonl.(user, assistant, chunk, observation) + '{"incomplete"',
                              "-app/SESSION/subagents/agent-worker.jsonl" => jsonl.(chunk, child) }
    response = @agent.run(@task, @environment)
    atif = response.trajectory.to_atif
    steps = atif[:steps]

    raw = JSON.parse(response.raw_result)
    assert_equal [ 7, 4, nil ], raw.fetch("usage").fetch_values("uncached_input_tokens", "cache_write_tokens", "web_fetch_requests")
    assert_equal 1, raw.dig("model_usage", "main", "web_fetch_requests")
    refute raw.fetch("model_usage").fetch("child").key?("web_fetch_requests")
    assert_equal %w[user agent agent user], steps.map { it[:source] }
    assert_equal "  fix it\n", steps.first[:message]
    assert_equal " revision\n", steps.last[:message]
    assert_equal "main", atif.dig(:agent, :model_name)
    assert_equal [ true, "worker" ], steps[2][:extra].values_at(:is_sidechain, :agent_id)
    assert_equal [ "go", "think", 1 ], steps[1].values_at(:message, :reasoning_content, :llm_call_count)
    assert_equal "Read", steps[1].dig(:tool_calls, 0, :function_name)
    assert_equal "call", steps[1].dig(:observation, :results, 0, :source_call_id)
    assert_equal "one\n\n[stdout]\none", steps[1].dig(:observation, :results, 0, :content)
    assert_equal [ 2, 19, 8, 8 ], atif[:final_metrics].values_at(:total_steps, :total_prompt_tokens, :total_completion_tokens, :total_cached_tokens)
    assert_equal [ 19, 8, 2, 0.01 ], response.usage.to_h.values_at(:input_tokens, :output_tokens, :steps, :estimated_cost_usd)
  end

  def test_incomplete_session
    @environment.report = nil
    @environment.diagnostic = "connection reset"
    @environment.status = 1
    log = nil
    response = @agent.run(@task, @environment) { |io| log = io.read }
    assert_equal %({"type":"system","subtype":"init"}\nconnection reset), log
    assert_includes response.error, @environment.diagnostic
    assert_equal :agent_error, response.outcome.status
    assert_equal 1, JSON.parse(response.raw_result).fetch("session_files").size

    @environment.duration = @profile.timeout
    { 124 => [ :agent_timeout, nil ], 137 => [ :agent_error, "claude-code: no result (exit 137): connection reset" ] }.each do |exit_code, (outcome, error)|
      @environment.status = exit_code
      response = @agent.run(@task, @environment)
      assert_equal [ outcome, error ], [ response.outcome.status, response.error ]
      assert_equal "Fix this.\n", response.trajectory.steps.first[:message]
      assert_nil response.usage.estimated_cost_usd
    end

    @environment.sessions.clear
    @environment.status = 124
    assert_includes @agent.run(@task, @environment).error, "no result (exit 124)"

    @environment.status = 0
    @environment.report = { type: "result", subtype: "success" }
    response = @agent.run(@task, @environment)
    assert_includes response.error, "no native session transcript"
    assert_nil response.trajectory
    assert_equal({}, JSON.parse(response.raw_result).fetch("session_files"))
  end

  def test_last_result_in_noisy_stream
    @environment.diagnostic = "warning: {retrying} "
    @environment.report = [ 0.01, 0.03 ].map { { type: "result", subtype: "success", total_cost_usd: it } }
    @environment.sessions["-app/SESSION.jsonl"] = JSON.generate(assistant("one"))
    response = @agent.run(@task, @environment)

    args = @environment.args
    assert_equal "stream-json", args.fetch(args.index("--output-format") + 1)
    assert_includes args, "--verbose"
    assert_equal :completed, response.outcome.status
    assert_equal 0.03, response.usage.estimated_cost_usd
  end

  def test_native_result_survives_executor_timeout
    @environment.status = 124
    @environment.report = { type: "result", subtype: "success", total_cost_usd: 0.0, modelUsage: { "test-model" => { costBasis: "list", outputTokens: 7 } } }
    assistant = { type: "assistant", message: { id: "partial", model: "test-model", usage: { input_tokens: 10, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 } } }
    @environment.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant) }
    response = @agent.run(@task, @environment)
    raw = JSON.parse(response.raw_result)

    assert_equal :completed, response.outcome.status
    assert_equal [ 10, 7, 1, 0.0, nil ], response.usage.to_h.values_at(:input_tokens, :output_tokens, :steps, :estimated_cost_usd, :billed_cost_usd)
    assert_nil raw.fetch("billed_cost_usd")
    assert_equal response.usage, ClaudeCodeAgent::Trajectory.new(raw).usage
  end

  def test_recovery_replays_the_same_native_token_delta_in_memory_and_from_json
    row = { "inputTokens" => 3, "cacheReadInputTokens" => 10, "cacheCreationInputTokens" => 4, "outputTokens" => 2, "costBasis" => "list" }
    row.merge!("thinkingTokens" => 0, "cacheCreationEphemeral1hInputTokens" => 0)
    initial_child = row.merge("inputTokens" => 11, "outputTokens" => 4, "thinkingTokens" => 2, "cacheCreationEphemeral1hInputTokens" => 3)
    restored_child = row.merge("inputTokens" => 4, "thinkingTokens" => 1, "cacheCreationEphemeral1hInputTokens" => 1)
    @environment.sessions = { "-app/SESSION.jsonl" => [ assistant("old"), { type: "cost-state", totalCostUSD: 0.1,
      modelUsage: { "test-model" => row, "child" => restored_child } } ].map { JSON.generate(it) }.join("\n") + "\n" }
    @environment.report = { type: "result", subtype: "success", total_cost_usd: 0.1, modelUsage: { "test-model" => row, "child" => initial_child } }
    initial = @agent.run(@task, @environment)
    resumed = sandbox
    resumed.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("new")) }
    resumed.report = { type: "result", subtype: "success", total_cost_usd: 0.2, modelUsage: { "test-model" => row.merge("inputTokens" => 7),
                       "child" => restored_child.merge("inputTokens" => 6, "thinkingTokens" => 2, "cacheCreationEphemeral1hInputTokens" => 2) } }
    response = @agent.run(@task, resumed, history: initial.raw_result)

    assert_nil response.error
    assert_equal 48, response.usage.input_tokens
    raw = JSON.parse(response.raw_result)
    models = raw.fetch("model_usage")
    assert_equal({ "test-model" => 21, "child" => 27 }, models.transform_values { it.fetch("input_tokens") })
    assert_equal [ 20, 3, 4 ], raw.fetch("usage").fetch_values("uncached_input_tokens", "reasoning_tokens", "cache_write_1h_tokens")
    assert_equal [ 13, 3, 4 ], models.fetch("child").fetch_values("uncached_input_tokens", "reasoning_tokens", "cache_write_1h_tokens")
    assert_equal response.usage, ClaudeCodeAgent::Trajectory.new(JSON.parse(response.raw_result)).usage
  end

  def test_receipt_tokens_cover_missing_child_transcripts_and_subtract_restored_counts
    model = { "inputTokens" => 3, "cacheReadInputTokens" => 10, "cacheCreationInputTokens" => 4, "outputTokens" => 2, "costBasis" => "list" }
    raw = { "session_files" => { "root.jsonl" => [ JSON.parse(JSON.generate(assistant("one"))) ] }, "modelUsage" => { "m" => model },
            "subagent_stats" => { "spawned" => 1 }, "total_cost_usd" => 0.1 }
    trajectory = ClaudeCodeAgent::Trajectory.new(raw)
    assert_equal [ 17, 2, 10, nil, 0.1 ], trajectory.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps, :estimated_cost_usd)
    assert_equal 4, trajectory.final_metrics.dig(:extra, "total_cache_creation_input_tokens")
    raw["recovery_tokens"] = { "prior_usage" => { "input_tokens" => 20, "cached_tokens" => 5, "cache_write_tokens" => 3, "output_tokens" => 6 },
                               "checkpoint_models" => { "m" => { "inputTokens" => 1, "cacheReadInputTokens" => 4, "cacheCreationInputTokens" => 2,
                                                                  "outputTokens" => 1 } } }
    restored = ClaudeCodeAgent::Trajectory.new(raw)
    assert_equal [ 30, 7, 11 ], restored.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens)
    assert_equal 5, restored.final_metrics.dig(:extra, "total_cache_creation_input_tokens")
  end

  def test_cost_replay
    usage = { "input_tokens" => 5, "output_tokens" => 2, "cache_read_input_tokens" => 3, "cache_creation_input_tokens" => 4,
              "cache_creation" => { "ephemeral_1h_input_tokens" => 1 } }
    record = { "type" => "assistant", "message" => { "model" => "m", "content" => "done", "usage" => usage } }
    rates = { "input" => 2, "output" => 10, "cache_read" => 0.1, "cache_write" => 2.5, "cache_write_1h" => 4, "registry" => "test" }
    raw = { "session_files" => { "s.jsonl" => [ record ] }, "pricing" => { "m" => rates } }
    trajectory = ClaudeCodeAgent::Trajectory.new(raw)
    assert_in_delta 41.8 / 1_000_000, trajectory.usage.estimated_cost_usd, 1e-12
    assert_equal :model_registry, trajectory.estimated_cost_source

    raw.merge!("total_cost_usd" => 1, "modelUsage" => { "m" => { "costBasis" => "unknown", "webSearchRequests" => 1 } })
    assert_nil ClaudeCodeAgent::Trajectory.new(raw).usage.estimated_cost_usd
    raw["modelUsage"]["m"]["costBasis"] = "list"
    assert_equal 1, ClaudeCodeAgent::Trajectory.new(raw).usage.estimated_cost_usd

    counters = { "inputTokens" => 5, "outputTokens" => 2, "cacheReadInputTokens" => 0, "cacheCreationInputTokens" => 0 }
    raw["recovery_cost"] = { "prior_usd" => 0.25, "checkpoint_usd" => 0.1, "checkpoint_model_usage" => { "m" => counters } }
    raw["modelUsage"]["m"] = counters.merge("costBasis" => "unknown", "outputTokens" => 5)
    assert_in_delta 0.25 + 30.0 / 1_000_000, ClaudeCodeAgent::Trajectory.new(raw).usage.estimated_cost_usd, 1e-12
  end

  def test_managed_receipt_with_long_context_pricing
    rates = { "input" => 1, "output" => 2, "long_context_threshold" => 100, "long_context" => { "input" => 3 } }
    calls = [ 60, 110 ].map do |input|
      { "type" => "assistant", "message" => { "model" => "m", "id" => input.to_s, "usage" => { "input_tokens" => input, "cache_read_input_tokens" => 0, "cache_creation_input_tokens" => 0, "output_tokens" => 5 } } }
    end
    receipt = { "inputTokens" => 170, "outputTokens" => 10, "cacheReadInputTokens" => 0, "cacheCreationInputTokens" => 0, "costBasis" => "managed" }
    raw = { "session_files" => { "root.jsonl" => calls }, "modelUsage" => { "m" => receipt }, "pricing" => { "m" => rates },
            "total_cost_usd" => 0.0, "billed_cost_usd" => 0.0 }

    assert_in_delta (60 + 110 * 3 + 10 * 2) / 1_000_000.0, ClaudeCodeAgent::Trajectory.new(raw).usage.estimated_cost_usd, 1e-12
    calls.pop
    assert_nil ClaudeCodeAgent::Trajectory.new(raw).usage.estimated_cost_usd
  end

  private

  def assistant(id)
    { type: "assistant", message: { id:, model: "test-model", content: id, usage: { input_tokens: 0, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 1 } } }
  end
end
