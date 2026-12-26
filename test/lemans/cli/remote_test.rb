# frozen_string_literal: true

require "test_helper"
require "open3"
require "thor"

class LemansRemoteTest < Minitest::Test
  include BenchFixture

  COMMAND = File.expand_path("../../../exe/lemans-remote", __dir__)

  def test_requires_keep_bundled_helpers
    Thor.stub(:start, nil) { load COMMAND }
    plugins = %w[codex claude-code antigravity].map { File.join(LemansRemote::ROOT, "examples", "#{it}.rb") }
    paths = LemansRemote.require_args(plugins + [ "/custom/plugin.rb" ]).each_slice(2).map(&:last)

    assert_equal [ "/opt/lemans/examples/codex.rb", "/opt/lemans/examples/claude-code.rb",
                   "/opt/lemans/examples/antigravity.rb", "/tmp/lemans-remote-requires/plugin.rb" ], paths
    assert_equal "/tmp/lemans-remote-requires/codex.rb", LemansRemote.remote_require("/custom/examples/codex.rb")
  end

  def test_gem_launcher
    out, err, status = Open3.capture3(RbConfig.ruby, "-e", "load ARGV.shift", COMMAND, "--help")

    assert_predicate status, :success?, err
    assert_includes out, "provision"
  end

  def test_run_needs_a_model
    with_task_dir("sample") do |task_dir|
      bench = task_dir.parent
      bench.join("bench.yml").write("tasks: .\n")

      assert_equal "lemans-remote: specify --model (or agent.model in bench.yml)", run_error(bench)

      # Complete runs get as far as the missing credentials
      assert_includes run_error(bench, "--model", "m"), "DAYTONA_API_KEY"
      assert_includes run_error(bench, "--args=-k 2 --model=m"), "DAYTONA_API_KEY"
    end
  end

  private

  def run_error(bench, *flags)
    env = ENV.keys.grep(/\ADAYTONA_/).to_h { [ it, nil ] }
    _, err, status = Open3.capture3(env, RbConfig.ruby, COMMAND, "run", "--bench", bench.to_s, *flags)
    refute_predicate status, :success?
    err.strip
  end
end
