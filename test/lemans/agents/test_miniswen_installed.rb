# frozen_string_literal: true

require "test_helper"

require "miniswen/testing"

class MiniswenInstalledTest < Minitest::Test
  include BenchFixture
  include Miniswen::Testing

  def build_agent
    config = load_config
    [ Lemans::Agents.build("miniswen-installed", profile: config.agent), load_task(config) ]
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
    stub_llm(SUBMIT, reported_cost: 0.0)
    loop_agent = Miniswen::Agent.new(model: "test", environment: FakeEnv.new)
    JSON.generate(loop_agent.run("task").to_h)
  end

  def test_install_sources
    original = ENV.delete("LEMANS_MINISWEN_GEM")
    agent, task = build_agent
    registry = TestEnvironment.new
    refresh = "miniswen _#{Miniswen::VERSION}_ --refresh-registry"
    agent.install(task, registry)

    assert_empty registry.uploads
    assert_equal [ "gem install miniswen -v #{Miniswen::VERSION} --conservative --no-document", refresh ], registry.commands

    Dir.mktmpdir do |dir|
      path = ENV["LEMANS_MINISWEN_GEM"] = File.join(dir, "development build.gem")
      spec = Gem::Specification.new("miniswen", Miniswen::VERSION)
      capture_io { Gem::Package.build(spec, true, false, path) }
      sandbox = TestEnvironment.new
      agent.install(task, sandbox)

      remote = "/tmp/lemans-miniswen.gem"
      assert_equal [ [ path, remote ] ], sandbox.uploads
      assert_equal [ "trap 'rm -f #{remote}' EXIT; gem install #{remote} --no-document", refresh ], sandbox.commands

      spec.version = "0.0.1"
      capture_io { Gem::Package.build(spec, true, false, path) }
      assert_raises(Lemans::ConfigError) { agent.install(task, sandbox) }
    end
  ensure
    ENV["LEMANS_MINISWEN_GEM"] = original
  end

  def test_a_remote_run_is_downloaded_and_reported_through_the_shared_atif_tail
    agent, task = build_agent
    shell = TestEnvironment.new(files: { Lemans::Agents::MiniswenInstalled::RESULTS_PATH => remote_result_json })

    response = with_openrouter_key { agent.run(task, shell) }

    assert_predicate response.outcome, :completed?
    assert_predicate response.outcome, :scored?
    assert_in_delta 0.01, response.usage.estimated_cost_usd
    assert_equal 0.0, response.usage.as_json.fetch(:billed_cost_usd)
    assert_equal "model_registry", JSON.parse(response.raw_result).dig("estimated_cost_source", "name")

    command = shell.commands.last

    assert command.start_with?("rm -f /tmp/lemans-miniswen.result.json && miniswen")
    assert_includes command, "miniswen _#{Miniswen::VERSION}_ --no-refresh-registry --jail"
    assert_includes command, "-m openrouter/z-ai/glm-5.2"
    assert_includes command, "--results-path /tmp/lemans-miniswen.result.json"
    assert_includes command, "--max-steps 100"
    assert_includes command, "--max-output-tokens 0"
    assert_includes command, "--max-cost 5"
    assert_includes command, "--workdir "
    assert_includes command, "--allow-hosts openrouter.ai"

    response.trajectory.session_id = "test-session"
    trajectory = JSON.parse(JSON.generate(response.trajectory.to_atif))

    assert ATIFSchema.valid?(trajectory), ATIFSchema.errors(trajectory).join("\n")
    assert_equal "submitted", trajectory.dig("extra", "status")
    assert_equal "miniswen-installed", trajectory.dig("agent", "name")
    assert_equal Miniswen::VERSION, trajectory.dig("agent", "version")
    # The raw remote result rides the response, for the trial to keep.
    assert_equal "submitted", JSON.parse(response.raw_result)["status"]
  end

  def test_public_network_and_fractional_budget
    agent, task = build_agent
    agent.profile.environment.network = Lemans::Config::NetworkPolicy.new("public")
    agent.profile.cost_limit = 0.25
    shell = TestEnvironment.new(files: { Lemans::Agents::MiniswenInstalled::RESULTS_PATH => remote_result_json })
    with_openrouter_key { agent.run(task, shell) }

    assert_includes shell.commands.last, "--public-network"
    refute_includes shell.commands.last, "--allow-hosts"
    assert_includes shell.commands.last, "--max-cost 0.25"
  end

  def test_a_history_ships_to_the_sandbox_in_place_of_the_prompt
    agent, task = build_agent
    shell = TestEnvironment.new(files: { Lemans::Agents::MiniswenInstalled::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(task, shell, history: remote_result_json) }

    assert_equal Lemans::Agents::MiniswenInstalled::HISTORY_PATH, shell.uploads.last.last
    assert_includes shell.commands.last, "--continue-from #{Lemans::Agents::MiniswenInstalled::HISTORY_PATH}"
    refute_includes shell.commands.last, " -p "
  end

  def test_jailed_commands_get_no_network_outside_an_allowlist
    config = load_config
    config.agent.environment.network = Lemans::Config::NetworkPolicy.new("none")
    agent = Lemans::Agents.build("miniswen-installed", profile: config.agent)
    shell = TestEnvironment.new(files: { Lemans::Agents::MiniswenInstalled::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(load_task(config), shell) }

    refute_includes shell.commands.last, "--allow-hosts"
  end

  def test_the_outer_exec_outlasts_a_command_started_at_the_deadline
    agent, task = build_agent
    shell = TestEnvironment.new(files: { Lemans::Agents::MiniswenInstalled::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(task, shell) }

    assert_equal (30 * 60) + 300 + Lemans::Agents::MiniswenInstalled::EXEC_SLACK_SEC, shell.timeouts.last
  end

  def test_unlimited_session
    agent, task = build_agent
    agent.profile.timeout = agent.profile.step_limit = agent.profile.exec_timeout = 0
    shell = TestEnvironment.new(files: { Lemans::Agents::MiniswenInstalled::RESULTS_PATH => remote_result_json })

    with_openrouter_key { agent.run(task, shell) }

    assert_equal 0, shell.timeouts.last
    assert_includes shell.commands.last, "--max-steps 0 --max-time 0 --exec-timeout 0"
    assert_includes shell.commands.last, "--max-cost 5.0"
  end

  def test_a_missing_result_file_is_an_infrastructure_failure_with_the_runs_output
    agent, task = build_agent
    shell = TestEnvironment.new

    log = nil
    error = assert_raises(Lemans::InfrastructureError) do
      with_openrouter_key { agent.run(task, shell) { |io| log = io.read } }
    end

    assert_equal "the suite ran", log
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
