# frozen_string_literal: true

require "test_helper"
require_relative "../../../examples/daytona"

class ShellTest < Minitest::Test
  def test_exec_with_env_and_inline_output
    toolbox = ScriptedToolbox.new(
      { "id" => "p1", "state" => "terminal", "reason" => "exited", "exitCode" => 3,
        "logs" => { "frames" => [ { "channel" => "stdout", "data" => "out" }, { "channel" => "setup", "data" => "metadata" },
                                   { "channel" => "stderr", "data" => "err" } ], "eof" => true } }
    )
    shell = Lemans::Environments::Daytona::Shell.new(toolbox)
    command = "printf '%s' \"$VAR\"\nexit 3"
    env = { "VAR" => "spaces\nand 'quotes'" }

    result = shell.exec(command, timeout: 1.5, env:)
    assert_equal [ 3, "outerr", command ], [ result.exit_code, result.output, result.command ]
    method, path, options = toolbox.requests.fetch(0)
    assert_equal [ :post, "processes" ], [ method, path ]
    assert_equal [ [ "bash", "-c", command ], env, 1500 ], options[:body].values_at(:argv, :env, :timeoutMs)
    assert_raises(Lemans::ConfigError) { shell.exec("true", timeout: 1, env: { "A=B" => "x" }) }
    assert_equal 1, toolbox.requests.size
  end

  def test_long_command_wait_and_paginated_output
    first_page = "x" * 200_000
    toolbox = ScriptedToolbox.new(
      { "id" => "p1", "state" => "running", "logs" => { "frames" => [], "eof" => false } },
      { "reason" => "timed_out" }, { "state" => "running" }, { "reason" => "exited", "exitCode" => 0 },
      { "frames" => [ { "channel" => "stdout", "data" => first_page } ], "nextCursor" => "next", "eof" => false },
      { "frames" => [ { "channel" => "stderr", "data" => "last" } ], "eof" => true }
    )
    shell = Lemans::Environments::Daytona::Shell.new(toolbox)
    result = shell.exec("make", timeout: 600)

    assert_equal [ 0, first_page + "last" ], [ result.exit_code, result.output ]
    assert_equal [ :post, :get, :get, :get, :get, :get ], toolbox.requests.map(&:first)
    assert_equal %w[processes processes/p1/wait processes/p1 processes/p1/wait processes/p1/logs processes/p1/logs], toolbox.requests.map { it[1] }
    assert_equal({ cursor: "next" }, toolbox.requests.last[2][:params])
  end

  def test_execution_timeout
    toolbox = ScriptedToolbox.new(
      { "id" => "p1", "state" => "running" }, { "reason" => "timed_out" },
      { "state" => "terminal", "reason" => "timed_out", "exitCode" => 137 },
      { "frames" => [], "eof" => true }
    )
    result = Lemans::Environments::Daytona::Shell.new(toolbox).exec("sleep 100", timeout: 1)

    assert_equal 124, result.exit_code
    assert_includes result.output, "timed out after 1 seconds"
  end

  class ScriptedToolbox
    Response = Struct.new(:body)
    attr_reader :requests

    def initialize(*responses)
      @responses = responses
      @requests = []
    end

    def request(method, path, **options)
      @requests << [ method, path, options ]
      Response.new(@responses.shift || raise("unexpected #{method} #{path}"))
    end
  end
end
