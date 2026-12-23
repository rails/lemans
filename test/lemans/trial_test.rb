# frozen_string_literal: true

require "test_helper"
require "json"

class TrialTest < Minitest::Test
  include BenchFixture

  def build_trial(task = load_task, agent: "oracle") = Lemans::Trial.new(task, agent:)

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
    assert_equal 3600, build_trial.send(:sandbox_ttl)

    with_multistep_task do |task|
      assert_equal 6600, build_trial(task).send(:sandbox_ttl)

      task.config.environment.sandbox_ttl = 300

      assert_equal 300, build_trial(task).send(:sandbox_ttl)
    end
  end

  def test_an_oracle_trial_scores_full_marks_and_stores_the_evidence
    Dir.mktmpdir do |dir|
      filter = Lemans::SecretsFilter.new([ "diff " ], min_length: 1)
      store = Lemans::Stores::FS.new(dir, filterer: filter)
      env = sandbox
      result = run_trial(environment: env, store:)

      assert_equal :completed, result.status
      assert_predicate result, :scored?
      assert_in_delta 1.0, result.reward
      assert_in_delta 0.0, result.usage.estimated_cost_usd
      assert_equal "oracle", result.agent
      assert_operator result.duration, :>=, 0
      assert_equal %i[environment_setup agent verifier], result.phases.map(&:name)

      verifier = env.fresh_sandboxes.fetch(0)
      submission = verifier.submitted_patches.fetch(0)
      assert_match(/\Adiff /, submission)
      assert_equal filter.filter(submission), store.read_artifact(result, "agent.patch")
      assert_equal %w[allowlist], env.policies.map(&:mode)
      assert_equal({ "LEMANS_AGENT" => "oracle" }, env.env)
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

  def test_a_task_may_open_named_hosts_to_its_verifier
    task = load_task
    task.verifier.environment.network = Lemans::Config::NetworkPolicy.new("allowlist", [ "rubygems.org" ])
    env = sandbox
    run_trial(task, agent: "oracle", environment: env)

    assert_equal [ "rubygems.org" ], env.fresh_sandboxes.fetch(0).policies.last.hosts
  end

  def test_agent_setup_in_a_multistep_trial
    with_multistep_task do |task|
      task.setup.commands << "prepare project"
      task.config.agent.setup.files << [ task.dir.join("instruction.md"), "config" ]
      task.config.agent.setup.commands << "configure"
      agent = Lemans::Agents::Oracle.new(profile: task.config.agent)
      agent.define_singleton_method(:install) { |_, environment| environment.exec!("install") }
      agent.define_singleton_method(:env) { { "AGENT_CONFIG" => "/custom" } }
      sandbox = stateful_sandbox
      observed = []
      sandbox.define_singleton_method(:exec) do |command, **options|
        observed << policies.size if command == "configure"
        result = super(command, **options)
        command.include?("write-tree") ? result(0, "a" * 40) : result
      end

      result = run_trial(task, agent:, environment: sandbox, store: TestStore.new)

      assert_equal :completed, result.status
      env = { "LEMANS_AGENT" => "oracle", "AGENT_CONFIG" => "/custom" }
      assert_equal env, sandbox.env
      assert_equal [ 0 ], observed
      assert_equal env, sandbox.command_envs.fetch(sandbox.commands.index("configure"))
      assert_equal env, sandbox.command_envs.fetch(sandbox.commands.index("prepare project"))
      assert_equal env, sandbox.command_envs.fetch(sandbox.commands.index("install"))
      assert_equal [ env, env ], sandbox.commands.zip(sandbox.command_envs).filter_map { |command, vars| vars if command.include?("/solution/") }
      assert_equal [ "prepare project", "rm -rf /lemans", "install", "configure", "rm -rf /lemans" ],
                   sandbox.commands.grep(/^(prepare project|install|configure|rm -rf \/lemans)$/)
      assert_includes sandbox.uploads.map(&:last), "/lemans/setup/config"
      verifier = sandbox.fresh_sandboxes.fetch(0)
      assert_includes verifier.commands, "prepare project"
      assert_equal({ "LEMANS_AGENT" => "oracle" }, verifier.env)
      assert_equal verifier.env, verifier.command_envs.fetch(verifier.commands.index("prepare project"))
      refute verifier.command_envs.any? { it.key?("AGENT_CONFIG") }
      refute_includes verifier.commands, "configure"
      refute_includes verifier.uploads.map(&:last), "/lemans/setup/config"
    end
  end

  def test_agent_setup_cannot_change_the_project
    task = load_task
    task.config.agent.setup.commands << "touch AGENTS.md"
    env = sandbox
    error = assert_raises(Lemans::ConfigError) { run_trial(task, environment: env) }

    assert_includes error.message, "top-level setup"
    assert_empty env.policies
    assert_predicate env, :stopped
  end

  def test_the_fractional_reward_lands_on_the_result
    env = TestEnvironment.new(on_command: lambda { |files|
      files["/logs/verifier/reward.txt"] = "1"
      files["/logs/verifier/checks.json"] = JSON.generate(
        checks: { "T#test_extra" => "fail (allowed)", "T#test_bonus" => "pass" },
        grading: { base_reward: 0.6, points: { "T#test_extra" => 1, "T#test_bonus" => 1 } }
      )
    })
    result = run_trial(environment: env)

    assert_in_delta 0.8, result.reward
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
      result = run_trial(task, agent: "nop", environment: env)

      assert_equal({ "archspec" => true, "webhooks" => false }, result.features)
    end
  end

  def test_a_graded_test_that_never_reports_scores_zero
    with_task_dir("unreported") do |dir|
      dir.join("verification_test.rb").write("class T < Minitest::Test\n  def test_a = assert(true)\nend\n")
      task = Lemans::TaskDefinition.load_from_directory(load_config, dir)
      result = run_trial(task, agent: "nop", environment: TestEnvironment.new)

      assert_in_delta 0.0, result.reward
    end
  end

  def test_a_nop_trial_is_scored_zero_rather_than_invalid
    result = run_trial(environment: sandbox(reward: "0"), agent: "nop")

    assert_in_delta 0.0, result.reward
    assert_predicate result, :scored?
  end

  def test_a_sandbox_that_never_started_is_an_environment_error
    env = sandbox
    started = now = Time.now.utc
    env.define_singleton_method(:start) do
      now += 3
      raise Lemans::InfrastructureError, "the daemon is down"
    end
    env.define_singleton_method(:stop) { now += 2; super() }
    result = Time.stub(:now, -> { now }) { run_trial(environment: env) }

    assert_equal :environment_error, result.status
    assert_predicate result, :invalid?
    assert_nil result.reward
    assert_equal started, result.started_at
    assert_equal now, result.finished_at
    assert_in_delta 3, result.phases.first.duration
    assert_in_delta 5, result.duration
    # The agent never ran, so it is known to have spent nothing
    assert_equal Lemans::Result::Usage.zero, result.usage
  end

  def test_a_solution_that_fails_is_an_agent_error_and_the_sandbox_still_stops
    broken = sandbox(refuses: /solve\.sh/)
    result = run_trial(environment: broken)

    assert_equal :agent_error, result.status
    assert_predicate broken, :stopped
  end

  def test_an_agent_killed_mid_run_still_leaves_its_patch
    store = TestStore.new
    env = sandbox(fails: /solve\.sh/)
    result = run_trial(load_task, agent: "oracle", environment: env, store:)

    assert_equal :agent_error, result.status
    assert_includes store.files.keys, "agent.patch"
  end

  def test_a_failed_run_keeps_the_usage_its_agent_reported
    spent = Lemans::Result::Usage.new(input_tokens: 1000, output_tokens: 50, cached_tokens: 0, steps: 4,
                                      estimated_cost_usd: 1.25, billed_cost_usd: nil)
    agent = Lemans::Agents::Nop.new(profile: load_config.agent)
    response = Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:agent_error), usage: spent, error: "interrupted")
    result = agent.stub(:run, response) { run_trial(agent:, environment: sandbox) }

    assert_equal :agent_error, result.status
    assert_equal spent, result.usage
  end

  def test_an_agent_that_never_answers_leaves_its_usage_unknown
    {
      Lemans::InfrastructureError => :agent_error,
      Miniswen::AccountingError => :accounting_error,
      RuntimeError => :harness_crash
    }.each do |error, status|
      agent = Lemans::Agents::Nop.new(profile: load_config.agent)
      agent.define_singleton_method(:run) { |*, **| raise error, "gone" }
      store = TestStore.new
      result = run_trial(agent:, environment: sandbox, store:)

      assert_equal status, result.status
      assert_equal [ nil ], result.usage.to_h.values.uniq, error.name
      assert_includes store.files.keys, "agent.patch", error.name
    end
  end

  def test_a_failure_after_the_agent_answered_keeps_its_usage
    spent = Lemans::Result::Usage.zero.with(input_tokens: 100, steps: 1)
    response = Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:completed), usage: spent)

    with_multistep_task do |multistep|
      [ load_task, multistep ].each do |task|
        agent = Lemans::Agents::Nop.new(profile: load_config.agent)
        result = agent.stub(:run, response) { run_trial(task, agent:, environment: sandbox(fails: /test\.sh/)) }

        assert_equal :verifier_error, result.status
        assert_equal spent, result.usage
      end
    end
  end

  def test_a_failed_step_counts_on_top_of_the_settled_ones
    with_multistep_task do |task|
      first = Lemans::Result::Usage.zero.with(input_tokens: 100, steps: 1, estimated_cost_usd: 0.5)
      failed = first.with(input_tokens: 40, estimated_cost_usd: 0.25)
      run = lambda do |last|
        replies = [ Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:completed), usage: first), last ]
        agent = Lemans::Agents::Nop.new(profile: load_config.agent)
        agent.define_singleton_method(:run) { |*, **| replies.shift || raise(Lemans::InfrastructureError, "gone") }
        run_trial(task, agent:, environment: sandbox)
      end

      reported = run.(Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:agent_error), usage: failed, error: "interrupted"))
      assert_equal :agent_error, reported.status
      assert_equal [ first ], reported.steps.map(&:usage)
      assert_equal first + failed, reported.usage

      # A restart carries the settled step alone: the failed attempt stays with its run
      source = Lemans::Result.from_json(JSON.parse(JSON.generate(reported.as_json), symbolize_names: true))
      assert_equal first + failed, source.usage
      assert_equal first, Lemans::Result.from_task(task, model: "m", agent: "nop").restart!(source, step: 2).usage

      silent = run.(nil)
      assert_equal [ first ], silent.steps.map(&:usage)
      assert_equal [ nil ], silent.usage.to_h.values.uniq
    end
  end

  def test_a_run_that_outspends_its_price_list_still_leaves_its_patch
    agent = Lemans::Agents::Nop.new(profile: load_config.agent)
    agent.define_singleton_method(:run) do |_task, _environment, **|
      raise Miniswen::AccountingError, "no published price"
    end

    store = TestStore.new
    result = run_trial(load_task, agent:, environment: sandbox, store:)

    assert_equal :accounting_error, result.status
    assert_includes store.files.keys, "agent.patch"
  end

  def test_the_cost_limit_uses_billed_cost_and_labels_an_estimate
    task = load_task
    task.config.agent.cost_limit = 1.0
    agent = Lemans::Agents::Nop.new(profile: task.config.agent)
    run = lambda do |billed|
      usage = Lemans::Result::Usage.zero.with(estimated_cost_usd: 2.0, billed_cost_usd: billed)
      response = Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:completed), usage:)
      agent.stub(:run, response) { run_trial(task, agent:, environment: sandbox) }
    end

    assert_equal "spent $1.5000 against a $1.0000 limit", run.call(1.5).detail
    assert_equal "estimated spent $2.0000 against a $1.0000 limit", run.call(nil).detail
    assert_equal :completed, run.call(0.0).status
  end

  def test_a_sandbox_that_dies_while_verifying_is_a_verifier_error
    result = run_trial(environment: sandbox(fails: /test\.sh/))

    assert_equal :verifier_error, result.status
    assert_predicate result, :invalid?
  end

  def test_verifier_start_failure
    with_multistep_task do |task|
      agent = sandbox
      verifier = sandbox
      verifier.define_singleton_method(:start) { raise Lemans::InfrastructureError, "the daemon is down" }
      environments = [ agent, verifier ]
      result = Lemans::Environments.stub(:build, ->(*) { environments.shift }) { build_trial(task).run }

      assert_equal :verifier_error, result.status
      assert_equal "the daemon is down", result.detail
      assert_equal :"verifier.1", result.phases.last.name
      assert_predicate agent, :stopped
      assert_predicate verifier, :stopped
    end
  end

  def test_patch_transfer_failures
    store = TestStore.new
    env = sandbox(refuses: /diff --binary/)
    result = run_trial(environment: env, store:)

    assert_equal :environment_error, result.status
    assert_nil result.reward
    assert_predicate env, :stopped
    assert_empty env.fresh_sandboxes

    env = sandbox(refuses: /apply --binary --whitespace=nowarn .*agent\.patch/)
    result = run_trial(environment: env, store:)

    assert_equal :verifier_error, result.status
    assert_nil result.reward
    assert_includes store.files.keys, "agent.patch"
    assert_nil store.files["checks.txt"]
    assert_predicate env.fresh_sandboxes.fetch(0), :stopped
    assert_empty env.fresh_sandboxes.first.uploads.map(&:last).grep(%r{\A/tests/})
  end

  def test_a_harness_bug_is_recorded_as_a_crash_not_lost
    env = sandbox
    env.define_singleton_method(:start) { raise "the harness tripped over itself" }
    result = run_trial(environment: env)

    assert_equal :harness_crash, result.status
    assert_match(/RuntimeError: the harness tripped/, result.detail)
  end

  def test_an_unknown_agent_is_the_authors_bug_not_an_outcome
    assert_raises(Lemans::ConfigError) { build_trial(agent: "gpt-2") }
  end

  # Each gate finds what the previous one left in the sandbox, outside the workdir.
  def stateful_sandbox
    TestEnvironment.new(on_command: lambda { |files, command|
      next unless command.include?("export RUBYOPT=")

      yield if block_given?
      files["/logs/verifier/checks.txt"] = files.fetch("/tmp/previous-release", "first gate")
      files["/tmp/previous-release"] = "saved release"
    })
  end

  def test_a_multistep_trial_verifies_each_step_and_compiles_the_result
    with_multistep_task do |task|
      task.dir.join("verification_test.rb").write("final checks\n")
      task.setup.commands = [ "prepare_task" ]
      task.verifier.restore_paths = %w[test bin/rails]
      store = TestStore.new
      env = stateful_sandbox
      result = run_trial(task, agent: "oracle", environment: env, store:)

      assert_equal :completed, result.status
      assert_in_delta 1.0, result.reward
      assert_equal 2, result.steps.size
      assert_equal %i[completed completed], result.steps.map { it.outcome.status }
      assert_equal 0, result.usage.steps
      assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)

      assert_equal %w[allowlist], env.policies.map(&:mode)
      assert_equal 1, env.fresh_sandboxes.size
      verifier = env.fresh_sandboxes.first
      assert_equal 1, env.commands.count("prepare_task")
      assert_equal 1, verifier.commands.count("prepare_task")
      assert_equal %w[none], verifier.policies.map(&:mode)
      assert_predicate verifier, :stopped
      assert_equal [ store.files.fetch("agent.1.patch"), store.files.fetch("agent.2.patch") ], verifier.submitted_patches
      assert_equal 1, verifier.commands.grep(/checkout-index/).size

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
      tests = verifier.uploads.filter_map { |local, remote| File.basename(local) if remote == "/tests/verification_test.rb" }
      assert_equal %w[verification_test.1.rb verification_test.rb], tests

      assert_empty env.uploads.map(&:last).grep(%r{\A/tests/})
      refute env.commands.any? { it.include?("checkout-index") }
    end
  end

  def test_a_step_without_a_gate
    with_multistep_task do |task|
      task.dir.join("verification_test.1.rb").delete
      store = TestStore.new
      env = sandbox
      result = run_trial(task, agent: "oracle", environment: env, store:)

      assert_in_delta 1.0, result.reward
      assert_equal %i[environment_setup agent.1 agent.2 verifier], result.phases.map(&:name)
      assert_equal 1, env.fresh_sandboxes.size
      verifier = env.fresh_sandboxes.first
      assert_equal [ store.files.fetch("agent.1.patch"), store.files.fetch("agent.2.patch") ], verifier.submitted_patches
      assert_operator verifier.commands.rindex { it.include?("apply --binary") }, :<, verifier.commands.index("rm -rf /tests && mkdir -p /tests")
    end
  end

  def test_a_zero_intermediate_verification_gates_the_trial
    with_multistep_task do |task|
      store = TestStore.new
      env = sandbox(reward: "0")
      result = run_trial(task, agent: "oracle", environment: env, store:)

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
      Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:environment_error), usage: Lemans::Result::Usage.zero,
                                  error: "executor disconnected", trajectory:, raw_result: '{"status":"error"}',
                                  artifacts: { "session.jsonl" => "{}\n" })
    end

    store = TestStore.new
    result = run_trial(load_task, agent:, environment: sandbox, store:)

    assert_equal :environment_error, result.status
    assert_equal "executor disconnected", result.detail
    assert_equal result.id, trajectory.session_id
    assert_includes store.files.keys, "trajectory.json"
    assert_includes store.files.keys, "agent.patch"
    assert_equal '{"status":"error"}', store.files["agent.result.json"]
    assert_equal "{}\n", store.files["session.jsonl"]
    # A failed agent phase grades nothing.
    assert_nil store.files["verifier.log"]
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
        { "agent.1.patch" => "step one\n", "trajectory.1.json" => "{}", "checks.1.txt" => "old", "agent.2.patch" => "lost\n",
          "trajectory.2.json" => "{}" }.each { |path, contents| store.save_artifact(source, contents, path:) }

        env = stateful_sandbox
        result = run_trial(task, agent: "oracle", environment: env, store:, restart_from: source)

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

        # Step 1's gate ran again, so the last one found the state it needs.
        verifier = env.fresh_sandboxes.fetch(0)
        assert_equal [ "step one\n", store.read_artifact(result, "agent.2.patch") ], verifier.submitted_patches
        assert_equal "old", store.read_artifact(result, "checks.1.txt")
        assert_equal source.phases.first(3).map(&:as_json), result.phases.first(3).map(&:as_json)
        assert_empty store.artifacts(result).grep(%r{\Areplay/})
        assert_equal "saved release", store.read_artifact(result, "checks.txt")

        # The settled step's evidence came along; the failed step's did not.
        artifacts = store.artifacts(result)

        assert_equal "step one\n", store.read_artifact(result, "agent.1.patch")
        assert_includes artifacts, "trajectory.1.json"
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
    steps.times do |index|
      phase = source.phases.find { it.name == :"agent.#{index + 1}" }
      source.step_completed!(:completed, Lemans::Result::Usage.zero.with(steps: 1), duration: phase.duration)
    end
    outcome.first == :completed ? source.graded!(reward) : source.failed!(*outcome)
    store.save(source)
    artifacts.each { |path, contents| store.save_artifact(source, contents, path:) }
    source
  end

  def recording_agent(&on_run)
    agent = Lemans::Agents::Nop.new(profile: load_config.agent)
    agent.define_singleton_method(:histories) { @histories ||= [] }
    agent.define_singleton_method(:run) do |_task, _environment, history: nil, &save_log|
      on_run&.call
      save_log&.call(StringIO.new("new CLI invocation"))
      histories << history
      Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:completed), usage: Lemans::Result::Usage.zero, raw_result: '{"status":"submitted"}')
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
        started = now = Time.now.utc
        agent = recording_agent { now += 7 }
        agent.define_singleton_method(:install) { |*| now += 300 }
        env = stateful_sandbox { now += 3 }
        env.define_singleton_method(:stop) { now += 2; super() }
        result = Time.stub(:now, -> { now }) do
          run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode: :recover)
        end

        assert_equal :completed, result.status
        assert_equal Lemans::Result::Restart.new(trial: source.id, step: 2, mode: "recover"), result.restarted_from
        assert_equal [ '{"messages":[]}' ], agent.histories

        # Step one's gate ran again, without the partial work of step two.
        verifier = env.fresh_sandboxes.fetch(0)
        assert_equal [ "step one\n", store.read_artifact(result, "agent.2.patch") ], verifier.submitted_patches
        assert_equal "saved release", store.read_artifact(result, "checks.txt")

        # Step one is settled under the savepoint; the partial step lands on top, uncommitted.
        applies = env.commands.each_index.select { env.commands[it].include?("apply --binary --whitespace=nowarn /var/lib/lemans/git/agent.patch") }
        savepoint = env.commands.each_index.select { env.commands[it].include?("write-tree") }[1]

        assert_equal 2, applies.size
        assert_equal [ "step one\n", "half of two\n" ], env.submitted_patches
        assert_operator applies.first, :<, savepoint
        assert_operator savepoint, :<, applies.last
        refute(env.commands.any? { it.include?("checkout-index") })

        # The recovered agent phase reaches back over the 60s the source spent, up to the gate.
        assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)
        assert_equal [ 10, 90, 10, 67, 3 ], result.phases.map(&:duration)
        assert_equal source.phases.first(3).map(&:as_json), result.phases.first(3).map(&:as_json)
        assert_equal started + 243, result.phases[3].started_at
        assert_equal started + 310, result.phases[3].finished_at
        assert_in_delta 67, result.steps.last.duration
        assert_in_delta 315, result.duration
        assert_equal started, result.started_at
        assert_equal now, result.finished_at

        store.save(result)
        recovered = store.fetch.find { it.id == result.id }
        reverified = Time.stub(:now, -> { now }) do
          run_trial(task, environment: stateful_sandbox { now += 5 }, store:, restart_from: recovered, restart_mode: :reverify)
        end

        assert_equal :completed, reverified.status
        assert_equal [ 10, 90, 10, 67, 5 ], reverified.phases.map(&:duration)
        assert_equal recovered.phases.first(4).map(&:as_json), reverified.phases.first(4).map(&:as_json)
        assert_in_delta 10, reverified.duration
        assert_equal [ 10, 90, 10, 67, 3 ], recovered.phases.map(&:duration)
      end
    end
  end

  def test_recovery_after_an_ungated_step
    with_task_dir("multi") do |dir|
      dir.join("instruction.md").write("---\nmultistep: true\n---\nBuild.\n---\nOne.\n---\nTwo.\n---\nThree.\n")
      dir.join("verification_test.2.rb").write("second gate")
      task = Lemans::TaskDefinition.load_from_directory(load_config, dir)
      store = Lemans::Stores::FS.new(dir.join("runs"))
      source = source_run(task, store, steps: 1,
                                       phases: [ [ :environment_setup, 0, 1 ], [ :"agent.1", 1, 2 ], [ :"agent.2", 2, 62 ] ],
                                       artifacts: { "agent.1.patch" => "first", "agent.2.patch" => "partial", "agent.result.2.json" => "{}" })
      agent = recording_agent
      submissions = []
      env = TestEnvironment.new(on_command: lambda { |_files, command|
        submissions << env.fresh_sandboxes.fetch(0).submitted_patches.dup if command.include?("export RUBYOPT=")
      })

      result = run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode: :recover)

      assert_equal :completed, result.status
      assert_equal %i[environment_setup agent.1 agent.2 verifier.2 agent.3 verifier], result.phases.map(&:name)
      assert_equal [ "{}", nil ], agent.histories
      assert_equal %w[first partial], env.submitted_patches
      second = store.read_artifact(result, "agent.2.patch")
      third = store.read_artifact(result, "agent.3.patch")
      assert_equal [ [ "first", second ], [ "first", second, third ] ], submissions
    end
  end

  def test_a_restart_fails_before_the_agent_runs_when_a_settled_gate_no_longer_passes
    with_multistep_task do |task|
      [ nil, :recover ].each do |restart_mode|
        Dir.mktmpdir do |dir|
          store = Lemans::Stores::FS.new(dir)
          source = source_run(task, store, steps: 1,
                                           phases: [ [ :environment_setup, 0, 10 ], [ :"agent.1", 10, 100 ], [ :"verifier.1", 100, 110 ], [ :"agent.2", 110, 170 ] ],
                                           artifacts: { "agent.1.patch" => "step one\n", "agent.2.patch" => "half of two\n",
                                                        "agent.result.2.json" => '{"messages":[]}', "checks.1.txt" => "old" })
          agent = recording_agent
          env = sandbox(reward: "0")
          result = run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode:)

          assert_equal :verifier_error, result.status
          assert_equal "could not rebuild verifier state at step 1: gate scored zero", result.detail
          assert_empty agent.histories
          assert_equal "old", store.read_artifact(result, "checks.1.txt")
          assert_equal "ran", store.read_artifact(result, "replay/checks.1.txt")
          assert_equal "0", store.read_artifact(result, "replay/reward.1.txt")
          assert_equal source.phases.first(restart_mode ? 4 : 3).map(&:as_json), result.phases.map(&:as_json)
          assert_predicate env, :stopped
          assert_equal "agent", env.labels["lemans.phase"]
          verifier = env.fresh_sandboxes.fetch(0)
          assert_equal "verifier", verifier.labels["lemans.phase"]
          assert_predicate verifier, :stopped

          store.save(result)
          failed = store.fetch.find { it.id == result.id }
          assert_equal 1, failed.settled_steps
          retried = run_trial(task, agent:, environment: sandbox, store:, restart_from: failed, restart_mode:)

          assert_equal :completed, retried.status
          assert_equal 2, retried.restarted_from.step
          assert_equal [ restart_mode ? '{"messages":[]}' : nil ], agent.histories
          assert_empty store.artifacts(retried).grep(%r{\Areplay/})
        end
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
      result = run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode: :recover)
      replay = env.commands.index { it.include?("apply --binary") && it.include?("agent.patch") }
      savepoint = env.commands.each_index.select { env.commands[it].include?("write-tree") }[1]

      assert_equal :completed, result.status
      assert_equal Lemans::Result::Restart.new(trial: source.id, step: 1, mode: "recover"), result.restarted_from
      assert_equal [ '{"messages":[]}' ], agent.histories

      assert_operator savepoint, :<, replay

      assert_equal %i[environment_setup agent verifier], result.phases.map(&:name)
      assert_in_delta 10, result.phases.first.duration
      assert_operator result.phases[1].duration, :>=, 90.0
    end
  end

  def test_repeated_recovery_keeps_the_last_complete_checkpoint
    with_multistep_task do |task|
      Dir.mktmpdir do |dir|
        store = Lemans::Stores::FS.new(dir)
        source = source_run(task, store, steps: 1,
                            phases: [ [ :environment_setup, 0, 10 ], [ :"agent.1", 10, 100 ], [ :"verifier.1", 100, 110 ], [ :"agent.2", 110, 170 ] ],
                            artifacts: { "agent.1.patch" => "first", "agent.2.patch" => "partial", "agent.result.2.json" => '{"steps":1}' })
        now = Time.now.utc
        histories = []
        recover = lambda do |from, response, env = sandbox|
          agent = recording_agent
          agent.define_singleton_method(:run) do |*, history:|
            histories << history
            now += 20
            response
          end
          result = Time.stub(:now, -> { now }) do
            run_trial(task, agent:, environment: env, store:, restart_from: from, restart_mode: :recover)
          end
          store.save(result)
          store.fetch.find { it.id == result.id }
        end
        usage = Lemans::Result::Usage.zero.with(steps: 2, input_tokens: 120)
        interrupted = Lemans::Agent::Response.new(outcome: Lemans::Result::Outcome.new(:agent_error), usage:,
                                                  error: "provider down", raw_result: '{"steps":2}')
        failed = recover.call(source, interrupted)

        assert_equal :agent_error, failed.status
        assert_equal source.steps.first.usage + usage, failed.usage
        assert_in_delta 80, failed.phases.last.duration
        assert_in_delta 20, failed.duration
        checkpoint = store.read_artifact(failed, "agent.2.patch")
        assert_match(/\Adiff /, checkpoint)
        assert_equal '{"steps":2}', store.read_artifact(failed, "agent.result.2.json")

        lost = recover.call(failed, Lemans::Agent::Response.failed(:agent_error, "sandbox lost"))
        next_attempt = interrupted.with(raw_result: '{"steps":3}')
        no_patch = recover.call(lost, next_attempt, sandbox(refuses: /diff --binary/))
        save = store.method(:save_artifact)
        reject_patch = lambda do |*args, path:, force: false|
          save.call(*args, path:, force:) unless force && path == "agent.2.patch"
        end
        write_failed = store.stub(:save_artifact, reject_patch) { recover.call(no_patch, next_attempt) }
        [ lost, no_patch, write_failed ].each do |attempt|
          assert_equal :agent_error, attempt.status
          assert_equal failed.phases.map(&:as_json), attempt.phases.map(&:as_json)
          assert_equal failed.usage, attempt.usage
          assert_equal checkpoint, store.read_artifact(attempt, "agent.2.patch")
          assert_equal '{"steps":2}', store.read_artifact(attempt, "agent.result.2.json")
        end

        completed = interrupted.with(outcome: Lemans::Result::Outcome.new(:completed), error: nil,
                                     usage: usage.with(steps: 3), raw_result: '{"steps":3}')
        result = recover.call(write_failed, completed)

        assert_equal :completed, result.status
        assert_equal [ '{"steps":1}' ] + [ '{"steps":2}' ] * 4, histories
        assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)
        assert_in_delta 100, result.phases[3].duration
        assert_in_delta 100, result.steps.last.duration
        assert_equal 4, result.usage.steps
        assert_in_delta 20, result.duration
      end
    end
  end

  def test_a_reverification_grades_the_gate_again_and_goes_on
    with_multistep_task do |task|
      Dir.mktmpdir do |dir|
        store = Lemans::Stores::FS.new(dir)
        source = source_run(task, store, steps: 1, outcome: [ :completed ], reward: 0.0,
                                         phases: [ [ :environment_setup, 0, 10 ], [ :"agent.1", 10, 100 ], [ :"verifier.1", 100, 110 ] ],
                                         artifacts: { "agent.1.patch" => "step one\n", "trajectory.1.json" => "{}", "agent.1.log" => "original CLI invocation", "checks.1.txt" => "old" })
        agent = recording_agent
        env = sandbox
        result = run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode: :reverify)

        assert_in_delta 1.0, result.reward
        assert_equal 2, result.steps.size
        # Step one's agent did not run again; step two's did, from scratch.
        assert_equal [ nil ], agent.histories
        assert_equal 1, env.fresh_sandboxes.size
        assert_equal [ "step one\n" ], env.submitted_patches
        assert_equal [ "step one\n", store.read_artifact(result, "agent.2.patch") ], env.fresh_sandboxes.first.submitted_patches
        assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier], result.phases.map(&:name)
        assert_equal [ 10, 90 ], result.phases.first(2).map(&:duration)
        assert_equal source.phases.first(2).map(&:as_json), result.phases.first(2).map(&:as_json)
        assert_operator result.phases[2].started_at, :>=, result.started_at

        # The agent's evidence came along; the grading's was produced anew.
        assert_equal "{}", store.read_artifact(result, "trajectory.1.json")
        assert_equal "ran", store.read_artifact(result, "checks.1.txt")
        assert_equal "original CLI invocation", store.read_artifact(result, "agent.1.log")
        assert_equal "new CLI invocation", store.read_artifact(result, "agent.2.log")
        assert_equal "step one\n", store.read_artifact(result, "agent.1.patch")
      end
    end
  end

  def test_agent_setup_failure_prevents_reverification
    with_multistep_task do |task|
      store = TestStore.new
      source = source_run(task, store, steps: 1, outcome: [ :completed ], reward: 0.0,
                                       phases: [ [ :environment_setup, 0, 1 ], [ :"agent.1", 1, 2 ], [ :"verifier.1", 2, 3 ] ],
                                       artifacts: { "agent.1.patch" => "first" })
      env = sandbox
      agent = recording_agent
      agent.define_singleton_method(:install) { |*| raise Lemans::InfrastructureError, "install failed" }

      result = run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode: :reverify)

      assert_equal :environment_error, result.status
      assert_equal "install failed", result.detail
      assert_nil store.read_artifact(result, "reward.1.txt")
      assert_equal %i[environment_setup agent.1], result.phases.map(&:name)
      assert_empty agent.histories
      assert_predicate env, :stopped
      assert_empty env.fresh_sandboxes
    end
  end

  def test_a_replayed_gate_cannot_replace_the_agents_evidence
    with_multistep_task do |task|
      [ nil, :recover, :reverify ].each do |restart_mode|
        Dir.mktmpdir do |dir|
          store = Lemans::Stores::FS.new(dir)
          evidence = { "agent.1.patch" => "step one\n", "agent.1.log" => "log", "agent.result.1.json" => "{}", "trajectory.1.json" => "[]" }
          source = source_run(task, store, steps: 2,
                                           phases: %i[environment_setup agent.1 verifier.1 agent.2 verifier].map.with_index { |name, i| [ name, i, i + 1 ] },
                                           artifacts: { **evidence, "agent.2.patch" => "step two\n", "agent.result.2.json" => "{}", "specs.1.log" => "old" })
          env = TestEnvironment.new(on_command: lambda { |files, command|
            next unless command.include?("export RUBYOPT=")

            %w[agent.patch agent.log agent.result.json trajectory.json specs.log].each { files["/logs/verifier/#{it}"] = "from the verifier" }
          })

          result = nil
          capture_io do
            result = run_trial(task, agent: recording_agent, environment: env, store:, restart_from: source, restart_mode:)
          end

          assert_equal :completed, result.status
          evidence.each { |path, contents| assert_equal contents, store.read_artifact(result, path), "#{path} (#{restart_mode.inspect})" }
          assert_equal "old", store.read_artifact(result, "specs.1.log")
        end
      end
    end
  end

  def test_reverify_stops_at_the_selected_gate
    with_task_dir("multi") do |dir|
      dir.join("instruction.md").write("---\nmultistep: true\n---\nBuild.\n---\nOne.\n---\nTwo.\n---\nThree.\n")
      dir.join("verification_test.1.rb").write("first gate")
      dir.join("verification_test.2.rb").write("second gate")
      task = Lemans::TaskDefinition.load_from_directory(load_config, dir)
      store = Lemans::Stores::FS.new(dir.join("runs"))
      phases = %i[environment_setup agent.1 verifier.1 agent.2 verifier.2]
      source = source_run(task, store, steps: 2, outcome: [ :completed ], reward: 0.0,
                          phases: phases.map.with_index { |name, i| [ name, i, i + 1 ] },
                          artifacts: { "agent.1.patch" => "first", "agent.2.patch" => "" })
      rewards = %w[1 0]
      env = TestEnvironment.new(on_command: lambda { |files, command|
        files["/logs/verifier/reward.txt"] = rewards.shift if command.include?("export RUBYOPT=")
      })
      agent = recording_agent

      result = run_trial(task, agent:, environment: env, store:, restart_from: source, restart_mode: :reverify)

      assert_equal :completed, result.status
      assert_equal 0.0, result.reward
      assert_empty agent.histories
      assert_empty rewards
      assert_equal phases, result.phases.map(&:name)
      assert_equal 2, result.steps.size
      assert_equal "agent", env.labels["lemans.phase"]
      assert_equal %w[first], env.submitted_patches
      assert_predicate env, :stopped
      verifier = env.fresh_sandboxes.fetch(0)
      assert_equal %w[first], verifier.submitted_patches
      assert_predicate verifier, :stopped
      assert_nil store.read_artifact(result, "reward.1.txt")
      assert_equal "0", store.read_artifact(result, "reward.2.txt")
    end
  end

  def test_a_reverification_of_a_single_step_runs_no_agent
    Dir.mktmpdir do |dir|
      store = Lemans::Stores::FS.new(dir)
      task = load_task
      task.verifier.restore_paths = [ "test" ]
      archived = "diff --git a/test/example b/example\nsimilarity index 100%\nrename from test/example\nrename to example\n"
      source = source_run(task, store, outcome: [ :completed ], reward: 0.0,
                                       phases: [ [ :environment_setup, 0, 10 ], [ :agent, 10, 100 ], [ :verifier, 100, 110 ] ],
                                       artifacts: { "agent.patch" => archived, "trajectory.json" => "{}" })
      env = sandbox
      result = Lemans::Agents.stub(:build, ->(*) { flunk "final reverification constructed an agent" }) do
        run_trial(task, environment: env, store:, restart_from: source, restart_mode: :reverify)
      end

      assert_in_delta 1.0, result.reward
      assert_predicate env, :stopped
      assert_empty env.fresh_sandboxes
      assert_equal({ "LEMANS_AGENT" => source.agent }, env.env)
      assert_equal archived, store.read_artifact(result, "agent.patch")
      assert_equal [ archived ], env.submitted_patches
      assert_equal %i[environment_setup agent verifier], result.phases.map(&:name)
      assert_equal [ 10, 90 ], result.phases.first(2).map(&:duration)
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
                                       "checks.2.json" => "original checks", "verifier.2.log" => "original log",
                                       "specs.2.log" => "original spec output", "trajectory.2.json" => "original trajectory",
                                       "agent.2.log" => "copy CLI output", "agent.3.log" => "retire CLI output" })
      submissions = []
      now = Time.now.utc
      env = TestEnvironment.new(on_command: lambda { |files, command|
        next unless command.include?("export RUBYOPT=")

        now += 4
        submissions << env.submitted_patches.dup
        case env.submitted_patches.last
        when "copy"
          files["/tmp/state.dump"] = "migrated records"
          files["/logs/verifier/checks.json"] = "{}"
          files["/logs/verifier/specs.log"] = "replayed spec output"
        when "retire"
          files["/logs/verifier/checks.txt"] = files.fetch("/tmp/state.dump")
        end
      })
      result = Time.stub(:now, -> { now }) do
        run_trial(task, environment: env, store:, restart_from: source, restart_mode: :reverify)
      end

      assert_equal :completed, result.status
      assert_in_delta 1.0, result.reward
      assert_equal [ %w[prepare copy], %w[prepare copy retire] ], submissions
      assert_empty env.fresh_sandboxes
      assert_predicate env, :stopped
      assert_equal phases, result.phases.map(&:name)
      assert_equal [ 1, 1, 1, 1, 1, 4 ], result.phases.map(&:duration)
      assert_equal source.phases.first(5).map(&:as_json), result.phases.first(5).map(&:as_json)
      assert_in_delta 8, result.duration
      assert_equal now, result.finished_at
      assert_equal source.usage, result.usage
      assert_equal "original checks", store.read_artifact(result, "checks.2.json")
      assert_equal "original log", store.read_artifact(result, "verifier.2.log")
      assert_equal "original spec output", store.read_artifact(result, "specs.2.log")
      assert_equal "original trajectory", store.read_artifact(result, "trajectory.2.json")
      assert_equal "copy CLI output", store.read_artifact(result, "agent.2.log")
      assert_equal "retire CLI output", store.read_artifact(result, "agent.3.log")
      assert_equal "original checks", store.read_artifact(source, "checks.2.json")
      assert_equal "migrated records", store.read_artifact(result, "checks.txt")
      assert_nil store.read_artifact(result, "specs.log")

      store.save_artifact(source, "original combined submission", path: "agent.patch")
      broken = sandbox(reward: "0")
      failed = run_trial(task, environment: broken, store:, restart_from: source, restart_mode: :reverify)

      assert_equal :verifier_error, failed.status
      assert_includes failed.detail, "rebuild verifier state at step 2"
      assert_equal 3, failed.restarted_from.step
      assert_equal 3, failed.verified_step
      assert_equal source.phases.first(5).map(&:as_json), failed.phases.map(&:as_json)
      assert_equal source.steps, failed.steps
      assert_equal source.usage, failed.usage
      assert_nil failed.reward
      assert_equal %w[prepare copy], broken.submitted_patches
      assert_equal "original combined submission", store.read_artifact(failed, "agent.patch")
      assert_predicate broken, :stopped
      assert_equal "original log", store.read_artifact(failed, "verifier.2.log")
      assert_equal "original checks", store.read_artifact(failed, "checks.2.json")
      assert_equal "the suite ran", store.read_artifact(failed, "replay/verifier.2.log")
      assert_equal "ran", store.read_artifact(failed, "replay/checks.2.txt")
      assert_nil store.read_artifact(failed, "verifier.log")

      store.save(failed)
      restored = store.fetch.find { it.id == failed.id }
      retried = run_trial(task, environment: stateful_sandbox, store:, restart_from: restored, restart_mode: :reverify)

      assert_equal :completed, retried.status
      assert_equal 3, retried.restarted_from.step
      assert_equal phases, retried.phases.map(&:name)
      assert_equal "saved release", store.read_artifact(retried, "checks.txt")
      assert_empty store.artifacts(retried).grep(%r{\Areplay/})
    end
  end
end
