# frozen_string_literal: true

require "test_helper"
require "open3"

class LemansRemoteTest < Minitest::Test
  include BenchFixture

  COMMAND = File.expand_path("../../../exe/lemans-remote", __dir__)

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
