# frozen_string_literal: true

require "test_helper"
require "lemans/cli"

class CLITest < Minitest::Test
  include BenchFixture

  def teardown
    Lemans::Agents.unregister("required-agent")
    Lemans::Environments.unregister("required-backend")
  end

  def test_require
    Dir.mktmpdir do |dir|
      file = File.join(dir, "required_agent.rb")
      File.write(file, <<~RUBY)
        class RequiredAgent < Lemans::Agent
          NAME = "required-agent"
        end
        Lemans::Agents.register(RequiredAgent::NAME, RequiredAgent)
      RUBY

      _, err = capture_io do
        Miniswen.stub(:refresh_registry!, nil) do
          assert_raises(SystemExit) do
            Lemans::CLI.start([ "run", "--bench", BenchFixture::ROOT.to_s, "--require", file, "--task", "none" ])
          end
        end
      end

      assert_includes Lemans::Agents.names, "required-agent"
      assert_includes err, "no matching tasks"
    end
  end

  def test_require_before_the_command
    Dir.mktmpdir do |dir|
      agent = File.join(dir, "required_agent.rb")
      File.write(agent, <<~RUBY)
        class RequiredAgent < Lemans::Agent; end
        Lemans::Agents.register("required-agent", RequiredAgent)
      RUBY
      backend = File.join(dir, "required_backend.rb")
      File.write(backend, <<~RUBY)
        class RequiredBackend < Lemans::Environment; end
        Lemans::Environments.register("required-backend", RequiredBackend)
      RUBY

      _, err = capture_io do
        Miniswen.stub(:refresh_registry!, nil) do
          assert_raises(SystemExit) do
            Lemans::CLI.start([ "-r", agent, "--require=#{backend}", "run", "--bench", BenchFixture::ROOT.to_s,
                                "--backend", "required-backend", "--task", "none" ])
          end
        end
      end

      assert_includes Lemans::Agents.names, "required-agent"
      assert_includes Lemans::Environments.names, "required-backend"
      assert_includes err, "no matching tasks"
    end
  end

  def test_require_for_any_command
    Dir.mktmpdir do |dir|
      plugin = File.join(dir, "required_plugin.rb")
      File.write(plugin, "Lemans::Environments.register(\"required-backend\", Class.new(Lemans::Environment))\n")

      _, err = capture_io { assert_raises(SystemExit) { Lemans::CLI.start([ "report", dir, "-r", plugin ]) } }

      assert_includes Lemans::Environments.names, "required-backend"
      assert_includes err, "no matching results"
    end
  end

  def test_tasks
    out, = capture_io { Lemans::CLI.start([ "tasks", "--bench", BenchFixture::ROOT.to_s ]) }

    assert_equal %w[task tags description], out.lines.first.split
    assert_equal %w[hello-world infrastructure Prove the harness end to end], out.lines.last.split
  end

  def test_run_needs_a_model
    with_task_dir("sample") do |task_dir|
      bench = task_dir.parent
      bench.join("bench.yml").write("tasks: .\n")
      error_for = lambda do |*flags|
        _, err = capture_io do
          assert_raises(SystemExit) { Lemans::CLI.start([ "run", "--bench", bench.to_s, *flags ]) }
        end
        err.strip
      end

      Miniswen.stub(:refresh_registry!, -> { flunk "incomplete runs must stop before setup" }) do
        assert_equal "lemans: specify --model (or agent.model in bench.yml)", error_for.()
        assert_equal "lemans: specify --model (or agent.model in bench.yml)", error_for.("--agent", "nop", "--model=")
      end
      out, = capture_io { Lemans::CLI.start([ "tasks", "--bench", bench.to_s ]) }
      assert_includes out, "sample"
    end
  end

  def test_run_with_the_default_agent
    with_task_dir("sample") do |task_dir|
      bench = task_dir.parent
      bench.join("bench.yml").write("tasks: .\nagent: { step_limit: 5 }\n")
      task_dir.join("bench.yml").write("agent: { timeout: 1h }\n")
      cli = Lemans::CLI.new([], { bench: bench.to_s, model: %w[a b], runs_dir: bench.join("runs").to_s })
      selections = []
      capture_attempts = ->(runner, _store, _tasks) { selections.concat(runner.attempts.map { [ it.result.agent, it.model ] }) }

      Miniswen.stub(:refresh_registry!, nil) do
        cli.stub(:execute, capture_attempts) { cli.run_bench }
      end

      assert_equal [ %w[miniswen a], %w[miniswen b] ], selections
    end
  end
end
