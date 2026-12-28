# frozen_string_literal: true

require "test_helper"
require_relative "../../examples/opencode"

class OpenCodeAgentTest < Minitest::Test
  MODEL = "openrouter/moonshotai/kimi-k2.5"

  class TestOpenCodeEnvironment < TestEnvironment
    attr_accessor :events, :status, :memory, :subagents
    attr_reader :env

    def exec(command, timeout: nil, env: {})
      if command.include?("exec opencode db")
        commands << command
        return ExecResult.new(command:, output: JSON.generate(subagents || []), exit_code: 0, duration: 0)
      end
      if command.include?("/sys/fs/cgroup/memory.")
        output = memory&.shift
        raise Lemans::InfrastructureError, "unavailable" if output == :unavailable

        return ExecResult.new(command:, output: output.to_s, exit_code: 0, duration: 0)
      end
      return super unless command.include?("exec opencode run")

      @env = env
      commands << command
      timeouts << timeout
      output = events.map { it.is_a?(String) ? it : JSON.generate({ sessionID: "session" }.merge(it)) }.join("\n")
      ExecResult.new(command:, output:, exit_code: status || 0, duration: 1)
    end
  end

  def setup
    @profile = Lemans::Config::Agent.new("opencode", MODEL)
    @profile.step_limit = @profile.exec_timeout = 0
    @task = Struct.new(:instruction, :environment).new("fix 'this'\n$(false)", Struct.new(:workdir).new("/my project"))
    @sandbox = TestOpenCodeEnvironment.new
    @sandbox.events = [ { type: "step_start", part: {} }, finish("stop") ]
  end

  def test_configuration
    assert_equal OpenCodeAgent, Lemans::Agents.lookup("opencode")
    assert_equal "opencode: export OPENROUTER_API_KEY", assert_raises(Lemans::ConfigError) { build_agent("OPENROUTER_API_KEY" => "") }.message
    @profile.step_limit = 10
    _, warning = capture_io { build_agent }
    assert_includes warning, "agent.step_limit"

    @profile.environment.network = Lemans::Config::NetworkPolicy.new("none")
    assert_includes assert_raises(Lemans::ConfigError) { build_agent }.message, "openrouter.ai"
    @profile.models = [ "z-ai/glm-5.2" ]
    assert_includes assert_raises(Lemans::ConfigError) { build_agent }.message, "openrouter/<author>/<model>"
  end

  def test_routing
    agent = build_agent("LEMANS_PROVIDER_ORDER" => "a, b/fp8", "OPENROUTER_PROVIDER_ORDER" => "c")
    agent.install(@task, @sandbox)
    agent.run(@task, @sandbox)

    assert_includes @sandbox.commands.first, OpenCodeAgent::VERSION
    assert_includes @sandbox.commands.first, 'dir="${HOME:-/root}/.local/bin"'
    assert_includes @sandbox.commands[-2], "/.opencode/bin:$PATH:${HOME:-/root}/.local/bin"
    assert_equal "test-secret", @sandbox.env["OPENROUTER_API_KEY"]
    refute_includes @sandbox.commands.join, "test-secret"
    assert_equal @profile.timeout, @sandbox.timeouts[-2]
    assert_equal @task.instruction, Shellwords.split(@sandbox.commands[-2].delete_suffix(" </dev/null")).last
    assert_equal "rm -rf -- #{OpenCodeAgent::STATE}", @sandbox.commands.last
    assert_equal({ "order" => [ "a", "b/fp8" ], "allow_fallbacks" => false }, routing)

    build_agent("OPENROUTER_PROVIDER_ORDER" => "c").run(@task, @sandbox)
    assert_equal [ "c" ], routing["order"]
    build_agent.run(@task, @sandbox)
    assert_nil routing
    refute config.key?("provider")
  end

  def test_project_and_tools
    build_agent.run(@task, @sandbox)

    assert_includes @sandbox.commands[-2], 'cd /my\ project && exec opencode run'
    assert_equal({ "OPENCODE_ENABLE_EXA" => "1" }, search_flags)
    refute @sandbox.env.key?("OPENCODE_DISABLE_PROJECT_CONFIG")
    assert_nil config.dig("permission", "task")
    assert_nil config.dig("permission", "websearch")
    assert_equal [ "openrouter" ], config["enabled_providers"]
    assert_equal "disabled", config["share"]
  end

  def test_search_allowlist
    @profile.environment.network = Lemans::Config::NetworkPolicy.new("allowlist", %w[openrouter.ai search.parallel.ai mcp.exa.ai])
    build_agent.run(@task, @sandbox)
    assert_equal({ "OPENCODE_ENABLE_EXA" => "1" }, search_flags)

    @profile.environment.network = Lemans::Config::NetworkPolicy.new("allowlist", %w[openrouter.ai search.parallel.ai])
    build_agent.run(@task, @sandbox)
    assert_equal({ "OPENCODE_ENABLE_PARALLEL" => "1" }, search_flags)

    @profile.environment.network = Lemans::Config::NetworkPolicy.new("allowlist", [ "openrouter.ai" ])
    _, warning = capture_io { build_agent.run(@task, @sandbox) }

    assert_includes warning, "web search needs mcp.exa.ai or search.parallel.ai"
    assert_empty search_flags
  end

  def test_subagents
    state = { input: { prompt: "inspect" }, output: "done", metadata: { sessionId: "child" } }
    resumed = state.merge(input: { task_id: "child", prompt: "follow up" })
    session = { sessionID: "child", parentID: "session" }
    @sandbox.events = [
      session.merge(type: "user", part: { text: "inspect" }), start_event("1"), session.merge(start_event("child-1")),
      session.merge(type: "tool_use", part: { tool: "websearch", state: { output: "test-secret" } }),
      session.merge(finish("stop")), session.merge(type: "error", error: { name: "ChildError" }),
      { type: "tool_use", part: { tool: "task", callID: "one", state: } }, finish("tool-calls"),
      start_event("2"), { type: "tool_use", part: { tool: "task", callID: "two", state: resumed } }, finish("stop")
    ]
    @sandbox.subagents = [
      child_part("text", role: "user", text: "inspect"), child_part("step-start"),
      child_part("tool", tool: "websearch", callID: "search", state: { input: { query: "Rails" }, output: "test-secret" }),
      child_part("step-finish", **finish("stop")[:part]), child_part("text", role: "user", text: "follow up"),
      child_part("step-start"), child_part("text", text: "done"), child_part("step-finish", **finish("stop")[:part])
    ]
    agent = build_agent
    agent.install(@task, @sandbox)
    log = nil
    result = agent.run(@task, @sandbox) { |io| log = io.each_line.map { JSON.parse(it) } }
    raw = JSON.parse(result.raw_result)
    document = result.trajectory.to_atif
    child = document.fetch(:subagent_trajectories).first

    assert_predicate result.outcome, :completed?
    tools = log.select { it["type"] == "tool_use" }
    assert_equal %w[websearch task task], tools.map { it.dig("part", "tool") }
    assert_equal [ "child", "session" ], tools.first.values_at("sessionID", "parentID")
    assert_equal "[REDACTED]", tools.first.dig("part", "state", "output")
    assert_equal [ "ChildError" ], log.filter_map { it.dig("error", "name") }
    assert_equal "session", document[:session_id]
    assert_equal 6, raw.fetch("events").size
    assert_empty ATIFSchema.errors(document)
    assert_equal [ 44, 24, 12, 4 ], result.usage.as_json.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps)
    assert_in_delta 0.04, result.usage.estimated_cost_usd
    assert_equal 4, document.dig(:final_metrics, :total_steps)
    assert_equal 1, document[:subagent_trajectories].size
    assert_equal "child", child[:trajectory_id]
    assert_equal "child", document.dig(:steps, 1, :observation, :results, 0, :subagent_trajectory_ref, 0, :trajectory_id)
    assert_equal "inspect", child.dig(:steps, 0, :message)
    assert_equal "websearch", child.dig(:steps, 1, :tool_calls, 0, :function_name)
    assert_equal 2, child.dig(:final_metrics, :total_steps)
    assert_equal "follow up", child.dig(:steps, 2, :message)
    assert_equal 8, raw.dig("subagents", "child").size
    refute_includes result.raw_result, "test-secret"
    assert_equal "rm -rf -- #{OpenCodeAgent::STATE}", @sandbox.commands.last

    @sandbox.subagents.clear
    missing = agent.run(@task, @sandbox)
    assert_predicate missing.outcome, :agent_error?
    assert_includes missing.error, "missing subagent usage"
    assert_nil missing.usage.steps
  end

  def test_timeout_during_delegation
    @sandbox.status = 124
    @sandbox.events = [ start_event("1"), finish("tool-calls"), start_event("2") ]
    @sandbox.subagents = [
      child_part("text", role: "user", text: "inspect"), child_part("step-start"), child_part("step-finish", **finish("stop")[:part])
    ]
    result = build_agent.run(@task, @sandbox)

    assert_predicate result.outcome, :agent_timeout?
    assert_equal 2, result.usage.steps
    assert_in_delta 0.02, result.usage.estimated_cost_usd
  end

  def test_exec_timeout
    @profile.exec_timeout = 300
    _, warning = capture_io { build_agent.run(@task, @sandbox) }
    refute_includes warning, "agent.exec_timeout"
    assert_equal [ "file://#{OpenCodeAgent::STATE}/hooks.js" ], config["plugin"]
    hook = @sandbox.commands[-3]
    assert_includes hook, "offline=true > #{OpenCodeAgent::STATE}/config/opencode/.npmrc"
    assert_includes hook, "const timeout = 300000"
    assert_includes hook, 'if (tool === "bash" && timeout) args.timeout = Math.min(args.timeout ?? 120000, timeout)'
    assert_equal @profile.timeout, @sandbox.timeouts[-2]
    assert_equal "rm -rf -- #{OpenCodeAgent::STATE}", @sandbox.commands.last
  end

  def test_logging_without_exec_timeout
    build_agent.run(@task, @sandbox)

    assert_equal [ "file://#{OpenCodeAgent::STATE}/hooks.js" ], config["plugin"]
    hook = @sandbox.commands[-3]
    assert_includes hook, "const timeout = null"
    assert_includes hook, "message.part.updated"
    assert_includes hook, "process.stdout.write"
  end

  def test_effort
    model = "openrouter/z-ai/glm-5.4#max"
    @profile.models = [ model ]
    agent = build_agent("LEMANS_PROVIDER_ORDER" => "modal")
    result = agent.run(@task, @sandbox)
    argv = Shellwords.split(@sandbox.commands[-2])
    options = config.dig("provider", "openrouter", "models", "z-ai/glm-5.4", "options")

    assert_equal "openrouter/z-ai/glm-5.4", argv[argv.index("--model") + 1]
    assert_equal "openrouter/z-ai/glm-5.4", config["small_model"]
    assert_equal({ "effort" => "max" }, options["reasoning"])
    assert_equal({ "order" => [ "modal" ], "allow_fallbacks" => false }, options["provider"])
    assert_equal model, agent.model
    assert_equal model, JSON.parse(result.raw_result)["model"]
    assert_equal model, result.trajectory.to_atif.dig(:agent, :model_name)

    @profile.models = [ "openrouter/meta/muse-glimmer-1.5#xhigh" ]
    build_agent.run(@task, @sandbox)

    assert_equal({ "reasoning" => { "effort" => "xhigh" } }, config.dig("provider", "openrouter", "models", "meta/muse-glimmer-1.5", "options"))
    [ "#{MODEL}#", "#{MODEL}#high#max" ].each do |invalid|
      @profile.models = [ invalid ]
      assert_raises(Lemans::ConfigError) { build_agent }
    end
  end

  def test_trajectory
    @sandbox.events = [
      "diagnostic", "{broken", { type: "step_start", part: {} },
      { type: "reasoning", part: { text: "inspect" } },
      { type: "tool_use", part: { tool: "bash", callID: "one", state: { input: { command: "pwd" }, output: "/work" } } },
      finish("tool-calls"), { type: "step_start", part: {} }, { type: "text", part: { text: "done" } }, finish("stop")
    ]
    result = build_agent.run(@task, @sandbox)
    document = result.trajectory.to_atif

    assert_predicate result.outcome, :completed?
    assert_equal [ 22, 12, 6, 2 ], result.usage.as_json.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps)
    assert_in_delta 0.02, result.usage.estimated_cost_usd
    assert_nil result.usage.billed_cost_usd
    assert_equal "inspect", document.dig(:steps, 1, :reasoning_content)
    assert_equal "pwd", document.dig(:steps, 1, :tool_calls, 0, :arguments, "command")
    assert_equal "/work", document.dig(:steps, 1, :observation, :results, 0, :content)
    assert_equal "done", document.dig(:steps, 2, :message)
    assert_equal 2, JSON.parse(result.raw_result).dig("usage", "steps")
  end

  def test_repeated_starts
    @sandbox.events = [ start_event("1"), { type: "reasoning", part: { text: "inspect" } },
      { type: "tool_use", part: { tool: "bash", callID: "one", state: { input: { command: "pwd" }, output: "/work" } } },
      finish("tool-calls"), start_event("4", messageID: "B"), { type: "text", part: { text: "done" } }, finish("stop") ]
    original = build_agent.run(@task, @sandbox)
    @sandbox.events.insert(1, start_event("2"), start_event("3"))
    result = build_agent.run(@task, @sandbox)

    assert_predicate result.outcome, :completed?
    assert_equal original.usage, result.usage
    assert_equal original.trajectory.to_atif, result.trajectory.to_atif
    assert_equal [ 1, 2, 3 ], result.trajectory.to_atif[:steps].map { it[:step_id] }
    assert_equal 9, JSON.parse(result.raw_result)["events"].size
  end

  def test_distinct_starts
    first = start_event("1")
    second = start_event("2")
    pairs = [ [ first, start_event("2", messageID: "B") ], [ first, start_event("2", snapshot: "changed") ],
      [ first, second.merge(sessionID: "other") ], [ start_event("1", messageID: nil), start_event("2", messageID: nil) ],
      [ first.merge(sessionID: ""), second.merge(sessionID: "") ], [ first.merge(sessionID: nil), second.merge(sessionID: nil) ] ]
    [ { type: "text", part: { text: "hello" } }, { type: "reasoning", part: { text: "why" } },
      { type: "tool_use", part: { tool: "bash", callID: "one", state: { output: "ok" } } }, { type: "other" } ].each do |event|
      pairs << [ first, event, second ]
    end
    pairs.each do |events|
      @sandbox.events = [ *events, finish("stop") ]
      result = build_agent.run(@task, @sandbox)

      assert_predicate result.outcome, :agent_error?
      assert_includes result.error, "step 2 missing step_finish"
      assert_equal 3, result.trajectory.to_atif[:steps].size
    end

    @sandbox.events = [ first, finish("tool-calls"), second, finish("stop") ]
    assert_equal 2, build_agent.run(@task, @sandbox).usage.steps
  end

  def test_incomplete_repeated_starts
    @sandbox.events = [ start_event("1"), start_event("2") ]
    assert_includes build_agent.run(@task, @sandbox).error, "step 2 missing step_finish"
    @sandbox.events << { type: "step_finish", part: { reason: "stop" } }
    assert_includes build_agent.run(@task, @sandbox).error, "step 2 missing usage metrics"
    @sandbox.events[-1] = finish("length")
    assert_includes build_agent.run(@task, @sandbox).error, "output token limit"
    @sandbox.events[-1] = finish("stop")
    @sandbox.events << { type: "error", error: { name: "APIError" } }
    assert_includes build_agent.run(@task, @sandbox).error, "APIError"
    @sandbox.events.pop
    @sandbox.status = 124
    assert_predicate build_agent.run(@task, @sandbox).outcome, :agent_timeout?
    @sandbox.status = 137
    assert_includes build_agent.run(@task, @sandbox).error, "SIGKILL"
  end

  def test_log_survives_cleanup_failure
    sandbox = TestOpenCodeEnvironment.new(fails: /\Arm -rf -- /)
    sandbox.events = [ "diagnostic test-secret" ]
    log = nil
    assert_raises(Lemans::InfrastructureError) do
      build_agent.run(@task, sandbox) { log = it.read }
    end

    assert_equal "diagnostic [REDACTED]", log
  end

  def test_incomplete_runs
    @sandbox.events << { type: "error", error: { data: { message: "invalid test-secret" } } }
    log = nil
    result = build_agent.run(@task, @sandbox) { log = it.read }

    assert_predicate result.outcome, :agent_error?
    assert_includes result.error, "invalid [REDACTED]"
    refute_includes log + result.raw_result, "test-secret"

    @sandbox.events.pop
    @sandbox.status = 1
    assert_predicate build_agent.run(@task, @sandbox).outcome, :agent_error?
    @sandbox.status = 0
    @sandbox.events << { type: "step_start", part: {} }
    assert_predicate build_agent.run(@task, @sandbox).outcome, :agent_error?
    @sandbox.status = 124
    interrupted = build_agent.run(@task, @sandbox)

    assert_predicate interrupted.outcome, :agent_timeout?
    assert_equal 1, interrupted.usage.steps
  end

  def test_length_limit
    @profile.max_output_tokens = 8192
    @sandbox.events.last[:part].merge!(reason: "length", tokens: { input: 42, output: 0, reasoning: 8192 })
    result = build_agent.run(@task, @sandbox)

    assert_equal "8192", @sandbox.env["OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX"]
    assert_predicate result.outcome, :agent_error?
    assert_equal "opencode: incomplete run (exit 0): output token limit reached (8192 tokens, including 8192 reasoning)", result.error

    @sandbox.status = 137
    assert_includes build_agent.run(@task, @sandbox).error, "SIGKILL"
  end

  def test_memory
    @sandbox.memory = [ "oom_kill 1\n", "peak 4000\nmax 4096\noom 3\noom_kill 2\nkernel_oom_kill 4\n" ]
    @sandbox.status = 137
    result = build_agent.run(@task, @sandbox)

    assert_predicate result.outcome, :agent_error?
    assert_includes result.error, "cgroup OOM kill count increased"
    memory = JSON.parse(result.raw_result).fetch("memory")
    assert_equal({ "oom_kill" => 1 }, memory["before"])
    assert_equal({ "peak" => 4000, "max" => 4096, "oom" => 3, "oom_kill" => 2, "kernel_oom_kill" => 4 }, memory["after"])

    @sandbox.memory = [ "oom_kill 1", "oom_kill 1" ]
    refute_includes build_agent.run(@task, @sandbox).error, "OOM"

    @sandbox.memory = [ :unavailable, :unavailable ]
    @sandbox.status = 0
    result = build_agent.run(@task, @sandbox)
    assert_predicate result.outcome, :completed?
    refute JSON.parse(result.raw_result).key?("memory")
  end

  def test_registry_estimate
    @profile.models = [ "openrouter/z-ai/glm-5.4#max" ]
    @sandbox.events.last[:part][:cost] = 0
    info = RubyLLM::Model.new(id: "z-ai/glm-5.4", provider: "openrouter", max_output_tokens: 131_072,
      pricing: { text_tokens: { standard: { input_per_million: 2, output_per_million: 4, cache_read_input_per_million: 0.5 } } })
    agent = RubyLLM.models.stub(:find, info) { build_agent }
    result = agent.run(@task, @sandbox)

    assert_equal "131072", @sandbox.env["OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX"]
    assert_in_delta 41.5e-6, result.usage.estimated_cost_usd, 1e-12
    assert_nil result.usage.billed_cost_usd
    assert_equal "openrouter/z-ai/glm-5.4", JSON.parse(result.raw_result).dig("pricing", "priced_as")

    @profile.models = [ "openrouter/example/unknown" ]
    assert_nil build_agent.run(@task, @sandbox).usage.estimated_cost_usd
  end

  private

  def child_part(type, role: "assistant", **part)
    { sessionID: "child", parentID: "session", messageID: "message", role:, modelID: "moonshotai/kimi-k2.5", data: JSON.generate(part.merge(type:)) }
  end

  def start_event(id, messageID: "A", snapshot: "tree")
    { type: "step_start", part: { id:, messageID:, snapshot: } }
  end

  def config = JSON.parse(@sandbox.env["OPENCODE_CONFIG_CONTENT"])
  def search_flags = @sandbox.env.slice("OPENCODE_ENABLE_EXA", "OPENCODE_ENABLE_PARALLEL")
  def routing = config.dig("provider", "openrouter", "models", "moonshotai/kimi-k2.5", "options", "provider")

  def build_agent(overrides = {})
    values = { "OPENROUTER_API_KEY" => "test-secret" }.merge(overrides)
    ENV.stub(:[], values.method(:[])) { OpenCodeAgent.new(profile: @profile) }
  end

  def finish(reason)
    { type: "step_finish", part: { reason:, cost: 0.01, tokens: { input: 7, output: 4, reasoning: 2, cache: { read: 3, write: 1 } } } }
  end
end
