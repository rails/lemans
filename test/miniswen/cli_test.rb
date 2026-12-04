# frozen_string_literal: true

require_relative "../test_helper"
require "miniswen/cli"
require "miniswen/testing"
require "stringio"
require "tmpdir"
require "json"

class MiniswenCLITest < Minitest::Test
  include Miniswen::Testing

  def build_reporter(**)
    output = StringIO.new
    [ Miniswen::CLI::Reporter.new(output, **), output ]
  end

  def test_renders_messages_as_readable_agent_blocks
    reporter, output = build_reporter(tool_output: true)

    reporter.on_message(role: "assistant", content: "I will inspect the code.\nThen I will fix it.")
    reporter.on_tool_call(name: "bash", arguments: { "command" => "ls -la" })
    reporter.on_message(role: "tool", content: "Exit code: 0\n\nREADME.md")

    expected = "● I will inspect the code.\n  Then I will fix it.\n  $ ls -la\n" \
               "↳ Exit code: 0\n  \n  README.md\n"
    assert_equal expected, output.string
  end

  def test_shows_only_the_exit_status_of_tool_calls_by_default
    reporter, output = build_reporter

    reporter.on_tool_call(name: "bash", arguments: { "command" => "ls -la" })
    reporter.on_message(role: "tool", content: "Exit code: 0\n\nREADME.md", observation: { exit_code: 0, output: "README.md" })
    reporter.on_message(role: "tool", content: "Exit code: 2\n\nboom", observation: { exit_code: 2, output: "boom\n" })

    assert_equal "  $ ls -la\n↳ ok\n! not ok: exit 2\n  boom\n", output.string
  end

  def test_truncates_large_tool_output_in_normal_mode
    reporter, output = build_reporter(tool_output: true)
    content = "Exit code: 0\n\n#{"a" * 2_000}"

    reporter.on_message(role: "tool", content: content)

    refute_includes output.string, "a" * 1_001
    assert_includes output.string, "characters omitted"
    assert_operator output.string.length, :<, content.length
  end

  def test_keeps_large_tool_output_in_verbose_mode
    output = StringIO.new
    reporter = Miniswen::CLI::Reporter.new(output, verbose: true)
    content = "Exit code: 0\n\n#{"a" * 2_000}"

    reporter.on_message(role: "tool", content: content)

    assert_includes output.string, "a" * 2_000
  end

  def test_does_not_emit_empty_messages_or_commands
    reporter, output = build_reporter

    reporter.on_message(role: "assistant", content: "")
    reporter.on_tool_call(arguments: {})

    assert_empty output.string
  end

  def test_falls_back_to_thinking_when_content_is_empty
    reporter, output = build_reporter

    reporter.on_message(role: "assistant", content: "", thinking: "Let me look around.")
    reporter.on_message(role: "assistant", content: "Fixing it.", thinking: "The bug is in foo.")

    assert_equal "∴ Let me look around.\n● Fixing it.\n", output.string
  end

  def test_hides_thinking_when_reasoning_is_off
    reporter, output = build_reporter(reasoning: false)

    reporter.on_message(role: "assistant", content: "", thinking: "Let me look around.")
    reporter.on_message(role: "assistant", content: "Fixing it.", thinking: "The bug is in foo.")

    assert_equal "● Fixing it.\n", output.string
  end

  def test_shows_thinking_alongside_content_in_verbose_mode
    output = StringIO.new
    reporter = Miniswen::CLI::Reporter.new(output, verbose: true)

    reporter.on_message(role: "assistant", content: "Fixing it.", thinking: "The bug is in foo.")

    assert_equal "∴ The bug is in foo.\n● Fixing it.\n", output.string
  end

  def test_prints_a_summary_to_the_reporter_output
    reporter, output = build_reporter
    result = Struct.new(:messages, :steps, :cost_usd).new([ { content: "Done" } ], 2, 0.15)

    reporter.print_summary(result)

    assert_equal "● Done\n↳ steps=2 · cost=$0.15\n", output.string
  end

  def test_prints_failures_to_the_reporter_output
    reporter, output = build_reporter
    result = Struct.new(:status).new("max_steps")

    reporter.print_failure(result)

    assert_equal "! Miniswen failed: max_steps\n", output.string
  end

  def test_styles_summary_and_failure_like_other_reporter_blocks_on_a_tty
    io = StringIO.new
    io.define_singleton_method(:tty?) { true }
    reporter = Miniswen::CLI::Reporter.new(io)
    result = Struct.new(:messages, :steps, :cost_usd).new([ { content: "Done" } ], 2, 0.15)

    reporter.print_summary(result)
    reporter.print_failure(Struct.new(:status).new("max_steps"))

    assert_equal "\e[36m●\e[0m \e[36mDone\e[0m\n" \
                 "\e[90m↳\e[0m \e[90msteps=2 · cost=$0.15\e[0m\n" \
                 "\e[33m!\e[0m \e[33mMiniswen failed: max_steps\e[0m\n", io.string
  end

  def test_uses_ansi_colors_only_for_a_tty
    io = StringIO.new
    io.define_singleton_method(:tty?) { true }
    Miniswen::CLI::Reporter.new(io).on_message(role: "assistant", content: "done")

    assert_includes io.string, "\e[36m●\e[0m"
    assert_includes io.string, "\e[36mdone\e[0m"
  end

  def parse(*argv)
    original = ARGV.dup
    ARGV.replace(argv)
    cli = Miniswen::CLI.new
    cli.send(:parse_args!)
    cli
  ensure
    ARGV.replace(original)
  end

  def test_parses_the_remote_run_switches
    cli = parse("-q", "--no-refresh-registry", "--results-path=/tmp/result.json",
                "--atif-path=/tmp/trajectory.json", "--max-output-tokens=32768", "--workdir=/app", "--allow-hosts=index.rubygems.org,rubygems.org", "-m", "ollama/x", "-p", "task")

    assert cli.instance_variable_get(:@quiet)
    assert cli.instance_variable_get(:@skip_registry_refresh)
    assert_equal "/tmp/result.json", cli.instance_variable_get(:@results_path)
    assert_equal "/tmp/trajectory.json", cli.instance_variable_get(:@atif_path)
    assert_equal 32_768, cli.options[:max_output_tokens]
    assert_equal "/app", cli.instance_variable_get(:@workdir)
    assert_equal %w[index.rubygems.org rubygems.org], cli.instance_variable_get(:@allowed_hosts)
  end

  def test_jail_cannot_be_overridden_by_docker
    error = assert_raises(RuntimeError) { parse("--jail", "--docker=c", "-m", "test", "-p", "task") }

    assert_equal "--docker and --jail are mutually exclusive", error.message
  end

  def test_write_atif_produces_a_trajectory_document
    Dir.mktmpdir do |dir|
      path = File.join(dir, "trajectory.json")
      cli = parse("--atif-path=#{path}", "-m", "test", "-p", "task")
      result = Miniswen::Agent::Result.from_h(
        status: "submitted", submission: "done", steps: 1,
        messages: [ { role: "assistant", content: "ok", metrics: { prompt_tokens: 1 } } ],
        cost_source: nil, input_tokens: 1, output_tokens: 1, cached_tokens: 0, thinking_tokens: 0, cost_usd: 0.0
      )
      cli.send(:write_atif, result)

      trajectory = JSON.parse(File.read(path))

      assert_equal "ATIF-v1.7", trajectory["schema_version"]
      assert_equal "test", trajectory.dig("agent", "model_name")
    end
  end

  def test_refresh_registry_needs_no_model_or_prompt
    cli = parse("--refresh-registry")

    assert cli.instance_variable_get(:@refresh_registry)
  end

  def run_cli(*argv)
    original = ARGV.dup
    ARGV.replace(argv)
    Miniswen::CLI.new.run
  ensure
    ARGV.replace(original)
  end

  def test_a_docker_run_exits_cleanly
    Dir.mktmpdir do |dir|
      assert_raises(RubyLLM::Test::Errors::NoResponseProvidedError) do
        run_cli("-q", "--no-refresh-registry", "--docker", "c", "--results-path=#{dir}/result.json", "-m", "test", "-p", "task")
      end
    end
  end

  def test_jail_rejects_workdir_overlapping_the_runner
    skip "needs Linux" unless RUBY_PLATFORM.include?("linux")

    lib = File.expand_path("../../lib", __dir__)
    [ File.dirname(lib), lib, File.join(lib, "miniswen") ].each do |workdir|
      error = assert_raises(Miniswen::InfrastructureError) do
        run_cli("--jail", "--no-refresh-registry", "--workdir", workdir, "-m", "test", "-p", "task")
      end
      assert_equal "jail workdir overlaps the runner: #{lib}", error.message
    end
  end

  def test_jail_rejects_workdirs_on_private_mounts
    skip "needs Linux" unless RUBY_PLATFORM.include?("linux")

    Dir.mktmpdir("workdir", "/tmp") do |nested|
      [ "/tmp", "/run", "/root", "/dev/shm", nested ].each do |workdir|
        error = assert_raises(Miniswen::InfrastructureError) do
          run_cli("--jail", "--no-refresh-registry", "--workdir", workdir, "-m", "test", "-p", "task")
        end
        assert_equal "jail workdir is inside a private mount: #{workdir}", error.message
      end
    end
  end

  def test_jail_rejects_artifacts_in_the_workdir
    skip "needs Linux" unless RUBY_PLATFORM.include?("linux")

    Dir.mktmpdir("miniswen", "/var/tmp") do |dir|
      workdir = File.join(dir, "app")
      Dir.mkdir(workdir)
      history = File.join(dir, "history.json")
      File.write(File.join(workdir, "history.json"), "{}")
      File.symlink(File.join(workdir, "history.json"), history)
      future = File.join(dir, "future.json")
      File.symlink(File.join(workdir, "future.json"), future)

      [ [ "--results-path", workdir ], [ "--atif-path", "new/trajectory.json" ],
        [ "--results-path", future ], [ "--continue-from", history ] ].each do |flag, path|
        error = assert_raises(Miniswen::InfrastructureError) do
          run_cli("--jail", "--no-refresh-registry", "--workdir", workdir, "-m", "test", "-p", "task", flag, path)
        end
        assert_equal "protected path inside jail workdir: #{File.expand_path(path, workdir)}", error.message
      end
    end
  end

  def test_jailed_run_writes_artifacts_beside_the_workdir
    skip "needs root" unless Process.uid.zero?

    Dir.mktmpdir("miniswen", "/var/tmp") do |dir|
      workdir = File.join(dir, "app")
      Dir.mkdir(workdir)
      results = File.join(dir, "app-results.json")
      atif = File.join(dir, "app-trajectory.json")
      stub_llm(SUBMIT)

      run_cli("-q", "--jail", "--no-refresh-registry", "--workdir", workdir, "-m", "test", "-p", "task",
              "--results-path", results, "--atif-path", atif)

      assert_equal "submitted", JSON.parse(File.read(results)).fetch("status")
      assert_equal "ATIF-v1.7", JSON.parse(File.read(atif)).fetch("schema_version")
    end
  end

  def test_jail_masks_existing_artifacts_during_recovery
    skip "needs root" unless Process.uid.zero?

    Dir.mktmpdir("miniswen", "/var/tmp") do |dir|
      workdir = File.join(dir, "app")
      Dir.mkdir(workdir)
      results = File.join(dir, "old result.json")
      atif = File.join(dir, "trajectory.json")
      history = File.join(dir, "history.json")
      link = File.join(dir, "continue.json")
      File.write(results, "old result")
      File.write(atif, "old trajectory")
      previous = JSON.generate(steps: 3, messages: [ { role: "user", content: "resume task" } ])
      File.write(history, previous)
      File.symlink(history, link)
      File.write(File.join(dir, "neighbor"), "visible")
      stub_llm(<<~SH)
        set -eu
        for path in #{Shellwords.join([ results, atif, history, link ])}; do
          test -f "$path" && test ! -s "$path" && test ! -w "$path" || exit 1
        done
        test "$(cat ../neighbor)" = visible
        echo #{Miniswen::Agent::SUBMIT_MARKER}
      SH

      run_cli("-q", "--jail", "--no-refresh-registry", "--workdir", workdir, "-m", "test",
              "--continue-from", link, "--results-path", results, "--atif-path", atif)

      assert_equal 4, JSON.parse(File.read(results)).fetch("steps")
      assert_equal "ATIF-v1.7", JSON.parse(File.read(atif)).fetch("schema_version")
      assert_equal previous, File.read(history)
    end
  end

  def test_jail_rejects_artifacts_with_multiple_hard_links
    skip "needs Linux" unless RUBY_PLATFORM.include?("linux")

    Dir.mktmpdir("miniswen", "/var/tmp") do |dir|
      workdir = File.join(dir, "app")
      Dir.mkdir(workdir)
      result = File.join(dir, "result")
      File.write(result, "previous run")
      File.link(result, File.join(workdir, "alias"))

      error = assert_raises(Miniswen::InfrastructureError) do
        run_cli("--jail", "--no-refresh-registry", "--workdir", workdir, "-m", "test", "-p", "task", "--results-path", result)
      end
      assert_equal "cannot hide hard-linked artifact: #{result}", error.message
    end
  end

  def test_a_crashed_run_still_writes_the_results_and_trajectory_files
    Dir.mktmpdir do |dir|
      results = File.join(dir, "result.json")
      atif = File.join(dir, "trajectory.json")

      assert_raises(RubyLLM::Test::Errors::NoResponseProvidedError) do
        run_cli("-q", "--no-refresh-registry", "--results-path=#{results}",
                "--atif-path=#{atif}", "-m", "test", "-p", "task")
      end

      payload = JSON.parse(File.read(results))

      assert_equal "error", payload["status"]
      assert_includes payload["error"], "NoResponseProvidedError"
      assert_equal "system", payload.dig("messages", 0, "role")

      trajectory = JSON.parse(File.read(atif))

      assert_equal "error", trajectory.dig("extra", "status")
      assert_includes trajectory.dig("extra", "error"), "NoResponseProvidedError"
    end
  end
end
