# frozen_string_literal: true

require "test_helper"
require "open3"
require_relative "../../examples/codex"

class CodexAgentTest < Minitest::Test
  include BenchFixture

  class TestCodexEnvironment < TestEnvironment
    attr_accessor :turn

    def upload(local, remote)
      super
      files[remote] = File.read(local)
    end

    def exec(command, timeout: nil, env: {})
      case command
      when /&& exec codex exec /
        events, status = turn.call(command, timeout, self.env.merge(env))
        ExecResult.new(command:, output: events.map { it.is_a?(String) ? it : JSON.generate(it) }.join("\n"), exit_code: status, duration: 2.5)
      when /\Afind .*sessions -type f/
        paths = files.keys.grep(/\.jsonl\z/)
        ExecResult.new(command:, output: paths.join("\0"), exit_code: 0, duration: 0)
      else super
      end
    end
  end

  def test_unsupported_profile_settings
    profile = Lemans::Config::Agent.new("codex", "test-model")
    credentials = { "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused" }
    assert_equal CodexAgent, Lemans::Agents.lookup("codex")
    assert_predicate CodexAgent, :recoverable?

    _, warning = capture_io { build_agent(profile, credentials) }
    assert_equal "codex plugin does not support agent.step_limit, agent.exec_timeout during execution.\n", warning

    profile.max_output_tokens = 32
    profile.cost_limit = 1
    _, warning = capture_io { build_agent(profile, credentials) }
    assert_equal "codex plugin does not support agent.step_limit, agent.exec_timeout, agent.max_output_tokens, agent.cost_limit during execution.\n", warning

    profile.step_limit = profile.exec_timeout = profile.max_output_tokens = 0
    profile.cost_limit = nil
    assert_silent { build_agent(profile, credentials) }
    profile.environment.network = Lemans::Config::NetworkPolicy.new("none")
    assert_equal "codex: the agent network must reach api.openai.com", assert_raises(Lemans::ConfigError) { build_agent(profile, credentials) }.message
  end

  def test_long_context_prices_each_request_at_its_own_tier
    rates = { "input" => 1, "cache_read" => 0.1, "cache_write" => 1, "output" => 2, "long_context_threshold" => 100,
              "long_context" => { "input" => 2, "cache_read" => 0.2, "cache_write" => 2, "output" => 3 } }
    records = [ 100, 101 ].map.with_index do |count, index|
      { "type" => "token_usage_record", "payload" => { "response_id" => "r#{index}",
        "usage" => { "input_tokens" => count, "cached_input_tokens" => 50, "output_tokens" => 1 } } }
    end
    rollout = CodexAgent::Rollout.new(records, id: "session", model: "m", prices: { "m" => rates })

    assert_in_delta (57 + 115) / 1_000_000.0, rollout.cost(rollout.totals), 1e-12
    unmetered = CodexAgent::Rollout.new([], id: "session", model: "m", prices: { "m" => rates })
    assert_nil unmetered.cost({ "input_tokens" => 201, "output_tokens" => 2 })
  end

  def test_install_cli
    profile = Lemans::Config::Agent.new("codex", "test-model")
    agent = build_agent(profile)
    Dir.mktmpdir do |dir|
      home = Pathname(dir)
      shell = lambda do |command, env: {}, **|
        spec = <<~SH
          curl() {
            test "$2" = https://chatgpt.com/codex/install.sh || exit 1
            cat "$HOME/installer"
          }
          #{command}
        SH
        variables = { "HOME" => dir, "PATH" => "#{dir}/bin:/usr/bin:/bin", "CODEX_HOME" => "#{dir}/.codex", "BASH_ENV" => "/dev/null" }
        output, status = Open3.capture2e(variables.merge(env), "bash", "-c", spec, unsetenv_others: true)
        Lemans::Environment::ExecResult.new(command:, output:, exit_code: status.exitstatus, duration: 0)
      end
      sandbox = TestEnvironment.new
      sandbox.stub(:exec, shell) do
        assert_raises(Lemans::InfrastructureError) { agent.install(nil, sandbox) }
        home.join("installer").write(<<~SH)
          test "$CODEX_INSTALL_DIR" = /usr/local/bin || exit 1
          mkdir -p "$HOME/bin"
          echo '#!/bin/sh' > "$HOME/bin/codex"
          echo 'echo codex-cli 1.2.3' >> "$HOME/bin/codex"
          chmod +x "$HOME/bin/codex"
        SH
        agent.install(nil, sandbox)
        home.join("installer").unlink
        agent.install(nil, sandbox)
        assert_predicate home.join(".codex"), :directory?
        assert_predicate home.join("bin/codex"), :executable?
        assert_equal "codex-cli 1.2.3\n", sandbox.exec!("codex --version", env: { "HOME" => "/another" }).output
        assert_equal "#{dir}/bin/codex\n", sandbox.exec("command -v codex").output
      end
    end
  end

  def test_model_usage_across_turns
    names = %w[gpt-6.2-astra-xhigh another-model]
    turns = names.map.with_index do |name, i|
      tokens = { "input_tokens" => 10 + i, "output_tokens" => 2, "cached_input_tokens" => 1, "reasoning_output_tokens" => i }
      [ { "type" => "turn_context", "payload" => { "model" => name } },
        { "type" => "token_usage_record", "payload" => { "response_id" => "r#{i}", "usage" => tokens,
          "thread_token_usage" => { "input_tokens" => i.zero? ? 10 : 21, "output_tokens" => 2 * (i + 1), "cached_input_tokens" => i + 1 } } } ]
    end
    raw = { "thread_id" => "root", "model" => names.first, "rollouts" => { "root" => turns.flatten } }
    replay = CodexAgent::Trajectory.new(raw)
    assert_equal 21, replay.usage.input_tokens
    assert_equal names.zip([ 10, 11 ]).to_h, replay.model_usage.transform_values { it.fetch(:input_tokens) }
    assert_equal 1, replay.result_usage.fetch(:reasoning_output_tokens)
    assert_equal [ 0, 1 ], replay.model_usage.values.map { it.fetch(:reasoning_output_tokens) }

    raw.fetch("rollouts").fetch("root").delete_at(1)
    replay = CodexAgent::Trajectory.new(raw)
    assert_equal 21, replay.usage.input_tokens
    assert_equal 11, replay.model_usage.fetch("another-model").fetch(:input_tokens)
    assert_nil replay.result_usage.fetch(:reasoning_output_tokens)
  end

  def test_login_snapshot
    profile = Lemans::Config::Agent.new("codex", "m")
    Dir.mktmpdir do |dir|
      path = Pathname(dir).join("auth.json")
      credentials = { "LEMANS_CODEX_AUTH_FILE" => path.to_s }
      error = assert_raises(Lemans::ConfigError) { build_agent(profile, credentials) }
      assert_includes error.message, "export OPENAI_API_KEY"

      original = JSON.generate(tokens: { access_token: "access", refresh_token: "refresh" })
      path.write(original)
      agent = build_agent(profile, credentials.merge("OPENAI_API_KEY" => "unused-api-key"))
      config = { "#{CodexAgent::STATE}/config.toml" => "configured" }
      environment = TestCodexEnvironment.new(env: agent.env, files: config.dup)
      environment.turn = lambda do |command, _, env|
        auth = JSON.parse(environment.files.fetch("#{CodexAgent::STATE}/auth.json"))
        assert_equal "chatgptAuthTokens", auth["auth_mode"]
        assert_equal({ "access_token" => "access", "refresh_token" => "" }, auth.fetch("tokens"))
        assert_equal({ "CODEX_HOME" => CodexAgent::STATE }, env)
        refute_includes command, "access"
        [ [ { type: "turn.failed", error: { message: "provider unavailable" } } ], 1 ]
      end
      log = response = nil
      response = agent.run(load_task, environment) { |io| log = io.read }
      assert_equal "provider unavailable", JSON.parse(log).dig("error", "message")
      assert_includes response.error, "provider unavailable"
      assert_equal :agent_error, response.outcome.status
      assert_equal 0.0, response.usage.billed_cost_usd
      assert response.usage.to_h.except(:billed_cost_usd).values.all?(&:nil?)
      assert_equal [ 0.0, nil ], JSON.parse(response.raw_result).fetch_values("billed_cost_usd", "estimated_cost_usd")
      assert_equal 0.0, response.trajectory.to_atif.dig(:final_metrics, :total_cost_usd)
      assert_equal original, path.read
      assert_equal config, environment.files
      refute_includes response.raw_result, "refresh"
    end
  end

  def test_executor_trial
    config = load_config
    config.agent.environment.network = Lemans::Config::NetworkPolicy.new
    agent = build_agent(config.agent)
    task = load_task(config)
    store = TestStore.new
    log = [ JSON.generate(type: "thread.started", thread_id: "thread"), "CLI {diagnostic} #{JSON.generate(type: "turn.completed")}" ]
    environment = TestCodexEnvironment.new(on_command: ->(files) { files["/logs/verifier/reward.txt"] = "1" })
    environment.turn = lambda do |command, timeout, env|
      assert_equal config.agent.timeout, timeout
      assert_equal CodexAgent::STATE, env.fetch("CODEX_HOME")
      refute env.key?("PATH")
      refute env.key?("HOME")
      assert_equal "codex", env.fetch("LEMANS_AGENT")
      assert_equal({ "OPENAI_API_KEY" => "example-key" }, JSON.parse(environment.files.fetch("#{CodexAgent::STATE}/auth.json")))
      argv = Shellwords.split(command)
      assert_includes argv, "--dangerously-bypass-approvals-and-sandbox"
      assert_includes argv, 'cli_auth_credentials_store="file"'
      assert_empty environment.commands.grep(/codex sandbox/)
      assert_includes command, "cd #{task.environment.workdir}"
      assert_includes argv, task.instruction
      write_rollouts(environment, task.instruction)
      root = environment.files.keys.find { it.end_with?("-thread.jsonl") }
      environment.files[root] += "\n" + JSON.generate(type: "event_msg", payload: { type: "task_complete", duration_ms: 1750 })
      [ log, 0 ]
    end
    result = run_trial(task, agent:, environment:, store:)

    assert_equal :completed, result.status, result.detail
    assert_equal log.join("\n"), store.read_artifact(result, "agent.log")
    assert_equal 50, result.usage.input_tokens
    assert_equal 3, result.usage.steps
    raw = JSON.parse(store.read_artifact(result, "agent.result.json"))
    assert_equal %w[child grandchild thread], raw.fetch("rollouts").keys.sort
    assert_equal 50, raw.dig("usage", "input_tokens")
    models = raw.fetch("model_usage")
    assert_equal [ 40, 4, 2, 1 ], models.fetch(config.agent.model.split("#").first).fetch_values("input_tokens", "output_tokens", "cached_tokens", "steps")
    assert_equal [ 10, 8, 4, 2 ], models.fetch("child-model").fetch_values("input_tokens", "output_tokens", "cached_tokens", "steps")
    details = %w[reasoning_output_tokens cache_write_input_tokens native_total_tokens]
    assert_equal [ 6, 0, 62 ], raw.fetch("usage").fetch_values(*details)
    assert_equal [ 4, 0, 18 ], models.fetch("child-model").fetch_values(*details)
    assert_equal raw.fetch("usage").keys.sort, models.fetch("child-model").keys.sort
    assert_nil raw.fetch("billed_cost_usd")
    assert_equal raw.fetch("usage").fetch_values("billed_cost_usd", "estimated_cost_usd"), raw.fetch_values("billed_cost_usd", "estimated_cost_usd")
    assert_equal 2.5, raw.dig("timing", "executor_elapsed_seconds")
    refute_includes raw.to_json, "example-key"

    replay = CodexAgent::Trajectory.new(raw)
    replay.session_id = result.id
    atif = JSON.parse(store.read_artifact(result, "trajectory.json"))
    assert_equal atif, JSON.parse(JSON.generate(replay.to_atif))
    assert_equal JSON.parse(JSON.generate(result.usage.as_json)), JSON.parse(JSON.generate(replay.usage.as_json))
    assert_empty ATIFSchema.errors(atif)
    assert_equal result.id, atif["session_id"]
    assert_equal 3, atif.dig("final_metrics", "total_steps")
    assert_equal 3, atif.dig("final_metrics", "extra", "model_calls")
    assert_equal 50, atif.dig("final_metrics", "total_prompt_tokens")
    parent_call = atif.fetch("steps").last
    assert_equal 1, parent_call["llm_call_count"]
    assert_equal 40, parent_call.dig("metrics", "prompt_tokens")
    assert_equal "plan", parent_call["reasoning_content"]
    assert_equal %w[functions.exec_command multi_agent_v1.spawn_agent], parent_call.fetch("tool_calls").map { it["function_name"] }
    assert_equal %w[spawn cmd], parent_call.dig("observation", "results").map { it["source_call_id"] }
    assert_equal "child", parent_call.dig("observation", "results", 0, "subagent_trajectory_ref", 0, "trajectory_id")
    child = atif.fetch("subagent_trajectories").fetch(0)
    assert_equal 10, child.dig("final_metrics", "total_prompt_tokens")
    assert_equal "child-model", child.dig("agent", "model_name")
    assert_equal [ "delegate" ], child["steps"].map { it["message"] }
    assert_equal "grandchild", child.dig("steps", 0, "observation", "results", 0, "subagent_trajectory_ref", 0, "trajectory_id")
    assert_equal "grandchild", child.dig("subagent_trajectories", 0, "trajectory_id")
  end

  def test_interrupted_turn
    profile = Lemans::Config::Agent.new("codex", "test-model#low")
    profile.timeout = 2
    agent = build_agent(profile)
    sandbox = TestCodexEnvironment.new
    status = 124
    events = [ { type: "thread.started", thread_id: "thread" }, "CLI diagnostic" ]
    sandbox.turn = lambda do |command, remaining, _env|
      assert_equal profile.timeout, remaining
      argv = Shellwords.split(command)
      assert_equal "test-model", argv.fetch(argv.index("--model") + 1)
      assert_includes argv, 'model_reasoning_effort="low"'
      write_rollouts(sandbox, "task")
      [ events, status ]
    end

    { 124 => [ :agent_timeout, nil ], 137 => [ :agent_error, "codex: CLI diagnostic (exit 137)" ] }.each do |exit_code, (outcome, error)|
      status = exit_code
      response = agent.run(load_task, sandbox)
      assert_equal [ outcome, error ], [ response.outcome.status, response.error ]
      assert_equal 50, response.usage.input_tokens
      assert_equal exit_code, response.trajectory.to_atif.dig(:extra, :exit_code)
    end
    status = 124
    events << { type: "turn.completed" }
    assert_equal :completed, agent.run(load_task, sandbox).outcome.status
    events.replace([ "connecting" ])
    assert_equal "codex: connecting (exit 124)", agent.run(load_task, sandbox).error
  end

  def test_partial_terminal_usage_without_rollout
    profile = Lemans::Config::Agent.new("codex", "test-model")
    agent = build_agent(profile)
    sandbox = TestCodexEnvironment.new
    sandbox.turn = ->(*) { [ [ { type: "turn.completed", usage: { output_tokens: 7 } } ], 124 ] }
    response = agent.run(load_task, sandbox)

    assert_equal :agent_error, response.outcome.status
    assert_equal 7, response.usage.output_tokens
    assert_nil response.usage.input_tokens
    assert_nil response.usage.steps
    raw = JSON.parse(response.raw_result)
    assert_nil raw.fetch("usage").fetch("billed_cost_usd")
    assert_equal raw.fetch("usage"), raw.fetch("model_usage").fetch("test-model")
    assert_equal response.usage, CodexAgent::Trajectory.new(raw).usage
  end

  def test_native_recovery
    config = load_config
    config.agent.environment.network = Lemans::Config::NetworkPolicy.new
    config.agent.timeout = 60
    agent = build_agent(config.agent)
    task = load_task(config)
    root, child = Array.new(2) { SecureRandom.uuid }
    meta = lambda do |id, source|
      { type: "session_meta", payload: { id:, source:, timestamp: "2026-01-02T03:04:05.123Z" } }
    end
    usage = lambda do |response, input, total, turn = "old"|
      tokens = { input_tokens: input, output_tokens: 0, cached_input_tokens: 0 }
      { type: "token_usage_record", payload: { turn_id: turn, response_id: response, usage: tokens, thread_token_usage: tokens.merge(input_tokens: total) } }
    end
    model = agent.model.split("#", 2).first
    price = { input: 2, output: 4, cache_read: 1, cache_write: 2, priced_as: model, registry: "saved" }
    prior = {
      thread_id: root, instruction: task.instruction, model: agent.model, pricing: { model => price },
      timing: { host_elapsed_seconds: 10.0 }, rollouts: {
        root => [ meta.call(root, "exec"), usage.call("first", 12, 12) ],
        child => [ meta.call(child, { subagent: { thread_spawn: { parent_thread_id: root } } }),
                   { type: "turn_context", payload: { model: } }, usage.call("child", 3, 3) ]
      }
    }
    record_usage = true
    sandbox = TestCodexEnvironment.new(env: agent.env)
    sandbox.turn = lambda do |command, remaining, env|
      assert_equal 50, remaining
      argv = Shellwords.split(command)
      assert_includes argv, "--dangerously-bypass-approvals-and-sandbox"
      assert_includes argv, root
      assert_includes command, "resume --"
      assert_equal JSON.parse(JSON.generate(prior[:rollouts])), CodexAgent::Rollout.collect(sandbox, root)
      path = File.join(env.fetch("CODEX_HOME"), "sessions/2026/01/02/rollout-2026-01-02T03-04-05-#{root}.jsonl")
      sandbox.files[path] += JSON.generate(usage.call("second", 5, 17, "new")) if record_usage
      [ [ { type: "thread.started", thread_id: root }, { type: "turn.completed" } ], 0 ]
    end
    recover = -> { agent.run(task, sandbox, history: JSON.generate(prior)) }
    response = recover.call
    assert_equal :completed, response.outcome.status
    assert_equal 20, response.usage.input_tokens
    assert_equal 3, response.usage.steps
    assert_in_delta 0.000040, response.usage.estimated_cost_usd, 1e-12
    saved = JSON.parse(response.raw_result)
    assert_equal "saved", saved.dig("pricing", model, "registry")
    assert_equal root, saved.fetch("thread_id")
    assert_equal 12.5, saved.dig("timing", "executor_elapsed_seconds")
    assert_equal response.usage, CodexAgent::Trajectory.new(saved).usage

    record_usage = false
    assert_equal "codex: no new recorded usage for the recovered turn", recover.call.error
    config.agent.timeout = 10
    expired = agent.run(task, nil, history: response.raw_result)
    assert_equal :agent_timeout, expired.outcome.status
    assert_equal response.usage, expired.usage
    assert_equal saved.fetch("rollouts"), JSON.parse(expired.raw_result).fetch("rollouts")
    error = assert_raises(Lemans::ConfigError) { agent.run(task, nil, history: JSON.generate(thread_id: root, usage: {})) }
    assert_includes error.message, "no saved root rollout"
  end

  def test_incomplete_thread_usage
    sandbox = TestCodexEnvironment.new
    write_rollouts(sandbox, "task")
    rollouts = CodexAgent::Rollout.collect(sandbox, "thread")
    raw = { "thread_id" => "thread", "model" => "m", "instruction" => "task", "pricing" => {}, "rollouts" => rollouts }
    rollouts.fetch("grandchild").reject! { it["type"] == "token_usage_record" }
    replay = CodexAgent::Trajectory.new(raw)
    assert replay.usage.to_h.values.all?(&:nil?)
    assert_nil replay.to_atif.dig(:final_metrics, :total_prompt_tokens)
    assert_nil replay.to_atif.dig(:final_metrics, :extra, :model_calls)

    # A legacy token_count supplies cumulative tokens, but has no response ID.
    tokens = { "input_tokens" => 3, "cached_input_tokens" => 2, "output_tokens" => 4 }
    rollouts.fetch("grandchild") << { "type" => "event_msg", "payload" => { "type" => "token_count",
      "info" => { "total_token_usage" => tokens, "last_token_usage" => tokens } } }
    replay = CodexAgent::Trajectory.new(raw)
    assert_equal 50, replay.to_atif.dig(:final_metrics, :total_prompt_tokens)
    assert_nil replay.to_atif.dig(:final_metrics, :extra, :model_calls)
    assert_equal 50, replay.usage.input_tokens
    assert_nil replay.usage.steps

    rollouts.delete("child")
    replay = CodexAgent::Trajectory.new(raw)
    assert_equal [ "child" ], replay.to_atif.dig(:extra, :missing_subagents)
    assert replay.usage.to_h.values.all?(&:nil?)
  end

  def test_code_mode_spawn
    spawn = { id: "dispatch", type: "CollabAgentToolCall", tool: "spawn_agent", status: "completed", receiver_thread_ids: [ "child" ] }
    raw = JSON.parse(JSON.generate(thread_id: "root", model: "model", rollouts: {
      root: [
        { type: "response_item", payload: { type: "custom_tool_call", name: "exec", call_id: "outer", input: "code" } },
        { type: "token_usage_record", payload: { response_id: "root-response" } },
        { type: "event_msg", payload: { type: "item_completed", item: spawn } }
      ],
      child: [
        { type: "session_meta", payload: { id: "child", source: { subagent: { thread_spawn: { parent_thread_id: "root" } } } } },
        { type: "token_usage_record", payload: { response_id: "child-response" } }
      ]
    }))
    atif = CodexAgent::Trajectory.new(raw).to_atif
    assert_equal 2, atif.dig(:final_metrics, :extra, :model_calls)
    assert_equal [ 1, 0 ], atif[:steps].map { it[:llm_call_count] }
    assert_equal "spawn_agent", atif.dig(:steps, 1, :tool_calls, 0, :function_name)
    assert_equal "child", atif.dig(:steps, 1, :observation, :results, 0, :subagent_trajectory_ref, 0, :trajectory_id)
    assert_empty ATIFSchema.errors(JSON.parse(JSON.generate(atif)))
  end

  def test_replay_uses_recorded_model_prices
    sandbox = TestCodexEnvironment.new
    write_rollouts(sandbox, "task")
    prices = [ "parent-model", "child-model" ].zip([ 1.0, 2.0 ]).to_h do |id, rate|
      [ id, { "input" => rate, "output" => 3.0, "cache_read" => 0.5, "cache_write" => rate,
              "priced_as" => "openai/#{id}", "registry" => "fixture" } ]
    end
    raw = { "thread_id" => "thread", "model" => "parent-model", "pricing" => prices, "rollouts" => CodexAgent::Rollout.collect(sandbox, "thread") }
    replay = CodexAgent::Trajectory.new(raw)
    # 38 uncached parent tokens, 6 uncached child tokens, 6 cache reads and 12 output tokens.
    assert_in_delta 0.000089, replay.usage.estimated_cost_usd, 1e-12
    assert_in_delta 0.000051, replay.to_atif.dig(:steps, 1, :metrics, :cost_usd), 1e-12
    raw["billed_cost_usd"] = 0.0
    replay = CodexAgent::Trajectory.new(raw)
    atif = replay.to_atif
    assert_equal 0.0, replay.usage.billed_cost_usd
    assert_in_delta 0.000089, replay.usage.estimated_cost_usd, 1e-12
    assert_equal 0.0, atif.dig(:final_metrics, :total_cost_usd)
    assert_in_delta 0.000089, atif.dig(:final_metrics, :extra, :estimated_cost_usd), 1e-12
    assert_equal 0.0, atif.dig(:steps, 1, :metrics, :cost_usd)
    assert_in_delta 0.000051, atif.dig(:steps, 1, :metrics, :extra, :estimated_cost_usd), 1e-12
    assert_equal 0.0, atif.dig(:subagent_trajectories, 0, :final_metrics, :total_cost_usd)
    assert_empty ATIFSchema.errors(atif)
    prices.delete("child-model")
    replay = CodexAgent::Trajectory.new(raw)
    assert_nil replay.usage.estimated_cost_usd
    assert_equal 50, replay.usage.input_tokens
  end

  private

  def write_rollouts(sandbox, instruction)
    write = lambda do |id, records|
      sandbox.files["#{CodexAgent::STATE}/sessions/rollout-#{id}.jsonl"] = records.each_with_index.map { |r, i| JSON.generate(r.merge(ordinal: i)) }.join("\n")
    end
    meta = lambda do |id, parent = nil, boundary = nil|
      source = parent ? { subagent: { thread_spawn: { parent_thread_id: parent, agent_path: "/#{id}" } } } : "exec"
      { type: "session_meta", payload: { id:, source:, subagent_history_start_ordinal: boundary }.compact }
    end
    context = ->(model) { { type: "turn_context", payload: { model: } } }
    item = ->(type, **fields) { { type: "response_item", payload: { type:, **fields } } }
    message = ->(role, text) { item.call("message", role:, content: [ { text: } ]) }
    usage = lambda do |id, input|
      total = { input_tokens: input, output_tokens: 4, cached_input_tokens: 2, cache_write_input_tokens: 0,
                reasoning_output_tokens: 2, total_tokens: input + 4 }
      { type: "token_usage_record", payload: { thread_id: id, response_id: "#{id}-response", usage: total, thread_token_usage: total } }
    end
    spawn = item.call("function_call", namespace: "multi_agent_v1", name: "spawn_agent", call_id: "spawn", arguments: "{}")
    write.call("thread", [
      meta.call("thread"), message.call("user", instruction), item.call("reasoning", summary: [ { text: "plan" } ]),
      item.call("function_call", name: "exec_command", namespace: "functions", call_id: "cmd", arguments: '{"cmd":"pwd"}'),
      spawn, usage.call("thread", 40), item.call("function_call_output", call_id: "spawn", output: '{"agent_id":"child"}'),
      item.call("function_call_output", call_id: "cmd", output: "/task"), usage.call("thread", 40)
    ])
    write.call("child", [
      meta.call("child", "thread", 3), message.call("assistant", "copied"), usage.call("thread", 40),
      context.call("child-model"), message.call("assistant", "delegate"), spawn, usage.call("child", 7),
      item.call("function_call_output", call_id: "spawn", output: [ { type: "input_text", text: '{"task_name":"/grandchild"}' } ])
    ])
    write.call("grandchild", [ meta.call("grandchild", "child"), context.call("child-model"), message.call("assistant", "done"), usage.call("grandchild", 3) ])
    write.call("unrelated", [ meta.call("unrelated"), usage.call("unrelated", 900) ])
  end

  def build_agent(profile, credentials = { "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused" })
    ENV.stub(:[], credentials.method(:[])) { CodexAgent.new(profile:, model: profile.model) }
  end
end
