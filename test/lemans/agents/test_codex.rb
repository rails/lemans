# frozen_string_literal: true

require "test_helper"
require_relative "../../../examples/codex/agent"
Lemans::Agents.unregister("codex")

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

  def test_host_only_placement
    Lemans::Agents.register("codex", CodexAgent)
    profile = load_config.agent
    assert_equal CodexAgent, Lemans::Agents.lookup("codex")
    assert_equal "host", CodexAgent.default_placement
    assert_predicate CodexAgent, :host_placement_supported?
    refute_predicate CodexAgent, :executor_placement_supported?
    refute_predicate CodexAgent, :recoverable?

    profile.placement = "executor"
    error = assert_raises(Lemans::ConfigError) { Lemans::Agents.build("codex", profile:) }
    assert_equal "codex does not support executor placement", error.message
  ensure
    Lemans::Agents.unregister("codex")
  end

  def test_completed_turn_survives_latency_probe_failure
    config = load_config
    config.agent.cost_limit = nil
    agent = Class.new(CodexAgent) { def auth_snapshot = "{}" }.new(profile: config.agent)
    task = load_task(config)
    totals = { input_tokens: 40, output_tokens: 4, cached_input_tokens: 10 }
    record = { type: "token_usage_record", payload: { response_id: "one", thread_token_usage: totals } }
    incoming = [
      { id: 1, result: {} }, { id: 2, error: { message: "unsupported" } }, { id: 3, result: { thread: { id: "thread" } } },
      { method: "turn/completed", params: { threadId: "thread", turn: { status: "completed", durationMs: 1200 } } },
      { id: 4, result: {} }
    ]
    open = lambda do |_argv, cwd:, env:, &block|
      home = Pathname(env.fetch("CODEX_HOME"))
      assert_includes home.join("environments.toml").read, "include_local = false"
      assert_empty Dir.children(cwd)
      home.join("sessions").mkpath
      home.join("sessions/rollout-thread.jsonl").write(JSON.generate(record))
      input = StringIO.new
      rpc = CodexAgent::RPCSession.new(input, StringIO.new(incoming.map { JSON.generate(it) }.join("\n")))
      response = block.call(rpc)
      requests = input.string.lines.map { JSON.parse(it) }
      assert_equal %w[initialize initialized environment/info thread/start turn/start], requests.map { it["method"] }
      assert_equal [ { "environmentId" => "task", "cwd" => task.environment.workdir } ],
                   requests.find { it["method"] == "thread/start" }.dig("params", "environments")
      response
    end
    executor = ->(_environment, &block) { block.call(%w[docker exec -i test codex-exec-server --listen stdio]) }
    store = TestStore.new
    env = TestEnvironment.new(on_command: ->(files) { files["/logs/verifier/reward.txt"] = "1" })
    result = CodexAgent::RPCSession.stub(:open, open) do
      agent.stub(:with_executor, executor) do
        agent.stub(:install, nil) { Lemans::Trial.new(task, agent:, environment: env, store:).run }
      end
    end

    assert_equal :completed, result.status, result.detail
    assert_equal "codex", result.agent
    assert_equal "host", result.placement
    assert_equal "codex", JSON.parse(store.read_artifact(result, "trajectory.json")).dig("agent", "name")
    assert_nil result.executor_latency
    assert_equal 40, result.usage.input_tokens
    assert_equal 1, result.usage.steps
    assert_equal JSON.generate(record), store.read_artifact(result, "codex.jsonl")
    assert_equal 1.2, JSON.parse(store.read_artifact(result, "agent.result.json")).dig("timing", "codex_turn_seconds")
  end
end
