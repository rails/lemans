# frozen_string_literal: true

require "test_helper"
require_relative "../claude-code"

class ClaudeCodeTest < Minitest::Test
  include BenchFixture

  class TestClaudeEnvironment < TestEnvironment
    attr_accessor :stream, :status, :diagnostic

    def exec(command, **)
      result = super
      case command
      when /claude -p / then result.with(output: stream, exit_code: status || 0)
      when /\Ahead -c / then result.with(output: diagnostic)
      else result
      end
    end
  end

  def setup
    @previous_key = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "disposable-claude-test-key"
    @profile = Lemans::Config::Agent.new("claude-code", "test-model")
    @agent = Lemans::Agents.build("claude-code", profile: @profile)
    @task = load_task
    @environment = TestClaudeEnvironment.new
  end

  def teardown
    ENV["ANTHROPIC_API_KEY"] = @previous_key
  end

  def test_executor_requirements
    assert_equal "executor", @agent.placement
    assert_equal @profile.model, @agent.model
    @profile.placement = "host"
    assert_raises(Lemans::ConfigError) { ClaudeCodeAgent.new(profile: @profile) }
  end

  def test_session_isolation_and_recording
    @environment.stream = JSON.generate(type: "result", subtype: "success", usage: { input_tokens: 17 })
    response = @agent.run(@task, @environment)

    args = Shellwords.split(@environment.commands.last)
    assert_equal "", args.fetch(args.index("--setting-sources") + 1)
    settings = JSON.parse(args.fetch(args.index("--settings") + 1))
    sandbox = settings.fetch("sandbox")
    assert_equal [ true, true, false ], sandbox.values_at("enabled", "failIfUnavailable", "allowUnsandboxedCommands")
    assert_nil sandbox["credentials"]
    assert settings.dig("permissions", "blockWritesOutsideWorkingDirectories")

    assert_equal :completed, response.outcome.status
    assert_equal 17, response.usage.input_tokens
    assert_equal @environment.stream, response.artifacts.fetch("claude.jsonl")
    assert_equal @environment.stream, response.raw_result
    refute_includes @environment.commands.last, "--strict-mcp-config"
    refute_includes @environment.commands.last, "disposable-claude-test-key"
    assert_equal "disposable-claude-test-key", @environment.last_exec_env["ANTHROPIC_API_KEY"]
    refute @environment.last_exec_env.key?("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB")
  end

  def test_incomplete_stream
    @environment.stream = JSON.generate(type: "system", subtype: "init")
    @environment.diagnostic = "sandbox unavailable"
    @environment.status = 1
    response = @agent.run(@task, @environment)

    assert_includes response.error, @environment.diagnostic
    assert_equal @environment.stream, response.artifacts.fetch("claude.jsonl")

    @environment.status = 124
    response = @agent.run(@task, @environment)
    assert_equal :agent_timeout, response.outcome.status
    assert_equal @environment.stream, response.artifacts.fetch("claude.jsonl")
  end
end
