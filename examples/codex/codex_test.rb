# frozen_string_literal: true

require "test_helper"
require_relative "../codex"

class CodexAgentTest < Minitest::Test
  include BenchFixture

  def test_rpc_preserves_notifications_before_reply_and_reports_disconnects
    input = StringIO.new
    notification = { "method" => "turn/completed", "params" => {} }
    lines = [ notification, { id: 1, result: { ok: true } } ].map { JSON.generate(it) }
    rpc = CodexAgent::RPCSession.new(input, StringIO.new(lines.join("\n")))

    assert_equal({ "ok" => true }, rpc.request("turn/start", {}))
    assert_equal notification, rpc.read
    assert_equal "turn/start", JSON.parse(input.string)["method"]
    assert_raises(Lemans::InfrastructureError) { rpc.read }
  end

  def test_unsupported_profile_settings
    profile = Lemans::Config::Agent.new("codex", "test-model")
    credentials = { "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused" }
    assert_equal CodexAgent, Lemans::Agents.lookup("codex")
    assert_predicate CodexAgent, :recoverable?

    profile.placement = "executor"
    error = assert_raises(Lemans::ConfigError) { Lemans::Agents.build("codex", profile:, model: profile.model) }
    assert_equal "codex does not support executor placement", error.message

    profile.placement = nil
    _, warning = capture_io { build_agent(profile, credentials) }
    assert_equal "The codex plugin does not support agent.step_limit, agent.exec_timeout during execution.\n", warning

    profile.max_output_tokens = 32
    profile.cost_limit = 1
    _, warning = capture_io { build_agent(profile, credentials) }
    assert_equal "The codex plugin does not support agent.step_limit, agent.exec_timeout, agent.max_output_tokens, agent.cost_limit during execution.\n", warning

    profile.step_limit = profile.exec_timeout = profile.max_output_tokens = 0
    profile.cost_limit = nil
    assert_silent { build_agent(profile, credentials) }
  end

  def test_codex_placement
    data = { task: "hello-world", agent: "codex", model: "m/model-a" }

    assert_equal "executor", Lemans::Result.from_json(data).placement
    assert_equal "host", Lemans::Result.from_json(data.merge(placement: "host")).placement
  end

  def test_install_exec_server
    profile = Lemans::Config::Agent.new("codex", "test-model")
    profile.step_limit = profile.exec_timeout = 0
    agent = build_agent(profile, "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused")
    sandbox = TestEnvironment.new
    asset = "codex-exec-server-x86_64-unknown-linux-musl"
    host_version = [ "codex-cli 1.2.3", Open3.capture2e("true").last ]

    Dir.mktmpdir do |dir|
      home = Pathname(dir)
      shell = lambda do |command, **|
        script = <<~SH
          uname() { echo x86_64; }
          curl() { echo "$2" >> "$HOME/requests"; tar -czf - -C "$HOME" #{asset}; }
          #{command}
        SH
        out, err, status = Open3.capture3({ "HOME" => dir, "PATH" => "/usr/bin:/bin", "BASH_ENV" => "/dev/null" }, "bash", "-c", script)
        Lemans::Environment::ExecResult.new(command:, output: out + err, exit_code: status.exitstatus, duration: 0)
      end
      Open3.stub(:capture2e, host_version) do
        sandbox.stub(:exec, shell) do
          assert_raises(Lemans::InfrastructureError) { agent.install(nil, sandbox) }
          installed = home.join(".local/bin/codex-exec-server")
          refute_path_exists installed

          home.join(asset).write("#!/bin/sh\necho codex-exec-server 1.2.3\n")
          agent.install(nil, sandbox)
          assert_predicate installed, :executable?
          assert_equal [ "https://github.com/openai/codex/releases/download/rust-v1.2.3/#{asset}.tar.gz" ] * 2, home.join("requests").read.lines(chomp: true)
          home.join("requests").unlink
          agent.install(nil, sandbox)
          refute_path_exists home.join("requests")

          installed.write("#!/bin/sh\necho codex-exec-server 1.2.2\n")
          error = assert_raises(Lemans::ConfigError) { agent.install(nil, sandbox) }
          assert_equal "codex: executor 1.2.2 does not match host 1.2.3", error.message
        end
      end
    end
  end

  def test_shared_host_login
    profile = load_config.agent
    profile.cost_limit = nil
    Dir.mktmpdir do |dir|
      auth = Pathname(dir).join("host-auth.json")
      credentials = { "LEMANS_CODEX_AUTH_FILE" => auth.to_s }
      error = assert_raises(Lemans::ConfigError) { build_agent(profile, credentials) }
      assert_includes error.message, "export OPENAI_API_KEY"

      auth.write(JSON.generate(tokens: { access_token: "old", refresh_token: "refresh" }))
      agent = build_agent(profile, credentials.merge("OPENAI_API_KEY" => "unused-api-key"))
      open = lambda do |_argv, cwd:, env:|
        home = Pathname(env.fetch("CODEX_HOME"))
        assert_nil env.fetch("OPENAI_API_KEY")
        assert_equal "host-only", env.fetch("UKC_TOKEN")
        refute_includes home.join("environments.toml").read, "host-only"
        assert_equal auth.realpath, home.join("auth.json").realpath
        assert_equal auth.dirname.join("auth.lock"), home.join("auth.lock").readlink
        auth.sub_ext(".new").write(JSON.generate(tokens: { access_token: "new", refresh_token: "rotated" }))
        File.rename(auth.sub_ext(".new"), auth)
        assert_equal "rotated", JSON.parse(home.join("auth.json").read).dig("tokens", "refresh_token")
      end
      environment = TestEnvironment.new
      environment.define_singleton_method(:with_stdio_command) do |*command, &block|
        block.call([ "executor", *command ], env: { "UKC_TOKEN" => "host-only" })
      end
      CodexAgent::RPCSession.stub(:open, open) { agent.run(nil, environment) }
      assert_path_exists auth
    end
  end

  def test_completed_turn_survives_latency_probe_failure
    config = load_config
    agent = build_agent(config.agent, "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused")
    task = load_task(config)
    incoming = [
      { id: 1, result: {} }, { id: 2, result: { thread: { id: "thread" } } },
      { method: "turn/completed", params: { threadId: "thread", turn: { id: "turn", status: "completed", durationMs: 1200 } } },
      { id: 3, result: { turn: { id: "turn" } } }
    ]
    store = TestStore.new
    environment = TestEnvironment.new(fails: /\Atrue\z/, on_command: ->(files) { files["/logs/verifier/reward.txt"] = "1" })
    trial = Lemans::Trial.new(task, agent:, environment:, store:)
    home = nil
    open = lambda do |_argv, cwd:, env:, &block|
      assert_equal :agent, trial.result.phases.last.name
      refute_predicate trial.result.phases.last, :finished?
      home = Pathname(env.fetch("CODEX_HOME"))
      assert_equal({ "OPENAI_API_KEY" => "example-key" }, JSON.parse(home.join("auth.json").read))
      assert_equal 0o600, home.join("auth.json").stat.mode & 0o777
      assert_nil env.fetch("OPENAI_API_KEY")
      assert_includes home.join("environments.toml").read, "include_local = false"
      assert_empty Dir.children(cwd)
      home.join("sessions").mkpath
      write_rollouts(home.join("sessions"), task.instruction)
      input = StringIO.new
      rpc = CodexAgent::RPCSession.new(input, StringIO.new(incoming.map { JSON.generate(it) }.join("\n")))
      response = block.call(rpc)
      assert_predicate input, :closed?
      requests = input.string.lines.map { JSON.parse(it) }
      assert_equal %w[initialize initialized thread/start turn/start], requests.map { it["method"] }
      assert_equal [ { "environmentId" => "task", "cwd" => task.environment.workdir } ],
                   requests.find { it["method"] == "thread/start" }.dig("params", "environments")
      response
    end
    executor = ->(_environment, &block) { block.call(%w[docker exec -i test codex-exec-server --listen stdio]) }
    result = CodexAgent::RPCSession.stub(:open, open) do
      agent.stub(:with_executor, executor) do
        agent.stub(:install, nil) { trial.run }
      end
    end

    assert_equal :completed, result.status, result.detail
    refute_path_exists home
    assert_equal 1, environment.commands.count("true")
    assert_equal "codex", result.agent
    assert_equal "host", result.placement
    assert_equal "codex", JSON.parse(store.read_artifact(result, "trajectory.json")).dig("agent", "name")
    assert_nil result.executor_latency
    assert_equal 50, result.usage.input_tokens
    assert_equal 3, result.usage.steps
    refute_includes store.artifacts(result), "codex.jsonl"
    raw = JSON.parse(store.read_artifact(result, "agent.result.json"))
    assert_equal %w[child grandchild thread], raw.fetch("rollouts").keys.sort
    assert_equal 50, raw.dig("usage", "input_tokens")
    assert_equal 1.2, raw.dig("timing", "codex_turn_seconds")

    replay = CodexAgent::Trajectory.new(raw)
    atif = JSON.parse(store.read_artifact(result, "trajectory.json"))
    assert_equal atif, JSON.parse(JSON.generate(replay.to_atif))
    assert_equal JSON.parse(JSON.generate(result.usage.as_json)), JSON.parse(JSON.generate(replay.usage.as_json))
    assert_empty ATIFSchema.errors(atif)
    assert_equal result.id, atif["session_id"]
    assert_equal 2, atif.dig("final_metrics", "total_steps")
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

  def test_native_recovery
    config = load_config
    config.agent.timeout = 60
    agent = build_agent(config.agent, "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused")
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
      thread_id: root, session_id: "original-trial", instruction: task.instruction, model: agent.model, pricing: { model => price },
      timing: { host_elapsed_seconds: 10.0 }, rollouts: {
        root => [ meta.call(root, "exec"), usage.call("first", 12, 12) ],
        child => [ meta.call(child, { subagent: { thread_spawn: { parent_thread_id: root } } }),
                   { type: "turn_context", payload: { model: } }, usage.call("child", 3, 3) ]
      }
    }
    record_usage = true
    open = lambda do |_argv, cwd:, env:, &block|
      home = env.fetch("CODEX_HOME")
      assert_equal JSON.parse(JSON.generate(prior[:rollouts])), CodexAgent::Rollout.collect(home, root)
      path = File.join(home, "sessions/2026/01/02/rollout-2026-01-02T03-04-05-#{root}.jsonl")
      File.open(path, "a") { it.puts JSON.generate(usage.call("second", 5, 17, "new")) } if record_usage
      input = StringIO.new
      replies = [ { id: 1, result: {} }, { id: 2, result: { thread: { id: root } } }, { id: 3, result: { turn: { id: "new" } } },
                  { method: "turn/completed", params: { threadId: root, turn: { id: "old", status: "interrupted" } } },
                  { method: "turn/completed", params: { threadId: root, turn: { id: "new", status: "completed" } } } ]
      response = block.call(CodexAgent::RPCSession.new(input, StringIO.new(replies.map { JSON.generate(it) }.join("\n"))))
      requests = input.string.lines.map { JSON.parse(it) }
      assert_equal %w[initialize initialized thread/resume turn/start], requests.map { it["method"] }
      assert_equal root, requests[2].dig("params", "threadId")
      assert_equal cwd, requests[2].dig("params", "cwd")
      assert_equal [ { "environmentId" => "task", "cwd" => task.environment.workdir } ], requests[3].dig("params", "environments")
      assert_includes requests[3].dig("params", "input", 0, "text"), "new sandbox"
      response
    end
    executor = ->(_environment, &block) { block.call([ "docker" ]) }
    recover = lambda do
      CodexAgent::RPCSession.stub(:open, open) do
        agent.stub(:with_executor, executor) { agent.run(task, nil, history: JSON.generate(prior)) }
      end
    end
    response = recover.call
    assert_equal :completed, response.outcome.status
    assert_equal 20, response.usage.input_tokens
    assert_equal 3, response.usage.steps
    assert_in_delta 0.000040, response.usage.cost_usd, 1e-12
    assert_equal "saved", response.usage.cost_source.registry
    saved = JSON.parse(response.raw_result)
    assert_equal root, saved.fetch("thread_id")
    assert_operator saved.dig("timing", "host_elapsed_seconds"), :>=, 10.0
    assert_equal response.usage, CodexAgent::Trajectory.new(saved).usage

    record_usage = false
    assert_equal "missing host-recorded usage for recovered turn", recover.call.error
    config.agent.timeout = 10
    expired = agent.run(task, nil, history: response.raw_result)
    assert_equal :agent_timeout, expired.outcome.status
    assert_equal response.usage, expired.usage
    assert_equal saved.fetch("rollouts"), JSON.parse(expired.raw_result).fetch("rollouts")
    error = assert_raises(Lemans::ConfigError) { agent.run(task, nil, history: JSON.generate(thread_id: root, usage: {})) }
    assert_includes error.message, "no saved root rollout"
  end

  def test_incomplete_thread_usage
    Dir.mktmpdir do |dir|
      sessions = Pathname(dir).join("sessions")
      sessions.mkpath
      write_rollouts(sessions, "task")
      rollouts = CodexAgent::Rollout.collect(dir, "thread")
      raw = { "thread_id" => "thread", "model" => "m", "instruction" => "task", "pricing" => {}, "rollouts" => rollouts }
      rollouts.fetch("grandchild").reject! { it["type"] == "token_usage_record" }
      replay = CodexAgent::Trajectory.new(raw)
      assert_nil replay.usage
      assert_nil replay.to_atif.dig(:final_metrics, :total_prompt_tokens)
      assert_nil replay.to_atif.dig(:final_metrics, :extra, :model_calls)

      # A legacy token_count supplies cumulative tokens, but has no response ID.
      tokens = { "input_tokens" => 3, "cached_input_tokens" => 2, "output_tokens" => 4 }
      rollouts.fetch("grandchild") << { "type" => "event_msg", "payload" => { "type" => "token_count",
        "info" => { "total_token_usage" => tokens, "last_token_usage" => tokens } } }
      replay = CodexAgent::Trajectory.new(raw)
      assert_equal 50, replay.to_atif.dig(:final_metrics, :total_prompt_tokens)
      assert_nil replay.to_atif.dig(:final_metrics, :extra, :model_calls)
      assert_nil replay.usage

      rollouts.delete("child")
      replay = CodexAgent::Trajectory.new(raw)
      assert_equal [ "child" ], replay.to_atif.dig(:extra, :missing_subagents)
      assert_nil replay.usage
    end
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
    Dir.mktmpdir do |dir|
      sessions = Pathname(dir).join("sessions")
      sessions.mkpath
      write_rollouts(sessions, "task")
      prices = [ "parent-model", "child-model" ].zip([ 1.0, 2.0 ]).to_h do |id, rate|
        [ id, { "input" => rate, "output" => 3.0, "cache_read" => 0.5, "cache_write" => rate,
                "priced_as" => "openai/#{id}", "registry" => "fixture" } ]
      end
      raw = { "thread_id" => "thread", "model" => "parent-model", "pricing" => prices, "rollouts" => CodexAgent::Rollout.collect(dir, "thread") }
      replay = CodexAgent::Trajectory.new(raw)
      # 38 uncached parent tokens, 6 uncached child tokens, 6 cache reads and 12 output tokens.
      assert_in_delta 0.000089, replay.usage.cost_usd, 1e-12
      assert_equal "fixture", replay.usage.cost_source.registry
      assert_in_delta 0.000051, replay.to_atif.dig(:steps, 1, :metrics, :cost_usd), 1e-12
      prices.delete("child-model")
      replay = CodexAgent::Trajectory.new(raw)
      assert_nil replay.usage.cost_usd
      assert_equal 50, replay.usage.input_tokens
    end
  end

  private

  def write_rollouts(dir, instruction)
    write = lambda do |id, records|
      dir.join("rollout-#{id}.jsonl").write(records.each_with_index.map { |r, i| JSON.generate(r.merge(ordinal: i)) }.join("\n"))
    end
    meta = lambda do |id, parent = nil, boundary = nil|
      source = parent ? { subagent: { thread_spawn: { parent_thread_id: parent, agent_path: "/#{id}" } } } : "exec"
      { type: "session_meta", payload: { id:, source:, subagent_history_start_ordinal: boundary }.compact }
    end
    context = ->(model) { { type: "turn_context", payload: { model: } } }
    item = ->(type, **fields) { { type: "response_item", payload: { type:, **fields } } }
    message = ->(role, text) { item.call("message", role:, content: [ { text: } ]) }
    usage = lambda do |id, input|
      total = { input_tokens: input, output_tokens: 4, cached_input_tokens: 2 }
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

  def build_agent(profile, credentials)
    ENV.stub(:[], credentials.method(:[])) { CodexAgent.new(profile:, model: profile.model) }
  end
end
