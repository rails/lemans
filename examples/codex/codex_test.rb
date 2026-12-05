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
    refute_predicate CodexAgent, :recoverable?

    profile.placement = "executor"
    error = assert_raises(Lemans::ConfigError) { Lemans::Agents.build("codex", profile:, model: profile.model) }
    assert_equal "codex does not support executor placement", error.message

    profile.placement = nil
    _, warning = capture_io { build_agent(profile, credentials) }
    assert_equal "codex: cannot enforce agent.step_limit, agent.exec_timeout during a turn\n", warning

    profile.max_output_tokens = 32
    profile.cost_limit = 1
    _, warning = capture_io { build_agent(profile, credentials) }
    assert_equal "codex: cannot enforce agent.step_limit, agent.exec_timeout, agent.max_output_tokens, agent.cost_limit during a turn\n", warning

    profile.step_limit = profile.exec_timeout = profile.max_output_tokens = 0
    profile.cost_limit = nil
    assert_silent { build_agent(profile, credentials) }
  end

  def test_codex_placement
    data = { task: "hello-world", agent: "codex", model: "m/model-a" }

    assert_equal "executor", Lemans::Result.from_json(data).placement
    assert_equal "host", Lemans::Result.from_json(data.merge(placement: "host")).placement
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
        assert_equal auth.realpath, home.join("auth.json").realpath
        assert_equal auth.dirname.join("auth.lock"), home.join("auth.lock").readlink
        auth.sub_ext(".new").write(JSON.generate(tokens: { access_token: "new", refresh_token: "rotated" }))
        File.rename(auth.sub_ext(".new"), auth)
        assert_equal "rotated", JSON.parse(home.join("auth.json").read).dig("tokens", "refresh_token")
      end
      agent.stub(:with_executor, ->(_environment, &block) { block.call([ "executor" ]) }) do
        CodexAgent::RPCSession.stub(:open, open) { agent.run(nil, nil) }
      end
      assert_path_exists auth
    end
  end

  def test_completed_turn_survives_latency_probe_failure
    config = load_config
    agent = build_agent(config.agent, "OPENAI_API_KEY" => "example-key", "LEMANS_CODEX_AUTH_FILE" => "/unused")
    task = load_task(config)
    totals = { input_tokens: 40, output_tokens: 4, cached_input_tokens: 10 }
    record = { type: "token_usage_record", payload: { response_id: "one", thread_token_usage: totals } }
    incoming = [
      { id: 1, result: {} }, { id: 2, result: { thread: { id: "thread" } } },
      { method: "turn/completed", params: { threadId: "thread", turn: { status: "completed", durationMs: 1200 } } },
      { id: 3, result: {} }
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
      home.join("sessions/rollout-thread.jsonl").write(JSON.generate(record))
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
    assert_equal 40, result.usage.input_tokens
    assert_equal 1, result.usage.steps
    refute_includes store.artifacts(result), "codex.jsonl"
    agent_result = JSON.parse(store.read_artifact(result, "agent.result.json"))
    assert_equal 40, agent_result.dig("usage", "input_tokens")
    assert_equal 1.2, agent_result.dig("timing", "codex_turn_seconds")
  end

  private

  def build_agent(profile, credentials)
    ENV.stub(:[], credentials.method(:[])) { CodexAgent.new(profile:, model: profile.model) }
  end
end
