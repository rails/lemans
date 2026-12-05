# frozen_string_literal: true

require "test_helper"
require "json"

class TrialTest < Minitest::Test
  include BenchFixture

  def build_trial(environment, agent: "oracle", store: nil)
    Lemans::Trial.new(load_task, agent:, environment:, store:)
  end

  # Running the verifier command plants a reward and a check log, the way a real test.sh would.
  def sandbox(reward: "1", **)
    TestEnvironment.new(on_command: lambda { |files|
      files["/logs/verifier/reward.txt"] = reward
      files["/logs/verifier/checks.txt"] = "ran"
    }, **)
  end

  def with_multistep_task
    with_task_dir("multi") do |dir|
      dir.join("instruction.md").write(<<~MD)
        ---
        multistep: true
        ---
        Shared preamble.

        ---

        Do step one.

        ---

        Do step two.
      MD
      dir.join("verification_test.1.rb").write("step 1 checks\n")
      dir.join("solution.1.patch").write("diff a\n")
      dir.join("solution.2.patch").write("diff b\n")

      yield Lemans::TaskDefinition.load_from_directory(load_config, dir)
    end
  end

  def test_the_sandbox_ttl_covers_every_budget_of_every_step
    assert_equal 3600, build_trial(sandbox).send(:sandbox_ttl)

    with_multistep_task do |task|
      assert_equal 6600, Lemans::Trial.new(task, agent: "oracle", environment: sandbox).send(:sandbox_ttl)

      task.config.environment.sandbox_ttl = 300

      assert_equal 300, Lemans::Trial.new(task, agent: "oracle", environment: sandbox).send(:sandbox_ttl)
    end
  end

  def test_an_oracle_trial_scores_full_marks_and_stores_the_evidence
    Dir.mktmpdir do |dir|
      store = Lemans::Stores::FS.new(dir)
      env = sandbox
      result = build_trial(env, store:).run

      assert_equal :completed, result.status
      assert_predicate result, :scored?
      assert_in_delta 1.0, result.reward
      assert_in_delta 0.0, result.usage.cost_usd
      assert_equal "oracle", result.agent
      assert_equal "host", result.placement
      assert result.as_json.key?(:executor_latency_ms)
      assert_operator result.duration, :>=, 0
      assert_equal %i[environment_setup agent verifier], result.phases.map(&:name)

      verifier = env.fresh_sandboxes.fetch(0)
      assert_equal %w[allowlist], env.policies.map(&:mode)
      assert_equal %w[none], verifier.policies.map(&:mode)
      assert_equal "verifier", verifier.labels["lemans.phase"]
      assert_predicate verifier, :stopped
      assert_predicate env, :stopped

      patch = env.commands.grep(/write-tree|diff --binary/)

      refute_empty patch
      assert(patch.all? { it.include?("GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C") })
      assert(patch.all? { it.include?("--git-dir=/var/lib/lemans/git --work-tree=") })

      run_dir = Pathname(dir).join("glm-5.2", result.id)

      assert_equal "the suite ran", run_dir.join("verifier.log").read
      assert_equal "ran", run_dir.join("checks.txt").read
    end
  end

  def test_host_latency_is_measured_once_outside_agent_phases
    with_multistep_task do |task|
      task.config.agent.placement = "host"
      agent = Lemans::Agents.build("miniswen", profile: task.config.agent)
      env = sandbox
      trial = Lemans::Trial.new(task, agent:, environment: env)
      times = [ 0, 0.003, 1, 1.100, 2, 2.001, 3, 3.004, 4, 4.002 ]
      clock = lambda do
        assert_equal :environment_setup, trial.result.phases.last.name
        assert_predicate trial.result.phases.last, :finished?
        times.shift
      end
      response = Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:completed), usage: Lemans::Result::Usage.zero)
      trial.stub(:monotonic, clock) { agent.stub(:run, response) { trial.run } }

      assert_equal :completed, trial.result.status, trial.result.detail
      assert_equal 5, env.commands.count("true")
      assert_equal 2, trial.result.steps.size
      assert_in_delta 3.0, trial.result.as_json.fetch(:executor_latency_ms)
    end
  end

  def test_a_task_may_open_named_hosts_to_its_verifier
    task = load_task
    task.verifier.environment.network = Lemans::Config::NetworkPolicy.new("allowlist", [ "rubygems.org" ])
    env = sandbox
    Lemans::Trial.new(task, agent: "oracle", environment: env).run

    assert_equal [ "rubygems.org" ], env.fresh_sandboxes.fetch(0).policies.last.hosts
  end

  def test_the_credit_lands_on_the_result_next_to_the_reward
    env = TestEnvironment.new(on_command: lambda { |files|
      files["/logs/verifier/reward.txt"] = "1"
      files["/logs/verifier/checks.json"] = JSON.generate(
        checks: { "T#test_extra" => "fail (allowed)", "T#test_bonus" => "pass" },
        grading: { base_credit: 0.6, points: { "T#test_extra" => 1, "T#test_bonus" => 1 } }
      )
    })
    result = build_trial(env).run

    assert_in_delta 1.0, result.reward
    assert_in_delta 0.8, result.credit
    assert_nil result.features
  end

  def test_the_features_annotated_in_the_tests_land_on_the_result
    with_task_dir("featured") do |dir|
      dir.join("verification_test.rb").write(<<~RUBY)
        class T < Minitest::Test
          # @feature webhooks
          def test_extra = allow_failure { assert false }

          # @feature webhooks
          def test_more = assert(true)

          # @feature archspec
          def test_bonus = assert(true)

          # @feature unreported
          def test_skipped_by_the_run = assert(true)
        end
      RUBY
      env = TestEnvironment.new(on_command: lambda { |files|
        files["/logs/verifier/reward.txt"] = "1"
        files["/logs/verifier/checks.json"] = JSON.generate(
          checks: { "T#test_extra" => "fail (allowed)", "T#test_more" => "pass", "T#test_bonus" => "pass" }
        )
      })
      task = Lemans::TaskDefinition.load_from_directory(load_config, dir)
      result = Lemans::Trial.new(task, agent: "nop", environment: env).run

      assert_equal({ "archspec" => true, "webhooks" => false }, result.features)
    end
  end

  def test_a_graded_test_that_never_reports_scores_zero
    with_task_dir("unreported") do |dir|
      dir.join("verification_test.rb").write("class T < Minitest::Test\n  def test_a = assert(true)\nend\n")
      task = Lemans::TaskDefinition.load_from_directory(load_config, dir)
      result = Lemans::Trial.new(task, agent: "nop", environment: TestEnvironment.new).run

      assert_in_delta 0.0, result.reward
    end
  end

  def test_a_nop_trial_is_scored_zero_rather_than_invalid
    task = load_task
    task.config.agent.models = []
    [ nil, "executor" ].each do |placement|
      task.config.agent.placement = placement
      result = Lemans::Trial.new(task, agent: "nop", environment: sandbox(reward: "0")).run

      assert_in_delta 0.0, result.reward
      assert_predicate result, :scored?
      assert_equal placement || "host", result.placement
      assert_equal result.placement == "host", result.as_json.key?(:executor_latency_ms)
    end
  end

  def test_a_sandbox_that_never_started_is_an_environment_error
    env = sandbox
    env.define_singleton_method(:start) { raise Lemans::InfrastructureError, "the daemon is down" }
    result = build_trial(env).run

    assert_equal :environment_error, result.status
    assert_predicate result, :invalid?
    assert_nil result.reward
  end

  def test_a_solution_that_fails_is_an_agent_error_and_the_sandbox_still_stops
    broken = sandbox(refuses: /solve\.sh/)
    result = build_trial(broken).run

    assert_equal :agent_error, result.status
    assert_predicate broken, :stopped
  end

  def test_an_agent_killed_mid_run_still_leaves_its_patch
    store = TestStore.new
    env = sandbox(fails: /solve\.sh/)
    result = Lemans::Trial.new(load_task, agent: "oracle", environment: env, store:).run

    assert_equal :agent_error, result.status
    assert_includes store.files.keys, "agent.patch"
  end

  def test_a_run_that_outspends_its_price_list_still_leaves_its_patch
    agent = Lemans::Agents::Nop.new(profile: load_config.agent)
    agent.define_singleton_method(:run) do |_task, _environment, **|
      raise Miniswen::AccountingError, "no published price"
    end

    store = TestStore.new
    result = Lemans::Trial.new(load_task, agent:, environment: sandbox, store:).run

    assert_equal :accounting_error, result.status
    assert_includes store.files.keys, "agent.patch"
  end

  def test_a_sandbox_that_dies_while_verifying_is_a_verifier_error
    result = build_trial(sandbox(fails: /test\.sh/)).run

    assert_equal :verifier_error, result.status
    assert_predicate result, :invalid?
  end

  def test_patch_transfer_failures
    store = TestStore.new
    env = sandbox(refuses: /diff --binary/)
    result = build_trial(env, store:).run

    assert_equal :environment_error, result.status
    assert_nil result.reward
    assert_predicate env, :stopped
    assert_empty env.fresh_sandboxes

    env = sandbox(refuses: /apply --binary --whitespace=nowarn .*agent\.patch/)
    result = build_trial(env, store:).run

    assert_equal :verifier_error, result.status
    assert_nil result.reward
    assert_includes store.files.keys, "agent.patch"
    assert_predicate env.fresh_sandboxes.fetch(0), :stopped
    assert_empty env.fresh_sandboxes.first.uploads.map(&:last).grep(%r{\A/tests/})
  end

  def test_a_harness_bug_is_recorded_as_a_crash_not_lost
    env = sandbox
    env.define_singleton_method(:start) { raise "the harness tripped over itself" }
    result = build_trial(env).run

    assert_equal :harness_crash, result.status
    assert_match(/RuntimeError: the harness tripped/, result.detail)
  end

  def test_an_unknown_agent_is_the_authors_bug_not_an_outcome
    assert_raises(Lemans::ConfigError) { build_trial(sandbox, agent: "gpt-2") }
  end

  def test_a_multistep_trial_verifies_each_step_and_compiles_the_result
    with_multistep_task do |task|
      store = TestStore.new
      env = TestEnvironment.new(on_command: lambda { |files, command|
        next unless command.include?("export RUBYOPT=")

        files["/logs/verifier/checks.txt"] = files.fetch("/tmp/previous-release", "first gate")
        files["/tmp/previous-release"] = "saved release"
      })
      result = Lemans::Trial.new(task, agent: "oracle", environment: env, store:).run

      assert_equal :completed, result.status
      assert_in_delta 1.0, result.reward
      assert_equal 2, result.steps.size
      assert_equal %i[completed completed], result.steps.map { it.outcome.status }
      assert_equal 0, result.usage.steps
      assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)

      assert_equal %w[allowlist], env.policies.map(&:mode)
      assert_equal 1, env.fresh_sandboxes.size
      verifier = env.fresh_sandboxes.first
      assert_equal %w[none], verifier.policies.map(&:mode)
      assert_predicate verifier, :stopped
      assert_equal [ store.files.fetch("agent.1.patch"), store.files.fetch("agent.2.patch") ], verifier.submitted_patches

      # Indexed artifacts per step, unindexed compilations at the end.
      assert_includes store.files.keys, "agent.1.patch"
      assert_includes store.files.keys, "agent.2.patch"
      assert_includes store.files.keys, "agent.patch"
      assert_includes store.files.keys, "verifier.1.log"
      assert_includes store.files.keys, "verifier.log"
      assert_equal "first gate", store.files.fetch("checks.1.txt")
      assert_equal "saved release", store.files.fetch("checks.txt")
      refute env.files.key?("/tmp/previous-release")

      # Step 1's indexed tests shipped under the unindexed remote name.
      assert_includes verifier.uploads.map(&:last), "/tests/verification_test.rb"

      assert_empty env.uploads.map(&:last).grep(%r{\A/tests/})
      refute env.commands.any? { it.include?("checkout-index") }
    end
  end

  def test_a_step_without_a_gate
    with_multistep_task do |task|
      task.dir.join("verification_test.1.rb").delete
      store = TestStore.new
      env = sandbox
      result = Lemans::Trial.new(task, agent: "oracle", environment: env, store:).run

      assert_in_delta 1.0, result.reward
      assert_equal %i[environment_setup agent.1 agent.2 verifier], result.phases.map(&:name)
      assert_equal 1, env.fresh_sandboxes.size
      assert_equal [ store.files.fetch("agent.1.patch"), store.files.fetch("agent.2.patch") ], env.fresh_sandboxes.first.submitted_patches
    end
  end

  def test_a_zero_intermediate_verification_gates_the_trial
    with_multistep_task do |task|
      store = TestStore.new
      env = sandbox(reward: "0")
      result = Lemans::Trial.new(task, agent: "oracle", environment: env, store:).run

      assert_in_delta 0.0, result.reward
      assert_predicate result, :scored?
      assert_equal :completed, result.status
      # Step 2 never ran: the gate saved its budget.
      assert_equal %i[environment_setup agent.1 verifier.1], result.phases.map(&:name)
      assert_equal 1, result.steps.size
      assert_includes store.files.keys, "agent.1.patch"
      assert_nil store.files["agent.patch"]
      assert_predicate env, :stopped
      assert_predicate env.fresh_sandboxes.fetch(0), :stopped
    end
  end

  def test_an_error_response_saves_the_evidence_and_fails_the_trial
    trajectory = Struct.new(:session_id) do
      def to_atif = { steps: [] }
    end.new
    agent = Lemans::Agents::Nop.new(profile: load_config.agent)
    agent.define_singleton_method(:run) do |_task, _environment, **|
      Lemans::Agent::Response.new(error: "the model went away", trajectory:, raw_result: '{"status":"error"}',
                                  artifacts: { "session.jsonl" => "{}\n" })
    end

    store = TestStore.new
    result = Lemans::Trial.new(load_task, agent:, environment: sandbox, store:).run

    assert_equal :agent_error, result.status
    assert_equal "the model went away", result.detail
    assert_equal result.id, trajectory.session_id
    assert_includes store.files.keys, "trajectory.json"
    assert_includes store.files.keys, "agent.patch"
    assert_equal '{"status":"error"}', store.files["agent.result.json"]
    assert_equal "{}\n", store.files["session.jsonl"]
    # A failed agent phase grades nothing.
    assert_nil store.files["verifier.log"]
  end

  def test_restart_placement_preserves_the_bench_profile
    task = load_task
    task.config.agent.placement = "executor"
    source = Lemans::Result.from_task(task, model: task.config.models.first, agent: "miniswen")
    source.placement = "host"

    trial = Lemans::Trial.new(task, restart_from: source, environment: sandbox)

    assert_equal "host", trial.result.placement
    assert_equal "executor", task.config.agent.placement
  end

  def test_a_restart_replays_the_settled_steps_and_continues
    with_multistep_task do |task|
      Dir.mktmpdir do |dir|
        store = Lemans::Stores::FS.new(dir)
        source = Lemans::Result.from_task(task, model: task.config.models.first, agent: "oracle")
        %i[environment_setup agent.1 verifier.1 agent.2].each do |phase|
          source.phase_started(phase)
          source.phase_finished(phase)
        end
        source.step_completed!(:completed, Lemans::Result::Usage.zero, duration: 1.0)
        source.failed!(:agent_error, "the provider went away")
        store.save(source)
        { "agent.1.patch" => "step one\n", "checks.1.txt" => "ran", "agent.2.patch" => "lost\n",
          "trajectory.2.json" => "{}" }.each { |path, contents| store.save_artifact(source, contents, path:) }

        env = sandbox
        result = Lemans::Trial.new(task, agent: "oracle", environment: env, store:, restart_from: source).run

        assert_equal :completed, result.status
        assert_in_delta 1.0, result.reward
        assert_equal Lemans::Result::Restart.new(trial: source.id, step: 2), result.restarted_from
        assert_equal 2, result.steps.size
        assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)
        assert_equal result.phases.map(&:started_at).sort, result.phases.map(&:started_at)

        # Step 1's patch went into the fresh tree before the agent took over at step 2.
        replay = env.commands.index { it.include?("apply --binary --whitespace=nowarn /var/lib/lemans/git/agent.patch") }
        oracle = env.commands.rindex { it.include?("apply --binary") }

        assert_operator replay, :<, oracle
        assert_equal [ "/var/lib/lemans/git/agent.patch" ], env.uploads.map(&:last).grep(/agent\.patch/)

        # The settled step's evidence came along; the failed step's did not.
        artifacts = store.artifacts(result)

        assert_equal "step one\n", store.read_artifact(result, "agent.1.patch")
        assert_includes artifacts, "checks.1.txt"
        assert_includes artifacts, "agent.patch"
        assert_includes artifacts, "verifier.log"
        refute_includes artifacts, "trajectory.2.json"
        refute_equal "lost\n", store.read_artifact(result, "agent.2.patch")
      end
    end
  end

  def source_run(task, store, phases:, outcome: [ :agent_error, "the provider went away" ], steps: 0, reward: nil, artifacts: {})
    source = Lemans::Result.from_task(task, model: task.config.models.first, agent: "oracle")
    t0 = Time.now.utc - 3600
    phases.each do |name, from, to|
      source.phase_started(name, t0 + from)
      source.phase_finished(name, t0 + to)
    end
    steps.times { source.step_completed!(:completed, Lemans::Result::Usage.zero, duration: 1.0) }
    outcome.first == :completed ? source.graded!(reward) : source.failed!(*outcome)
    store.save(source)
    artifacts.each { |path, contents| store.save_artifact(source, contents, path:) }
    source
  end

  def recording_agent
    agent = Lemans::Agents::Nop.new(profile: load_config.agent)
    agent.define_singleton_method(:histories) { @histories ||= [] }
    agent.define_singleton_method(:run) do |_task, _environment, history: nil|
      histories << history
      Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:completed), usage: Lemans::Result::Usage.zero)
    end
    agent
  end

  def test_a_recovery_continues_the_failed_step_from_its_history
    with_multistep_task do |task|
      Dir.mktmpdir do |dir|
        store = Lemans::Stores::FS.new(dir)
        source = source_run(task, store, steps: 1,
                                         phases: [ [ :environment_setup, 0, 10 ], [ :"agent.1", 10, 100 ], [ :"verifier.1", 100, 110 ], [ :"agent.2", 110, 170 ] ],
                                         artifacts: { "agent.1.patch" => "step one\n", "agent.2.patch" => "half of two\n",
                                                      "agent.result.2.json" => '{"messages":[]}' })
        agent = recording_agent
        env = sandbox
        result = Lemans::Trial.new(task, agent:, environment: env, store:, restart_from: source, restart_mode: :recover).run

        assert_equal :completed, result.status
        assert_equal Lemans::Result::Restart.new(trial: source.id, step: 2, mode: "recover"), result.restarted_from
        assert_equal [ '{"messages":[]}' ], agent.histories

        # Step one is settled under the savepoint; the partial step lands on top, uncommitted.
        applies = env.commands.each_index.select { env.commands[it].include?("apply --binary --whitespace=nowarn /var/lib/lemans/git/agent.patch") }
        savepoint = env.commands.each_index.select { env.commands[it].include?("write-tree") }[1]

        assert_equal 2, applies.size
        assert_operator applies.first, :<, savepoint
        assert_operator savepoint, :<, applies.last
        refute(env.commands.any? { it.include?("checkout-index") })

        # The recovered agent phase reaches back over the 60s the source spent.
        assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)
        assert_operator result.phases[3].duration, :>=, 60.0
        assert_equal result.phases.map(&:started_at).sort, result.phases.map(&:started_at)
        assert_in_delta 0.0, result.phases[3].started_at - result.phases[2].finished_at, 0.001
      end
    end
  end

  def test_a_single_step_recovery
    task = load_task
    Dir.mktmpdir do |dir|
      store = Lemans::Stores::FS.new(dir)
      source = source_run(task, store, phases: [ [ :environment_setup, 0, 10 ], [ :agent, 10, 100 ] ],
                                       artifacts: { "agent.patch" => "half done\n", "agent.result.json" => '{"messages":[]}' })
      agent = recording_agent
      env = sandbox
      result = Lemans::Trial.new(task, agent:, environment: env, store:, restart_from: source, restart_mode: :recover).run
      replay = env.commands.index { it.include?("apply --binary") && it.include?("agent.patch") }
      savepoint = env.commands.each_index.select { env.commands[it].include?("write-tree") }[1]

      assert_equal :completed, result.status
      assert_equal Lemans::Result::Restart.new(trial: source.id, step: 1, mode: "recover"), result.restarted_from
      assert_equal [ '{"messages":[]}' ], agent.histories

      assert_operator savepoint, :<, replay

      assert_equal %i[environment_setup agent verifier], result.phases.map(&:name)
      assert_operator result.phases[1].duration, :>=, 90.0
    end
  end

  def test_a_reverification_grades_the_gate_again_and_goes_on
    with_multistep_task do |task|
      Dir.mktmpdir do |dir|
        store = Lemans::Stores::FS.new(dir)
        source = source_run(task, store, steps: 1, outcome: [ :completed ], reward: 0.0,
                                         phases: [ [ :environment_setup, 0, 10 ], [ :"agent.1", 10, 100 ], [ :"verifier.1", 100, 110 ] ],
                                         artifacts: { "agent.1.patch" => "step one\n", "trajectory.1.json" => "{}", "checks.1.txt" => "old" })
        agent = recording_agent
        env = sandbox
        result = Lemans::Trial.new(task, agent:, environment: env, store:, restart_from: source, restart_mode: :reverify).run

        assert_in_delta 1.0, result.reward
        assert_equal 2, result.steps.size
        # Step one's agent did not run again; step two's did, from scratch.
        assert_equal [ nil ], agent.histories
        assert_equal 1, env.fresh_sandboxes.size
        assert_equal [ "step one\n", store.read_artifact(result, "agent.2.patch") ], env.fresh_sandboxes.first.submitted_patches
        assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)

        # The agent's evidence came along; the grading's was produced anew.
        assert_equal "{}", store.read_artifact(result, "trajectory.1.json")
        assert_equal "ran", store.read_artifact(result, "checks.1.txt")
        assert_equal "step one\n", store.read_artifact(result, "agent.1.patch")
      end
    end
  end

  def test_a_reverification_of_a_single_step_runs_no_agent
    Dir.mktmpdir do |dir|
      store = Lemans::Stores::FS.new(dir)
      task = load_task
      source = source_run(task, store, outcome: [ :completed ], reward: 0.0,
                                       phases: [ [ :environment_setup, 0, 10 ], [ :agent, 10, 100 ], [ :verifier, 100, 110 ] ],
                                       artifacts: { "agent.patch" => "the fix\n", "trajectory.json" => "{}" })
      env = sandbox
      source.placement = "host"
      source.executor_latency = 0.125
      result = Lemans::Agents.stub(:build, ->(*) { flunk "final reverification constructed an agent" }) do
        Lemans::Trial.new(task, environment: env, store:, restart_from: source, restart_mode: :reverify).run
      end

      assert_in_delta 1.0, result.reward
      assert_predicate env, :stopped
      assert_empty env.fresh_sandboxes
      assert_equal "host", result.placement
      assert_in_delta 0.125, result.executor_latency
      assert_equal [ "the fix\n" ], env.submitted_patches
      assert_equal %i[environment_setup agent verifier], result.phases.map(&:name)
      assert_equal "{}", store.read_artifact(result, "trajectory.json")
    end
  end

  def test_reverification_rebuilds_state_at_the_original_gate
    with_task_dir("migration") do |dir|
      dir.join("instruction.md").write("---\nmultistep: true\n---\nMigrate.\n---\nPrepare.\n---\nCopy.\n---\nRetire.\n")
      dir.join("verification_test.2.rb").write("copy checks\n")
      task = Lemans::TaskDefinition.load_from_directory(load_config, dir)
      store = Lemans::Stores::FS.new(dir.join("runs"))
      phases = %i[environment_setup agent.1 agent.2 verifier.2 agent.3 verifier]
      source = source_run(task, store, steps: 3, outcome: [ :completed ], reward: 0.0,
                          phases: phases.map.with_index { |name, i| [ name, i, i + 1 ] },
                          artifacts: { "agent.1.patch" => "prepare", "agent.2.patch" => "copy", "agent.3.patch" => "retire",
                                       "checks.2.txt" => "original gate evidence" })
      submissions = []
      env = TestEnvironment.new(on_command: lambda { |files, command|
        next unless command.include?("export RUBYOPT=")

        submissions << env.submitted_patches.dup
        case env.submitted_patches.last
        when "copy"
          files["/tmp/state.dump"] = "migrated records"
          files["/logs/verifier/checks.txt"] = "replayed gate evidence"
        when "retire"
          files["/logs/verifier/checks.txt"] = files.fetch("/tmp/state.dump")
        end
      })
      result = Lemans::Trial.new(task, environment: env, store:, restart_from: source, restart_mode: :reverify).run

      assert_equal :completed, result.status
      assert_in_delta 1.0, result.reward
      assert_equal [ %w[prepare copy], %w[prepare copy retire] ], submissions
      assert_empty env.fresh_sandboxes
      assert_predicate env, :stopped
      assert_equal phases, result.phases.map(&:name)
      assert_equal source.usage, result.usage
      assert_equal "original gate evidence", store.read_artifact(result, "checks.2.txt")
      assert_equal "migrated records", store.read_artifact(result, "checks.txt")

      broken = sandbox(reward: "0")
      failed = Lemans::Trial.new(task, environment: broken, store:, restart_from: source, restart_mode: :reverify).run

      assert_equal :verifier_error, failed.status
      assert_includes failed.detail, "rebuild verifier state at step 2"
      assert_nil failed.reward
      assert_equal %w[prepare copy], broken.submitted_patches
      assert_predicate broken, :stopped
      assert_equal "the suite ran", store.read_artifact(failed, "replay/step-2/verifier.log")
    end
  end
end
