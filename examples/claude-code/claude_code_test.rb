# frozen_string_literal: true

require "test_helper"
require_relative "../claude-code"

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
        @args = Shellwords.split(command.delete_suffix("; } 2> #{ClaudeCodeAgent::STDERR_PATH}"))
        @launch_env = env
        id = args.fetch((args.index("--resume") || args.index("--session-id")) + 1)
        sessions.each do |path, text|
          remote = "#{env.fetch('CLAUDE_CONFIG_DIR')}/projects/#{path.gsub('SESSION', id)}"
          files[remote] = files[remote].to_s + text
        end
        result.with(output: report ? JSON.generate(report.merge(session_id: id)) : "", exit_code: status || 0, duration: duration || 0)
      when /find .* -print0/ then result.with(output: files.keys.join("\0"))
      when /\Ahead -c / then result.with(output: diagnostic)
      else result
      end
    end
  end

  def setup
    @previous_key = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "disposable-claude-test-key"
    @profile = Lemans::Config::Agent.new("claude-code", "test-model")
    @agent = Lemans::Agents.build("claude-code", profile: @profile)
    @task = load_task
    @environment = TestClaudeEnvironment.new
    @environment.report = { type: "result", subtype: "success", total_cost_usd: 0.01 }
    @environment.sessions = { "-app/SESSION.jsonl" => JSON.generate(type: "user", message: { content: "Fix this.\n" }) }
  end

  def teardown
    ENV["ANTHROPIC_API_KEY"] = @previous_key
  end

  def test_executor_requirements
    assert_predicate ClaudeCodeAgent, :recoverable?
    assert_equal "executor", @agent.placement
    assert_equal @profile.model, @agent.model
    @profile.placement = "host"
    assert_raises(Lemans::ConfigError) { ClaudeCodeAgent.new(profile: @profile) }
  end

  def test_unsupported_profile_settings
    _, warning = capture_io { ClaudeCodeAgent.new(profile: @profile) }
    assert_equal "The claude-code plugin does not support agent.step_limit, agent.exec_timeout during execution.\n", warning

    @profile.max_output_tokens = 32
    @profile.cost_limit = 0.1
    _, warning = capture_io { ClaudeCodeAgent.new(profile: @profile) }
    assert_equal "The claude-code plugin does not support agent.step_limit, agent.exec_timeout, agent.max_output_tokens, agent.cost_limit during execution.\n", warning

    @profile.step_limit = @profile.exec_timeout = @profile.max_output_tokens = 0
    @profile.cost_limit = nil
    assert_silent { ClaudeCodeAgent.new(profile: @profile) }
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
    previous = JSON.parse(@agent.run(@task, @environment).raw_result)
    previous.delete("timing")
    previous["pricing"] = { "test-model" => { "registry" => "original" } }
    restarted = TestClaudeEnvironment.new
    restarted.report = { type: "result", subtype: "success", total_cost_usd: 0.4, num_turns: 1 }
    restarted.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("second")) }
    restarted.duration = 7
    response = @agent.run(@task, restarted, history: JSON.generate(previous))
    response.trajectory.session_id = "restarted-trial"
    raw = JSON.parse(response.raw_result)
    args = restarted.args
    id = previous.fetch("session_id")

    assert_equal :completed, response.outcome.status
    assert_equal id, args.fetch(args.index("--resume") + 1)
    refute_includes args, "--session-id"
    assert_includes args.fetch(args.index("-p") + 1), "Continue the interrupted task"
    refute_includes args, @task.instruction
    [ @environment.args, args ].each do |argv|
      refute_includes argv, "--max-turns"
      refute_includes argv, "--max-budget-usd"
    end
    assert_equal 80, restarted.timeouts.first
    assert_equal previous["session_files"].keys.sort, restarted.uploads.map { it.last.delete_prefix("#{ClaudeCodeAgent::PROJECTS}/") }.sort
    previous["session_files"].each { |path, rows| assert_equal rows, raw.fetch("session_files").fetch(path).first(rows.size) }
    assert_equal previous["pricing"], raw["pricing"]
    assert_equal 17, raw.dig("timing", "executor_elapsed_seconds")
    assert_equal [ 3, 3, 0.4 ], response.usage.to_h.values_at(:steps, :output_tokens, :cost_usd)
    replay = ClaudeCodeAgent::Trajectory.new(raw)
    assert_equal response.usage, replay.usage
    assert_equal response.trajectory.to_atif, replay.to_atif
  end

  def test_interrupted_recoveries
    @environment.sessions["-app/SESSION.jsonl"] += "\n" + JSON.generate(assistant("one"))
    @environment.report = nil
    @environment.status = 124
    @environment.duration = 2
    first = JSON.parse(@agent.run(@task, @environment).raw_result)
    first["pricing"] = { "test-model" => { "output" => 10 } }

    interrupted = TestClaudeEnvironment.new
    interrupted.sessions = { "-app/SESSION.jsonl" => [ assistant("two"), assistant("two") ].map { JSON.generate(it) }.join("\n") }
    interrupted.status = 124
    interrupted.duration = 3
    second = @agent.run(@task, interrupted, history: JSON.generate(first))
    assert_equal :agent_timeout, second.outcome.status
    assert_in_delta 0.00002, second.usage.cost_usd, 1e-12

    resumed = TestClaudeEnvironment.new
    resumed.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("three")) }
    resumed.report = { type: "result", subtype: "success", total_cost_usd: 0.01, num_turns: 1 }
    resumed.duration = 4
    third = @agent.run(@task, resumed, history: second.raw_result)
    raw = JSON.parse(third.raw_result)
    assert_equal :completed, third.outcome.status
    assert_equal 9, raw.dig("timing", "executor_elapsed_seconds")
    assert_equal [ 3, 3 ], third.usage.to_h.values_at(:steps, :output_tokens)
    assert_in_delta 0.01002, third.usage.cost_usd, 1e-12
    assert_equal :mixed, third.usage.cost_source.name
  end

  def test_recovery_timeout
    @profile.timeout = 10
    @environment.duration = 10
    prior = @agent.run(@task, @environment)
    fresh = TestClaudeEnvironment.new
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
    fresh = TestClaudeEnvironment.new
    fresh.sessions = { "-app/SESSION.jsonl" => JSON.generate(assistant("continued")) }
    fresh.report = { type: "result", subtype: "success", total_cost_usd: 0.01 }
    response = @agent.run(@task, fresh, history: unpriced.raw_result)

    assert_equal :completed, response.outcome.status
    assert_nil response.usage.cost_usd
    assert_equal 2, response.usage.steps
  end

  def test_unusable_recovery
    prior = JSON.parse(@agent.run(@task, @environment).raw_result)
    id = prior.fetch("session_id")
    invalid = [ "invalid", "{}", JSON.generate(prior.except("session_files")),
                JSON.generate(prior.merge("session_files" => { "-app/#{id}/subagents/agent-orphan.jsonl" => [] })),
                JSON.generate(prior.merge("session_files" => prior["session_files"].merge("../#{id}.jsonl" => []))) ]
    fresh = TestClaudeEnvironment.new
    invalid.each { |history| assert_raises(Lemans::ConfigError) { @agent.run(@task, fresh, history:) } }
    assert_empty fresh.uploads
    assert_empty fresh.commands

    fresh.sessions = { "-app/SESSION/subagents/agent-worker.jsonl" => JSON.generate(assistant("child")) }
    fresh.report = { type: "result", subtype: "success" }
    response = @agent.run(@task, fresh, history: JSON.generate(prior))
    assert_includes response.error, "no new assistant response"
    assert_nil response.outcome

    record = assistant("missing-usage")
    record[:message].delete(:usage)
    fresh.sessions = { "-app/SESSION.jsonl" => JSON.generate(record) }
    response = @agent.run(@task, fresh, history: JSON.generate(prior))
    assert_includes response.error, "no recorded usage"
  end

  def test_session_isolation_and_recording
    @environment.sessions["-app/another-session.jsonl"] = "{}"
    response = @agent.run(@task, @environment)
    args = @environment.args
    settings = JSON.parse(args.fetch(args.index("--settings") + 1))

    assert_equal "", args.fetch(args.index("--setting-sources") + 1)
    assert_equal [ true, true, false ], settings.fetch("sandbox").values_at("enabled", "failIfUnavailable", "allowUnsandboxedCommands")
    assert settings.dig("permissions", "blockWritesOutsideWorkingDirectories")
    assert_includes settings.dig("permissions", "deny"), "Edit(//run/lemans-claude/**)"
    assert_equal "disposable-claude-test-key", @environment.launch_env["ANTHROPIC_API_KEY"]
    refute_includes args, "disposable-claude-test-key"
    refute_includes args, "--no-session-persistence"
    assert_equal :completed, response.outcome.status
    assert_empty response.artifacts
    response.trajectory.session_id = "trial-1"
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
                            usage: { input_tokens: 5, cache_creation_input_tokens: 4, cache_read_input_tokens: 8, output_tokens: 7 }))
    observation = { type: "user", uuid: "u", timestamp: "5", toolUseResult: { stdout: "one" }, message: { content: [
      { type: "tool_result", tool_use_id: "call", content: "one" }, { type: "text", text: " revision\n" }
    ] } }
    child = assistant.merge(timestamp: "4", uuid: "c", message: { id: "c1", model: "child", content: "done", usage: { input_tokens: 2, output_tokens: 1 } })
    jsonl = ->(*events) { events.map { JSON.generate(it) }.join("\n") + "\n" }
    @environment.sessions = { "-app/SESSION/session.jsonl" => jsonl.(user, assistant, chunk, observation) + '{"incomplete"',
                              "-app/SESSION/subagents/agent-worker.jsonl" => jsonl.(chunk, child) }
    response = @agent.run(@task, @environment)
    atif = response.trajectory.to_atif
    steps = atif[:steps]

    assert_equal %w[user agent agent user], steps.map { it[:source] }
    assert_equal "  fix it\n", steps.first[:message]
    assert_equal " revision\n", steps.last[:message]
    assert_equal "main", atif.dig(:agent, :model_name)
    assert_equal [ true, "worker" ], steps[2][:extra].values_at(:is_sidechain, :agent_id)
    assert_equal [ "go", "think", 1 ], steps[1].values_at(:message, :reasoning_content, :llm_call_count)
    assert_equal "Read", steps[1].dig(:tool_calls, 0, :function_name)
    assert_equal "call", steps[1].dig(:observation, :results, 0, :source_call_id)
    assert_equal "one\n\n[stdout]\none", steps[1].dig(:observation, :results, 0, :content)
    assert_equal [ 4, 19, 8, 8 ], atif[:final_metrics].values_at(:total_steps, :total_prompt_tokens, :total_completion_tokens, :total_cached_tokens)
    assert_equal [ 19, 8, 2, 0.01 ], response.usage.to_h.values_at(:input_tokens, :output_tokens, :steps, :cost_usd)
  end

  def test_incomplete_session
    @environment.report = nil
    @environment.diagnostic = "sandbox unavailable"
    @environment.status = 1
    response = @agent.run(@task, @environment)
    assert_includes response.error, @environment.diagnostic
    assert_equal 1, JSON.parse(response.raw_result).fetch("session_files").size

    @environment.status = 124
    response = @agent.run(@task, @environment)
    assert_equal :agent_timeout, response.outcome.status
    assert_equal "Fix this.\n", response.trajectory.steps.first[:message]
    assert_nil response.usage.cost_usd

    @environment.status = 0
    @environment.report = { type: "result", subtype: "success" }
    @environment.sessions.clear
    response = @agent.run(@task, @environment)
    assert_includes response.error, "no native session transcript"
    assert_nil response.trajectory
    assert_equal({}, JSON.parse(response.raw_result).fetch("session_files"))
  end

  def test_cost_replay
    usage = { "input_tokens" => 5, "output_tokens" => 2, "cache_read_input_tokens" => 3, "cache_creation_input_tokens" => 4,
              "cache_creation" => { "ephemeral_1h_input_tokens" => 1 } }
    record = { "type" => "assistant", "message" => { "model" => "m", "content" => "done", "usage" => usage } }
    rates = { "input" => 2, "output" => 10, "cache_read" => 0.1, "cache_write" => 2.5, "cache_write_1h" => 4, "registry" => "test" }
    raw = { "session_files" => { "s.jsonl" => [ record ] }, "pricing" => { "m" => rates } }
    trajectory = ClaudeCodeAgent::Trajectory.new(raw)
    assert_in_delta 41.8 / 1_000_000, trajectory.usage.cost_usd, 1e-12
    assert_equal :model_registry, trajectory.usage.cost_source.name

    raw.merge!("total_cost_usd" => 1, "modelUsage" => { "m" => { "costBasis" => "unknown", "webSearchRequests" => 1 } })
    assert_nil ClaudeCodeAgent::Trajectory.new(raw).usage.cost_usd
    raw["modelUsage"]["m"]["costBasis"] = "list"
    assert_equal 1, ClaudeCodeAgent::Trajectory.new(raw).usage.cost_usd

    counters = { "inputTokens" => 5, "outputTokens" => 2, "cacheReadInputTokens" => 0, "cacheCreationInputTokens" => 0 }
    raw["recovery_cost"] = { "prior_usd" => 0.25, "checkpoint_usd" => 0.1, "checkpoint_model_usage" => { "m" => counters } }
    raw["modelUsage"]["m"] = counters.merge("costBasis" => "unknown", "outputTokens" => 5)
    assert_in_delta 0.25 + 30.0 / 1_000_000, ClaudeCodeAgent::Trajectory.new(raw).usage.cost_usd, 1e-12
  end

  private

  def assistant(id)
    { type: "assistant", message: { id:, model: "test-model", content: id, usage: { input_tokens: 0, output_tokens: 1 } } }
  end
end
