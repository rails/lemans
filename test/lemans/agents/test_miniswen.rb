# frozen_string_literal: true

require "test_helper"

require "miniswen/testing"

class MiniswenAdapterTest < Minitest::Test
  include BenchFixture
  include Miniswen::Testing

  def build_agent(config = load_config)
    config.agent.placement = "executor"
    [ Lemans::Agents.build("miniswen", profile: config.agent), load_task(config) ]
  end

  # The fixture model resolves through openrouter; pinning its key keeps the
  # tests independent of whatever the developer's shell exports.
  def with_openrouter_key(value = "test-key")
    original = RubyLLM.config.openrouter_api_key
    RubyLLM.configure { it.openrouter_api_key = value }
    yield
  ensure
    RubyLLM.configure { it.openrouter_api_key = original }
  end

  # A genuine remote payload: what the sandboxed CLI would leave behind
  # after a scripted run.
  def remote_result_json
    stub_llm(SUBMIT)
    loop_agent = Miniswen::Agent.new(model: "test", environment: FakeEnv.new)
    JSON.generate(loop_agent.run("task").to_h)
  end

  def test_install_puts_the_pinned_gem_and_refreshes_the_registry_while_the_network_is_open
    agent, task = build_agent
    shell = TestEnvironment.new

    agent.install(task, shell)

    assert_equal [
      "gem install miniswen -v #{Miniswen::VERSION} --conservative --no-document",
      "miniswen _#{Miniswen::VERSION}_ --refresh-registry"
    ], shell.commands
  end

  def test_a_remote_run_is_downloaded_and_reported_through_the_shared_atif_tail
    agent, task = build_agent
    shell = TestEnvironment.new(files: { Lemans::Agents::Miniswen::RESULTS_PATH => remote_result_json })

    agent.profile.cost_limit = 0.1
    response = with_openrouter_key { agent.run(task, shell) }

    assert_predicate response.outcome, :completed?
    assert_predicate response.outcome, :scored?
    assert_in_delta 0.01, response.usage.cost_usd
    assert_equal :model_registry, response.usage.cost_source.name

    command = shell.commands.last

    assert_includes command, "miniswen _#{Miniswen::VERSION}_ -q --no-refresh-registry --jail"
    assert_includes command, "-m openrouter/z-ai/glm-5.2"
    assert_includes command, "--results-path /tmp/lemans-miniswen.result.json"
    assert_includes command, "--max-steps 100"
    assert_includes command, "--max-output-tokens 0"
    assert_includes command, "--max-cost 0.1"
    assert_includes command, "--workdir "
    assert_includes command, "--allow-hosts openrouter.ai"

    response.trajectory.session_id = "test-session"
    trajectory = JSON.parse(JSON.generate(response.trajectory.to_atif))

    assert ATIFSchema.valid?(trajectory), ATIFSchema.errors(trajectory).join("\n")
    assert_equal "submitted", trajectory.dig("extra", "status")
    assert_equal "miniswen", trajectory.dig("agent", "name")
    # The raw remote result rides the response, for the trial to keep.
    assert_equal "submitted", JSON.parse(response.raw_result)["status"]
  end

  def test_setup_installs_once_and_each_step_returns_its_own_result
    agent, task = build_agent
    first = remote_result_json
    second = JSON.parse(first).merge("submission" => "second step").to_json
    runs = [ first, second ]
    path = Lemans::Agents::Miniswen::RESULTS_PATH
    shell = TestEnvironment.new(on_command: ->(files, command) { files[path] = runs.shift if command.include?("--jail") })

    agent.install(task, shell)
    responses = with_openrouter_key { 2.times.map { agent.run(task, shell) } }

    assert_equal [ first, second ], responses.map(&:raw_result)
    assert_equal 1, shell.commands.count { it.include?("gem install") }
    assert_equal 2, shell.commands.count { it == "/bin/rm -f #{path}" }
  end

  def test_failed_result_cleanup_aborts_the_step
    agent, task = build_agent
    path = Lemans::Agents::Miniswen::RESULTS_PATH
    shell = TestEnvironment.new(files: { path => remote_result_json }, refuses: %r{\A/bin/rm})

    with_openrouter_key do
      assert_raises(Lemans::InfrastructureError) { agent.run(task, shell) }
    end

    assert_equal [ "/bin/rm -f #{path}" ], shell.commands
  end

  def test_a_history_ships_to_the_sandbox_in_place_of_the_prompt
    agent, task = build_agent
    shell = TestEnvironment.new(files: { Lemans::Agents::Miniswen::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(task, shell, history: remote_result_json) }

    assert_includes shell.commands.last, "--jail"
    assert_equal Lemans::Agents::Miniswen::HISTORY_PATH, shell.uploads.last.last
    assert_includes shell.commands.last, "--continue-from #{Lemans::Agents::Miniswen::HISTORY_PATH}"
    refute_includes shell.commands.last, " -p "
  end

  def test_jailed_commands_get_no_network_outside_an_allowlist
    config = load_config
    config.agent.environment.network = Lemans::Config::NetworkPolicy.new("none")
    agent, task = build_agent(config)
    shell = TestEnvironment.new(files: { Lemans::Agents::Miniswen::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(task, shell) }

    assert_includes shell.commands.last, "--jail"
    refute_includes shell.commands.last, "--allow-hosts"
  end

  def test_the_outer_exec_outlasts_a_command_started_at_the_deadline
    agent, task = build_agent
    shell = TestEnvironment.new(files: { Lemans::Agents::Miniswen::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(task, shell) }

    assert_equal (30 * 60) + 300 + Lemans::Agents::Miniswen::EXEC_SLACK_SEC, shell.timeouts.last
  end

  def test_a_missing_result_file_is_an_infrastructure_failure_with_the_runs_output
    agent, task = build_agent
    shell = TestEnvironment.new

    error = assert_raises(Lemans::InfrastructureError) do
      with_openrouter_key { agent.run(task, shell) }
    end

    assert_match(/no usable result file/, error.message)
  end

  def test_a_missing_provider_credential_aborts_before_the_sandbox_runs_anything
    agent, task = build_agent
    shell = TestEnvironment.new

    error = assert_raises(Lemans::ConfigError) do
      with_openrouter_key(nil) { agent.run(task, shell) }
    end

    assert_match(/openrouter_api_key/, error.message)
    assert_empty shell.commands
  end
end
