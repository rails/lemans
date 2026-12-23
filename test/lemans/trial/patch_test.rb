# frozen_string_literal: true

require "test_helper"
require "open3"

class TrialPatchTest < Minitest::Test
  include BenchFixture

  class TestGitEnvironment < Lemans::Environment
    def initialize(root) = @root = root

    def exec(command, timeout:)
      output, status = Open3.capture2e("sh", "-c", command.gsub(Lemans::Trial::Patch::GIT_DIR, Shellwords.escape(@root.join("git").to_s)))
      Lemans::Environment::ExecResult.new(command:, output:, exit_code: status.exitstatus, duration: 0)
    end

    def upload(local, remote) = FileUtils.cp(local, @root.join("git", File.basename(remote)))
    def download(remote, local) = FileUtils.cp(@root.join("git", File.basename(remote)), local)
  end

  def test_incremental_submissions_with_restore_paths
    Dir.mktmpdir do |dir|
      agent, work = sandbox_patch(Pathname(dir).join("agent"))
      verifier, checked = sandbox_patch(Pathname(dir).join("verifier"))
      restore_paths = [ "./test [old]/", "config.rb" ]

      work.join("test [old]/one").binwrite("agent edit\x00".b)
      work.join("config.rb").write("agent config")
      first = agent.collect!
      agent.savepoint!
      work.join("test [old]/one").rename(work.join("released"))
      work.join("old").rename(work.join("test [old]/two"))
      second = agent.collect!
      combined = agent.compile!
      assert_includes second, "rename from"

      verifier.replay!([ first ])
      checked.join("config.rb").write("verifier setup")
      verifier.restore_baseline!(restore_paths)
      assert_equal "baseline", checked.join("test [old]/one").read
      assert_equal "config", checked.join("config.rb").read
      assert_equal "old file", checked.join("old").read
      verifier.restore!
      verifier.replay!([ second ])
      rebuilt = verifier.compile!
      verifier.restore_baseline!(restore_paths)

      assert_equal combined, rebuilt
      assert_equal "agent edit\x00".b, checked.join("released").binread
      assert_equal "baseline", checked.join("test [old]/one").read
      refute_predicate checked.join("test [old]/two"), :exist?
      refute_predicate checked.join("old"), :exist?
    end
  end

  def test_baseline_failures
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      patch, work = sandbox_patch(root)
      work.join("config.rb").write("agent config")

      patch.restore_baseline!([])
      assert_equal "agent config", work.join("config.rb").read

      # A lost baseline must fail before the wipe
      root.join("git/objects").rmtree
      assert_raises(Lemans::InfrastructureError) { patch.restore_baseline!([ "config.rb" ]) }
      assert_equal "agent config", work.join("config.rb").read

      work.rmtree
      error = assert_raises(Lemans::InfrastructureError) { patch.seal! }
      assert_includes error.message, "could not record the state of #{work}"
    end
  end

  def test_setup_preserves_a_recovered_worktree
    Dir.mktmpdir do |dir|
      patch, work = sandbox_patch(Pathname(dir))
      work.join("config.rb").write("partial solution")
      work.join(".gitignore").write("cache\n")

      assert patch.unchanged? { work.join("cache").write("ignored") }
      refute patch.unchanged? { work.join("AGENTS.md").write("project edit") }
      assert_includes patch.collect!, "partial solution"
    end
  end

  private

  def sandbox_patch(root)
    work = root.join("work")
    work.join("test [old]").mkpath
    work.join("test [old]/one").write("baseline")
    work.join("config.rb").write("config")
    work.join("old").write("old file")
    task = load_task
    task.environment.workdir = work.to_s
    env = TestGitEnvironment.new(root)
    patch = Lemans::Trial::Patch.new(task, env)
    patch.seal!
    [ patch, work ]
  end
end
