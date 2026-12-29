# frozen_string_literal: true

require "test_helper"
require_relative "../../examples/antigravity"

class AntigravityTest < Minitest::Test
  include BenchFixture

  ID = "a22d1eac-0fd3-42c6-846d-0080ce18566d"

  def setup
    @profile = Lemans::Config::Agent.new("antigravity", "gemini#high")
    @profile.step_limit = @profile.exec_timeout = 0
    @profile.timeout = 90
    @agent = build_agent("LEMANS_ANTIGRAVITY_AUTH_FILE" => "/does-not-exist", "GEMINI_API_KEY" => "test-key")
    @task = load_task
  end

  def test_host_login
    Dir.mktmpdir do |home|
      config = File.join(home, ".gemini/antigravity-cli")
      FileUtils.mkdir_p(config)
      legacy = File.join(config, "antigravity-oauth-token")
      unified = "#{legacy}-unified"

      Dir.stub(:home, home) do
        assert_raises(Lemans::ConfigError) { build_agent }
        assert_nil uploaded_token("GEMINI_API_KEY" => "test-key")

        File.write(unified, "new")
        assert_equal unified, uploaded_token
        File.write(legacy, "old")
        assert_equal unified, uploaded_token("GEMINI_API_KEY" => "unused")
        assert_equal legacy, uploaded_token("LEMANS_ANTIGRAVITY_AUTH_FILE" => legacy)
        File.delete(unified)
        assert_equal legacy, uploaded_token
        assert_raises(Lemans::ConfigError) { build_agent("LEMANS_ANTIGRAVITY_AUTH_FILE" => unified) }
      end
    end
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
      { "step_index" => 6, "type" => "PLANNER_RESPONSE", "content" => "finished", "model" => "gemini", "input_tokens" => 4, "cache_read_tokens" => 0, "output_tokens" => 1 }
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
    assert_in_delta 57 / 1_000_000.0, trajectory.usage.estimated_cost_usd, 1e-12
    assert_nil trajectory.usage.billed_cost_usd
    assert_equal trajectory.usage.estimated_cost_usd, trajectory.to_atif.dig(:final_metrics, :total_cost_usd)
  end

  def test_long_context_prices_each_call
    rates = { "input" => 1, "output" => 2, "long_context_threshold" => 100, "long_context" => { "input" => 3 } }
    calls = [ 60, 110 ].map.with_index do |count, index|
      { "type" => "PLANNER_RESPONSE", "step_index" => index, "input_tokens" => count, "cache_read_tokens" => 0, "output_tokens" => 5, "thinking_tokens" => 2 }
    end
    raw = checkpoint.merge("transcript" => calls, "pricing" => { "gemini" => rates }, "billed_cost_usd" => 0.0)
    trajectory = AntigravityAgent::Trajectory.new(raw)

    assert_in_delta (60 + 110 * 3 + 10 * 2) / 1_000_000.0, trajectory.usage.estimated_cost_usd, 1e-12
    assert_equal 4, trajectory.to_atif.dig(:final_metrics, :extra, :total_reasoning_tokens)
    raw["streams"] = [ [ { "event" => "result", "result" => { "conversation_id" => ID, "usage" => { "input_tokens" => 180, "cache_read_tokens" => 0, "output_tokens" => 10 } } } ] ]
    assert_nil AntigravityAgent::Trajectory.new(raw).usage.estimated_cost_usd
  end

  def test_cumulative_receipt_and_interrupted_resume
    receipt = { "event" => "result", "result" => { "conversation_id" => ID, "usage" => { "input_tokens" => 40, "cache_read_tokens" => 0, "output_tokens" => 4 } } }
    first = [ update(1, { "input_tokens" => 10, "cache_read_tokens" => 0, "output_tokens" => 1 }), receipt ]
    next_step = update(3, { "input_tokens" => 7, "cache_read_tokens" => 5, "output_tokens" => 2 })
    raw = checkpoint.merge("streams" => [ first, [ next_step, next_step ] ])
    interrupted = AntigravityAgent::Trajectory.new(raw)
    final = { "event" => "result", "result" => { "conversation_id" => ID, "usage" => { "input_tokens" => 47, "cache_read_tokens" => 5, "output_tokens" => 6 } } }
    raw.fetch("streams").last << final
    resumed = AntigravityAgent::Trajectory.new(raw)

    assert_equal [ 52, 6, 5, 2 ], interrupted.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps)
    assert_equal interrupted.usage, resumed.usage
    assert_nil resumed.usage.estimated_cost_usd

    transcript = [ { "step_index" => 1, "type" => "PLANNER_RESPONSE", "input_tokens" => 40, "cache_read_tokens" => 0, "output_tokens" => 4 } ]
    receipt_only = AntigravityAgent::Trajectory.new(checkpoint.merge("streams" => [ [ receipt ] ], "transcript" => transcript))
    assert_equal [ 40, 4, 1 ], receipt_only.usage.to_h.values_at(:input_tokens, :output_tokens, :steps)
  end

  def test_mixed_models_with_a_conversation_receipt
    counts = { "input_tokens" => 10, "output_tokens" => 1, "cache_read_tokens" => 0 }
    receipt = { "event" => "result", "result" => { "conversation_id" => ID, "usage" => counts.merge("input_tokens" => 20, "output_tokens" => 2) } }
    turns = %w[gemini-pro gemini-flash].map.with_index do |model, i|
      { "step_index" => i, "type" => "PLANNER_RESPONSE", "model" => model }
    end
    raw = checkpoint.merge("transcript" => turns, "streams" => [ [ receipt ] ])
    trajectory = AntigravityAgent::Trajectory.new(raw)
    assert_equal 20, trajectory.usage.input_tokens
    assert_equal({ "gemini-pro" => nil, "gemini-flash" => nil }, trajectory.model_usage.transform_values { it.fetch(:input_tokens) })

    turns.each_with_index { |turn, index| turn.merge!(counts, "thinking_tokens" => index) }
    models = AntigravityAgent::Trajectory.new(raw).model_usage
    assert_equal({ "gemini-pro" => 10, "gemini-flash" => 10 }, models.transform_values { it.fetch(:input_tokens) })
    assert_equal 1, AntigravityAgent::Trajectory.new(raw).result_usage.fetch(:thinking_tokens)
    assert_equal [ 0, 1 ], models.values.map { it.fetch(:thinking_tokens) }

    receipt.fetch("result").fetch("usage")["input_tokens"] = 30
    trajectory = AntigravityAgent::Trajectory.new(raw)
    assert_equal 30, trajectory.usage.input_tokens
    assert_nil trajectory.result_usage[:thinking_tokens]
    assert_equal [ [ nil, 1 ], [ nil, 1 ] ], trajectory.model_usage.values.map { it.values_at(:input_tokens, :output_tokens) }
  end

  def test_timeout_with_partial_stream_usage
    raw = checkpoint.merge("streams" => [ [ update(1, { "output_tokens" => 7 }) ] ],
                           "timing" => { "executor_elapsed_seconds" => @profile.timeout })
    response = @agent.run(@task, TestEnvironment.new, history: JSON.generate(raw))
    evidence = JSON.parse(response.raw_result)

    assert_equal :agent_timeout, response.outcome.status
    assert_equal [ nil, 7, nil, 1, nil ], response.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps, :estimated_cost_usd)
    assert_nil evidence.fetch("billed_cost_usd")
    assert_equal response.usage, AntigravityAgent::Trajectory.new(evidence).usage
  end

  def test_native_recovery_files
    raw = checkpoint.merge("outcome" => "completed", "wal" => Base64.strict_encode64("binary\xFF".b),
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

  def test_checkpoints_only_for_interrupted_sessions
    child = "00000000-0000-4000-abcd-000000000001"
    config = AntigravityAgent::Session::CONFIG
    transcript = ".system_generated/logs/transcript_full.jsonl"
    output = ".system_generated/steps/2/output.txt"
    turn = { "type" => "PLANNER_RESPONSE", "step_index" => 1, "input_tokens" => 5, "cache_read_tokens" => 0, "output_tokens" => 1 }
    files = {}
    ids = [ ID, child ]
    ids.each do |id|
      files["#{config}/brain/#{id}/#{transcript}"] = JSON.generate(turn)
      files["#{config}/brain/#{id}/#{output}"] = "output #{id}"
      files["#{config}/brain/#{id}/scratch/foo.rb"] = "script #{id}"
    end
    events = [ { event: "init", conversation_id: ID }, { event: "result", result: { conversation_id: ID, status: "SUCCESS" } } ]
    env = TestEnvironment.new(files:)
    executor = lambda do |command, **|
      text = case command
      when / exec agy / then events.map { JSON.generate(it) }.join("\n")
      when /find .*conversations/ then ids.map { "#{it}.db" }.join("\n")
      when /find .*brain/ then [ transcript, output, "scratch/foo.rb" ].join("\0")
      else ""
      end
      Lemans::Environment::ExecResult.new(command:, output: text, exit_code: 0, duration: 2)
    end

    env.stub(:exec, executor) do
      response = @agent.run(@task, env)
      assert_equal :completed, response.outcome.status
      raw = JSON.parse(response.raw_result)
      assert_equal response.usage, AntigravityAgent::Trajectory.new(raw).usage
      [ raw, raw.fetch("subagents").fetch(child) ].zip(ids).each do |conversation, id|
        assert_empty conversation.slice("database", "wal")
        assert_equal [ turn ], conversation.fetch("transcript")
        assert_equal({ output => "output #{id}", "scratch/foo.rb" => "script #{id}" }, conversation.fetch("brain_files").transform_values { Base64.strict_decode64(it) })
      end
      error = assert_raises(Lemans::ConfigError) { AntigravityAgent::Session.recover(response.raw_result) }
      assert_equal "antigravity: completed session has no recovery checkpoint", error.message

      ids.each do |id|
        files["#{config}/conversations/#{id}.db"] = "SQLite format 3\0#{id}"
        files["#{config}/conversations/#{id}.db-wal"] = "wal #{id}"
      end
      ids.delete(ID)
      assert_equal "antigravity: missing native conversation database", @agent.run(@task, env).error
      ids.unshift(ID)
      events.pop
      failed = @agent.run(@task, env)
      assert_equal :agent_error, failed.outcome.status
      prior = AntigravityAgent::Session.recover(failed.raw_result)
      [ prior, prior.fetch("subagents").fetch(child) ].zip(ids).each do |conversation, id|
        assert_equal "SQLite format 3\0#{id}", Base64.strict_decode64(conversation.fetch("database"))
        assert_equal "wal #{id}", Base64.strict_decode64(conversation.fetch("wal"))
      end
    end
  end

  def test_recovered_response
    first = { "step_index" => 1, "type" => "PLANNER_RESPONSE", "input_tokens" => 5, "cache_read_tokens" => 0, "output_tokens" => 1 }
    prior = checkpoint.merge("transcript" => [ first ])
    second = { "step_index" => 3, "type" => "PLANNER_RESPONSE", "content" => "finished" }
    events = [
      { "event" => "init", "conversation_id" => ID, "init" => { "permission_mode" => "always-proceed" } },
      update(3, { "input_tokens" => 7, "cache_read_tokens" => 0, "output_tokens" => 2 }),
      "agy {diagnostic} #{JSON.generate("event" => "result", "result" => { "conversation_id" => ID, "status" => "SUCCESS" })}"
    ]
    launch = nil
    exit_code = 137
    session = AntigravityAgent::Session
    transcript = "#{session::CONFIG}/brain/#{ID}/.system_generated/logs/transcript_full.jsonl"
    files = { transcript => JSON.generate(second), "#{session::CONFIG}/conversations/#{ID}.db" => "SQLite format 3\0" }
    env = TestEnvironment.new
    executor = lambda do |command, timeout: nil, **|
      code = 0
      output = case command
      when /agy --version/ then "1.5.25"
      when / exec agy /
        launch = [ command, timeout ]
        code = exit_code
        events.map { it.is_a?(String) ? it : JSON.generate(it) }.join("\n")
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
          args = Shellwords.split(launch.first)
          assert_includes args, "--dangerously-skip-permissions"
          refute_includes args, "--sandbox"
          refute_includes args, "--disable-slash-commands"
          assert_equal [ "cd", @task.environment.workdir, "&&", "HOME=#{session::HOME_DIR}", "exec", "agy" ], args[args.index("cd"), 6]
          settings = JSON.parse(files.fetch("#{session::CONFIG}/settings.json"))
          assert_equal({ "allowNonWorkspaceAccess" => true, "modelProvider" => "gemini" }, settings)
          assert_equal 85, launch.last
          raw = JSON.parse(response.raw_result)
          assert_equal "1.5.25", raw.fetch("version")
          assert_empty raw.slice("database", "wal")
          assert_equal 7, raw.dig("timing", "executor_elapsed_seconds")
          assert_equal [ 12, 3, 2 ], response.usage.to_h.values_at(:input_tokens, :output_tokens, :steps)
          assert_equal response.usage, AntigravityAgent::Trajectory.new(raw).usage
          assert_equal raw.fetch("usage"), raw.fetch("model_usage").fetch("gemini")
          assert_nil raw.fetch("billed_cost_usd")

          Tempfile.create("agy-oauth") do |file|
            subscription = build_agent("LEMANS_ANTIGRAVITY_AUTH_FILE" => file.path)
            subscription.install(@task, env)
            run = subscription.stub(:model_price, { "input" => 1, "output" => 2 }) { subscription.run(@task, env) }
            assert_equal :completed, run.outcome.status
            assert_includes Shellwords.split(launch.first), "--dangerously-skip-permissions"
            evidence = JSON.parse(run.raw_result)
            assert_equal [ 0.0, 0.000011 ], evidence.fetch_values("billed_cost_usd", "estimated_cost_usd")
            assert_equal run.usage, AntigravityAgent::Trajectory.new(evidence).usage
          end

          receipt = events.pop
          events << "agy diagnostic"
          errors = { 124 => [ :agent_timeout, nil ], 137 => [ :agent_error, "antigravity: no successful result (exit 137): agy diagnostic" ] }
          errors.each do |code, (outcome, error)|
            exit_code = code
            log = nil
            interrupted = @agent.run(@task, env, history: JSON.generate(prior)) { |io| log = io.read }
            assert_equal [ *events.first(2).map { JSON.generate(it) }, "agy diagnostic" ].join("\n"), log
            assert_equal [ outcome, error ], [ interrupted.outcome.status, interrupted.error ]
            assert_equal response.usage, interrupted.usage
            assert_equal prior.fetch("database"), session.recover(interrupted.raw_result).fetch("database")
          end
          exit_code = 124
          init = events.shift
          assert_includes @agent.run(@task, env, history: JSON.generate(prior)).error, "no successful result (exit 124)"
          events.unshift(init)
          events[-1] = receipt
          files[transcript] = JSON.generate(first)
          stale = @agent.run(@task, env, history: JSON.generate(prior))
          assert_includes stale.error, "missing new model response"
          assert_equal prior.fetch("database"), session.recover(stale.raw_result).fetch("database")
          events.first["conversation_id"] = "00000000-0000-0000-0000-000000000000"
          wrong = @agent.run(@task, env, history: JSON.generate(prior))
          assert_includes wrong.error, "different conversation"
          assert_equal ID, JSON.parse(wrong.raw_result)["conversation_id"]
        end
      end
    end
  end

  def test_delegated_conversations_are_counted_once_and_restored
    child = "00000000-0000-4000-abcd-000000000001"
    grandchild = "00000000-0000-4000-abcd-000000000002"
    turn = { "type" => "PLANNER_RESPONSE", "step_index" => 1, "input_tokens" => 10, "cache_read_tokens" => 2, "output_tokens" => 3,
             "thinking_tokens" => 1, "total_tokens" => 13 }
    delegate = lambda do |id|
      [ turn.merge("tool_calls" => [ { "name" => "invoke_subagent", "args" => {} } ]),
        { "type" => "GENERIC", "step_index" => 2, "content" => JSON.generate("conversationId" => id) } ]
    end
    inner = checkpoint.slice("database", "transcript").merge("transcript" => [ turn ])
    raw = checkpoint.merge("transcript" => delegate.call(child), "billed_cost_usd" => 0.0,
                           "pricing" => { "gemini" => { "input" => 1, "output" => 2, "cached" => 0.5 } },
                           "subagents" => { child => inner.merge("transcript" => delegate.call(grandchild)), grandchild => inner })
    trajectory = AntigravityAgent::Trajectory.new(raw)
    atif = trajectory.to_atif

    assert_empty ATIFSchema.errors(atif)
    assert_equal [ 36, 9, 6, 3 ], trajectory.usage.to_h.values_at(:input_tokens, :output_tokens, :cached_tokens, :steps)
    assert_equal 0.0, atif.dig(:final_metrics, :total_cost_usd)
    assert_in_delta 0.000051, atif.dig(:final_metrics, :extra, :estimated_cost_usd), 1e-12
    assert_equal 0.0, atif.dig(:steps, 0, :metrics, :cost_usd)
    assert_in_delta 0.000017, atif.dig(:steps, 0, :metrics, :extra, :estimated_cost_usd), 1e-12
    assert_equal 0.0, atif.dig(:subagent_trajectories, 0, :final_metrics, :total_cost_usd)
    assert_equal 3, atif.dig(:final_metrics, :total_steps)
    assert_equal child, atif.dig(:steps, 0, :observation, :results, 0, :subagent_trajectory_ref, 0, :trajectory_id)
    # Neither child transcript identifies its model yet.
    assert_equal 12, trajectory.model_usage.fetch("gemini").fetch(:input_tokens)
    raw.fetch("subagents").each_value { |conversation| conversation.fetch("transcript").first["model"] = "child-model" }
    raw.fetch("transcript").first["model"] = "gemini"
    raw.fetch("timing")["executor_elapsed_seconds"] = @profile.timeout
    saved = JSON.parse(@agent.run(@task, TestEnvironment.new, history: JSON.generate(raw)).raw_result)
    assert_equal [ 36, 9, 6, 3 ], saved.fetch("usage").fetch_values("input_tokens", "output_tokens", "cached_tokens", "steps")
    assert_equal [ 24, 6, 4, 2 ], saved.fetch("model_usage").fetch("child-model").fetch_values("input_tokens", "output_tokens", "cached_tokens", "steps")
    assert_equal 12, saved.dig("model_usage", "gemini", "input_tokens")
    details = %w[uncached_input_tokens thinking_tokens native_total_tokens]
    assert_equal [ 30, 3, 39 ], saved.fetch("usage").fetch_values(*details)
    assert_equal [ 20, 2, 26 ], saved.fetch("model_usage").fetch("child-model").fetch_values(*details)
    env = TestEnvironment.new
    AntigravityAgent::Session.new(env).prepare(nil, {}, prior: AntigravityAgent::Session.recover(JSON.generate(raw)))
    [ ID, child, grandchild ].each { |id| assert_includes env.uploads.map(&:last), "#{AntigravityAgent::Session::CONFIG}/conversations/#{id}.db" }
    raw.fetch("subagents").delete(grandchild)
    missing = AntigravityAgent::Trajectory.new(raw).usage
    assert_equal 0.0, missing.billed_cost_usd
    assert missing.to_h.except(:billed_cost_usd).values.all?(&:nil?)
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

  def build_agent(credentials = {})
    ENV.stub(:[], credentials.method(:[])) { Lemans::Agents.build("antigravity", profile: @profile) }
  end

  def uploaded_token(credentials = {})
    env = TestEnvironment.new
    build_agent(credentials).run(@task, env)
    env.uploads.rassoc("#{AntigravityAgent::Session::CONFIG}/antigravity-oauth-token")&.first
  end

  def checkpoint
    { "conversation_id" => ID, "database" => Base64.strict_encode64("SQLite format 3\0"), "model" => "gemini#high",
      "version" => "1.5.25", "streams" => [], "transcript" => [], "pricing" => {}, "timing" => { "executor_elapsed_seconds" => 5 } }
  end

  def update(index, counts)
    { "event" => "step_update", "step_update" => { "conversation_id" => ID, "step_type" => "agent_response", "step_index" => index, "usage" => counts } }
  end
end
