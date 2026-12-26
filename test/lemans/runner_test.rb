# frozen_string_literal: true

require "test_helper"

class RunnerTest < Minitest::Test
  include BenchFixture

  def sandbox
    TestEnvironment.new(on_command: ->(files) { files["/logs/verifier/reward.txt"] = "1" })
  end

  def oracle_config
    load_config.tap { it.load_options(agent: "oracle") }
  end

  def test_resume_requires_a_reward
    config = oracle_config
    store = TestStore.new
    result = Lemans::Result.from_task(config.tasks.first).completed!(:completed)
    store.save(result)
    resume = -> { Lemans::Runner.new(config, config.tasks, store:, resume: true).attempts }

    assert_equal 1, resume.().size

    result.graded!(0.0)

    assert_empty resume.()
  end

  def test_a_run_summarizes_and_resume_skips_scored_attempts
    Dir.mktmpdir do |runs_dir|
      config = oracle_config
      store = Lemans::Stores::FS.new(runs_dir)
      runner = Lemans::Runner.new(config, config.tasks, store:)

      summary = Lemans::Environments.stub(:build, ->(*, **) { sandbox }) { runner.run }

      assert_equal :ok, summary.status
      assert_equal 1, summary.results.size
      assert_predicate summary.results.first, :scored?

      resumed = Lemans::Runner.new(config, config.tasks, store:, resume: true)

      assert_predicate resumed, :resuming?
      assert_empty resumed.attempts
    end
  end

  def test_resume_with_a_task_level_agent
    with_task_dir("sample") do |task_dir|
      bench = task_dir.parent
      bench.join("bench.yml").write("tasks: .\nagent: { name: miniswen, model: m }\n")
      task_dir.join("bench.yml").write("agent: { name: nop }\n")
      config = Lemans::Config.load_file(bench.to_s)
      tasks = config.tasks
      store = Lemans::Stores::FS.new(bench.join("runs").to_s)

      summary = Lemans::Environments.stub(:build, ->(*, **) { sandbox }) { Lemans::Runner.new(config, tasks, store:).run }

      assert_equal [ "nop" ], summary.results.map(&:agent)
      assert_predicate summary.results.first, :scored?
      assert_empty Lemans::Runner.new(config, tasks, store:, resume: true).attempts
    end
  end

  def test_an_invalid_result_marks_the_summary
    Dir.mktmpdir do |runs_dir|
      config = oracle_config
      store = Lemans::Stores::FS.new(runs_dir)
      runner = Lemans::Runner.new(config, config.tasks, store:)

      failing = -> { TestEnvironment.new(refuses: /solve\.sh/) }
      summary = Lemans::Environments.stub(:build, ->(*, **) { failing.call }) { runner.run }

      assert_equal :invalid, summary.status
      assert_equal :agent_error, summary.results.first.status

      # An invalid attempt is not a scored one: resume schedules it again.
      resumed = Lemans::Runner.new(config, config.tasks, store: Lemans::Stores::FS.new(runs_dir), resume: true)

      assert_equal 1, resumed.attempts.size
    end
  end

  def test_a_restart_runs_one_attempt_of_a_settled_failed_run
    config = load_config
    config.agent.models = []
    task = config.tasks.first
    task.multistep = true
    def task.steps = 2

    failed = lambda do |phases: %i[environment_setup agent.1 verifier.1 agent.2], **overrides|
      result = Lemans::Result.from_task(task, model: "m/model-b", agent: "oracle", index: 3, **overrides)
      phases.each do |phase|
        result.phase_started(phase)
        result.phase_finished(phase)
      end
      result.step_completed!(:completed, Lemans::Result::Usage.zero)
      result.failed!(:agent_error, "the provider went away")
    end
    restart = ->(source) { Lemans::Runner.new(config, config.tasks, restarts: [ source ]).attempts }

    attempts = restart.(failed.())

    assert_equal 1, attempts.size
    assert_equal "oracle", attempts.first.result.agent
    assert_equal "m/model-b", attempts.first.model
    assert_equal 3, attempts.first.index

    error = assert_raises(Lemans::ConfigError) { restart.(failed.().completed!(:completed)) }

    assert_includes error.message, "already scored"

    error = assert_raises(Lemans::ConfigError) { restart.(failed.(phases: %i[environment_setup agent.1])) }

    assert_includes error.message, "no step was settled"

    # A run named for a restart is restarted on purpose, changed task or not.
    assert_equal 1, restart.(failed.(task_digest: "0" * 16)).size

    # A batch keeps each run's own agent and model, and lists every refusal before running any.
    batch = [ failed.(agent: "miniswen"), failed.(), failed.().completed!(:completed), failed.(phases: %i[environment_setup agent.1]) ]
    error = assert_raises(Lemans::ConfigError) { Lemans::Runner.new(config, config.tasks, restarts: batch).attempts }

    assert_equal [ "already scored", "no step was settled" ], error.message.lines.map { it[/already scored|no step was settled/] }

    attempts = Lemans::Runner.new(config, config.tasks, restarts: batch.first(2)).attempts

    assert_equal %w[miniswen oracle], attempts.map { it.result.agent }
  end

  def test_restart_after_shortening_a_task
    config = load_config
    source = Lemans::Result.from_task(config.tasks.first)
    source.total_steps = 2
    %i[agent.1 agent.2 verifier].each do |phase|
      source.phase_started(phase)
      source.phase_finished(phase)
    end
    2.times { source.step_completed!(:completed, Lemans::Result::Usage.zero) }
    source.failed!(:verifier_error, "lost sandbox")

    [ nil, :recover, :reverify ].each do |mode|
      runner = Lemans::Runner.new(config, config.tasks, restarts: [ source ], restart_mode: mode)
      error = assert_raises(Lemans::ConfigError) { runner.attempts }

      assert_equal "cannot restart #{source.id}: step 2 is outside the current task's range (1..1)", error.message
    end
  end

  def test_restart_modes_and_scored_runs
    config = oracle_config
    task = config.tasks.first
    store = TestStore.new
    build = lambda do |phases:, agent: "oracle", scored: false|
      result = Lemans::Result.from_task(task, model: "m/model-b", agent:, index: 1, task_digest: "0" * 16)
      phases.each do |phase|
        result.phase_started(phase)
        result.phase_finished(phase)
      end
      scored ? result.completed!(:completed).graded!(0.0) : result.failed!(:agent_error, "the provider went away")
    end
    restart = lambda do |source, **options|
      Lemans::Runner.new(config, config.tasks, store:, restarts: [ source ], **options).attempts
    end
    graded = build.(phases: %i[environment_setup agent verifier], scored: true)

    # A scored run restarts only when asked to; a reverification always may.
    error = assert_raises(Lemans::ConfigError) { restart.(graded, restart_mode: :recover) }

    assert_includes error.message, "--allow-scored"
    assert_equal 1, restart.(graded, restart_mode: :reverify).size

    error = assert_raises(Lemans::ConfigError) { restart.(build.(phases: %i[environment_setup agent]), restart_mode: :reverify) }

    assert_includes error.message, "never reached a verification"

    # Only a recoverable agent with a saved history recovers.
    error = assert_raises(Lemans::ConfigError) { restart.(build.(phases: %i[environment_setup agent]), restart_mode: :recover) }

    assert_includes error.message, "oracle cannot recover a session"

    miniswen = Lemans::Config.load_file(BenchFixture::ROOT.to_s).tap { it.load_options(agent: "miniswen") }
    failed = build.(phases: %i[environment_setup agent], agent: "miniswen")
    error = assert_raises(Lemans::ConfigError) do
      Lemans::Runner.new(miniswen, miniswen.tasks, store:, restarts: [ failed ], restart_mode: :recover).attempts
    end

    assert_includes error.message, "no agent.result.json to recover from"

    store.files["agent.result.json"] = "{}"
    attempts = Lemans::Runner.new(miniswen, miniswen.tasks, store:, restarts: [ failed ], restart_mode: :recover).attempts

    assert_equal 1, attempts.size
  end
end
