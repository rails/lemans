# frozen_string_literal: true

require "test_helper"
require_relative "../antigravity"
require_relative "../unikraft"

class AntigravityTest < Minitest::Test
  include BenchFixture

  ID = "a22d1eac-0fd3-42c6-846d-0080ce18566d"

  def setup
    @profile = Lemans::Config::Agent.new("antigravity", "gemini#high")
    @profile.step_limit = @profile.exec_timeout = 0
    @profile.timeout = 90
    ENV.stub(:fetch, ->(key, default) { key == "LEMANS_ANTIGRAVITY_AUTH_FILE" ? "/does-not-exist" : default }) do
      ENV.stub(:[], ->(key) { "test-key" if key == "GEMINI_API_KEY" }) do
        @agent = Lemans::Agents.build("antigravity", profile: @profile)
      end
    end
    @task = load_task
  end

  def test_executor_placement
    assert_predicate AntigravityAgent, :recoverable?
    assert_equal "executor", @agent.placement
    assert_raises(Lemans::ConfigError) { @agent.install(@task, TestEnvironment.new) }
    @profile.placement = "host"
    assert_raises(Lemans::ConfigError) { AntigravityAgent.new(profile: @profile) }
  end

  def test_native_transcript
    calling = { "step_index" => 1, "type" => "PLANNER_RESPONSE", "status" => "DONE", "thinking" => "check both",
                "tool_calls" => [ { "name" => "run_command", "args" => { "CommandLine" => "pwd" } }, { "name" => "read_file", "args" => "/app/a" } ] }
    receipt = { "input_tokens" => 10, "output_tokens" => 2, "cache_read_tokens" => 5 }
    raw = checkpoint.merge("transcript" => [
      { "step_index" => 0, "type" => "USER_INPUT", "content" => "fix it", "created_at" => 1_700_000_000_000 },
      calling.merge("status" => "ACTIVE"), calling, calling,
      { "step_index" => 2, "type" => "CHECKPOINT" },
      { "step_index" => 3, "type" => "GENERIC", "content" => "/app" },
      { "step_index" => 4, "type" => "GENERIC", "status" => "ERROR", "error" => "denied" },
      { "step_index" => 5, "type" => "ERROR_MESSAGE", "error" => "retry" },
      { "step_index" => 6, "type" => "PLANNER_RESPONSE", "content" => "finished", "model" => "gemini", "input_tokens" => 4, "output_tokens" => 1 }
    ], "streams" => [ [ update(1, receipt), update(1, receipt), update(1, receipt.transform_values { 0 }) ] ],
      "pricing" => { "gemini" => { "input" => 2, "output" => 8, "cached" => 1, "model" => "gemini", "registry" => "original" } })
    trajectory = AntigravityAgent::Trajectory.new(raw)
    steps = trajectory.steps

    assert_empty ATIFSchema.errors(trajectory.to_atif)
    assert_equal %w[user agent system agent], steps.map { it[:source] }
    assert_equal [ 1, 2, 3, 4 ], steps.map { it[:step_id] }
    assert_equal "2023-11-14T22:13:20.000Z", steps.first[:timestamp]
    assert_equal "check both", steps[1][:reasoning_content]
    assert_equal steps[1][:tool_calls].map { it[:tool_call_id] }, steps[1].dig(:observation, :results).map { it[:source_call_id] }
    assert_equal [ "/app", "denied" ], steps[1].dig(:observation, :results).map { it[:content] }
    assert_equal [ 19, 3, 5, 2 ], trajectory.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps)
    assert_in_delta 57 / 1_000_000.0, trajectory.usage.cost_usd, 1e-12
    assert_equal "original", trajectory.usage.cost_source.registry
  end

  def test_cumulative_receipt_and_interrupted_resume
    receipt = { "event" => "result", "result" => { "conversation_id" => ID, "usage" => { "input_tokens" => 40, "output_tokens" => 4 } } }
    first = [ update(1, { "input_tokens" => 10, "output_tokens" => 1 }), receipt ]
    next_step = update(3, { "input_tokens" => 7, "cache_read_tokens" => 5, "output_tokens" => 2 })
    raw = checkpoint.merge("streams" => [ first, [ next_step, next_step ] ])
    interrupted = AntigravityAgent::Trajectory.new(raw)
    final = { "event" => "result", "result" => { "conversation_id" => ID, "usage" => { "input_tokens" => 47, "cache_read_tokens" => 5, "output_tokens" => 6 } } }
    raw.fetch("streams").last << final
    resumed = AntigravityAgent::Trajectory.new(raw)

    assert_equal [ 52, 6, 5, 2 ], interrupted.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps)
    assert_equal interrupted.usage, resumed.usage
    assert_nil resumed.usage.cost_usd

    transcript = [ { "step_index" => 1, "type" => "PLANNER_RESPONSE", "input_tokens" => 40, "output_tokens" => 4 } ]
    receipt_only = AntigravityAgent::Trajectory.new(checkpoint.merge("streams" => [ [ receipt ] ], "transcript" => transcript))
    assert_equal [ 40, 4, 1 ], receipt_only.usage.to_h.values_at(:input_tokens, :output_tokens, :steps)
  end

  def test_native_recovery_files
    raw = checkpoint.merge("wal" => Base64.strict_encode64("binary\xFF".b),
                           "brain_files" => { ".system_generated/steps/2/output.txt" => Base64.strict_encode64("prior tool output") })
    prior = AntigravityAgent::Session.recover(JSON.generate(raw))
    uploads = {}
    env = TestEnvironment.new
    env.stub(:upload, ->(local, remote) { uploads[File.basename(remote)] = File.binread(local) }) do
      AntigravityAgent::Session.new(env).prepare(nil, {}, prior:)
    end

    assert_equal({ "settings.json" => "{}", "#{ID}.db" => "SQLite format 3\0", "#{ID}.db-wal" => "binary\xFF".b, "output.txt" => "prior tool output" }, uploads)
    [ "no json", "[]", JSON.generate(checkpoint.merge("conversation_id" => "../other")),
      JSON.generate(checkpoint.merge("database" => "bad")), JSON.generate(raw.merge("wal" => "bad")),
      JSON.generate(raw.merge("brain_files" => { "../settings.json" => "" })) ].each do |raw|
      assert_raises(Lemans::ConfigError) { AntigravityAgent::Session.recover(raw) }
    end
  end

  def test_recovered_response
    first = { "step_index" => 1, "type" => "PLANNER_RESPONSE", "input_tokens" => 5, "output_tokens" => 1 }
    prior = checkpoint.merge("transcript" => [ first ])
    second = { "step_index" => 3, "type" => "PLANNER_RESPONSE", "content" => "finished" }
    events = [
      { "event" => "init", "conversation_id" => ID, "init" => { "permission_mode" => "proceed-in-sandbox" } },
      update(3, { "input_tokens" => 7, "output_tokens" => 2 }),
      { "event" => "result", "result" => { "conversation_id" => ID, "status" => "SUCCESS" } }
    ]
    launch = nil
    session = AntigravityAgent::Session
    transcript = "#{session::CONFIG}/brain/#{ID}/.system_generated/logs/transcript_full.jsonl"
    files = { transcript => JSON.generate(second), "#{session::CONFIG}/conversations/#{ID}.db" => "SQLite format 3\0" }
    env = UnikraftEnvironment.new(image: nil, resources: nil, network: nil)
    executor = lambda do |command, timeout: nil, **|
      code = 0
      output = case command
      when /realpath -e/ then "/app"
      when /agy --version/ then "1.5.25"
      when /exec unshare/
        launch = [ command, timeout ]
        events.map { JSON.generate(it) }.join("\n")
      when /find .*conversations/ then "#{ID}.db\n"
      when /find .*brain/ then ".system_generated/logs/transcript_full.jsonl\0"
      when /test -s .*db-wal/
        code = 1
        ""
      else ""
      end
      Lemans::Environment::ExecResult.new(command:, output:, exit_code: code, duration: 2)
    end
    transfer = ->(local, remote) { files[remote] = File.binread(local) }
    env.stub(:upload, transfer) do
      env.stub(:download, ->(remote, local) { File.binwrite(local, files.fetch(remote)) }) do
        env.stub(:exec, executor) do
          @agent.install(@task, env)
          response = @agent.run(@task, env, history: JSON.generate(prior))
          assert_nil response.error
          assert_equal :completed, response.outcome.status
          assert_includes launch.first, "--conversation #{ID}"
          assert_equal 85, launch.last
          raw = JSON.parse(response.raw_result)
          assert_equal 7, raw.dig("timing", "executor_elapsed_seconds")
          assert_equal [ 12, 3, 2 ], response.usage.to_h.values_at(:input_tokens, :output_tokens, :steps)
          assert_equal response.usage, AntigravityAgent::Trajectory.new(raw).usage

          files[transcript] = JSON.generate(first)
          stale = @agent.run(@task, env, history: JSON.generate(prior))
          assert_includes stale.error, "missing new model response"
          events.first["conversation_id"] = "00000000-0000-0000-0000-000000000000"
          wrong = @agent.run(@task, env, history: JSON.generate(prior))
          assert_includes wrong.error, "different conversation"
          assert_equal ID, JSON.parse(wrong.raw_result)["conversation_id"]
          events.first.fetch("init")["permission_mode"] = "request-review"
          unsafe = @agent.run(@task, env, history: JSON.generate(prior))
          assert_equal "antigravity: terminal sandbox unavailable", unsafe.error
          assert_nil unsafe.raw_result
          assert_nil unsafe.trajectory

          assert_includes launch.first, "--sandbox"
          refute_includes launch.first, "--dangerously-skip-permissions"
          settings = JSON.parse(files.fetch("#{session::CONFIG}/settings.json"))
          assert_equal "proceed-in-sandbox", settings.fetch("toolPermission")
          assert_equal %w[read_file(/app/) write_file(/app/)], settings.dig("permissions", "allow")
          assert_includes settings.dig("permissions", "deny"), "write_file(#{AntigravityAgent::STATE}/)"
        end
      end
    end
  end

  def test_exhausted_recovery
    env = TestEnvironment.new
    raw = checkpoint.merge("timing" => { "executor_elapsed_seconds" => @profile.timeout })
    response = @agent.run(@task, env, history: JSON.generate(raw))

    assert_empty env.commands
    assert_equal :agent_timeout, response.outcome.status
    assert_equal raw["database"], JSON.parse(response.raw_result)["database"]
  end

  private

  def checkpoint
    { "conversation_id" => ID, "database" => Base64.strict_encode64("SQLite format 3\0"), "model" => "gemini#high",
      "version" => "1.5.25", "streams" => [], "transcript" => [], "pricing" => {}, "timing" => { "executor_elapsed_seconds" => 5 } }
  end

  def update(index, counts)
    { "event" => "step_update", "step_update" => { "conversation_id" => ID, "step_type" => "agent_response", "step_index" => index, "usage" => counts } }
  end
end
