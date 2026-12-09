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
      verifier, checked, snapshot = sandbox_patch(Pathname(dir).join("verifier"))
      snapshot.capture!
      store = TestStore.new
      result = Lemans::Result.from_task(load_task, model: "test", agent: "test")

      work.join("test [old]/one").binwrite("agent edit\x00".b)
      work.join("config.rb").write("agent config")
      agent.collect!(result, store, path: "agent.1.patch")
      agent.savepoint!
      work.join("test [old]/one").rename(work.join("released"))
      work.join("old").rename(work.join("test [old]/two"))
      agent.collect!(result, store, path: "agent.2.patch")
      agent.compile!(result, store)
      assert_includes store.files.fetch("agent.2.patch"), "rename from"

      verifier.replay!([ store.files.fetch("agent.1.patch") ])
      checked.join("config.rb").write("verifier setup")
      snapshot.restore!
      assert_equal "baseline", checked.join("test [old]/one").read
      assert_equal "config", checked.join("config.rb").read
      assert_equal "old file", checked.join("old").read
      verifier.restore!
      verifier.replay!([ store.files.fetch("agent.2.patch") ])
      rebuilt = TestStore.new
      verifier.compile!(result, rebuilt)
      snapshot.restore!

      assert_equal store.files.fetch("agent.patch"), rebuilt.files.fetch("agent.patch")
      assert_equal "agent edit\x00".b, checked.join("released").binread
      assert_equal "baseline", checked.join("test [old]/one").read
      refute_predicate checked.join("test [old]/two"), :exist?
      refute_predicate checked.join("old"), :exist?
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
    task.verifier.restore_paths = [ "./test [old]/", "config.rb" ]
    env = TestGitEnvironment.new(root)
    patch = Lemans::Trial::Patch.new(task, env)
    patch.seal!
    [ patch, work, Lemans::Trial::Snapshot.new(task, env) ]
  end
end
