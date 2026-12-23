# frozen_string_literal: true

require "test_helper"
require "open3"
require "thor"

class LemansRemoteTest < Minitest::Test
  include BenchFixture

  COMMAND = File.expand_path("../../../exe/lemans-remote", __dir__)

  Thor.stub(:start, nil) { load COMMAND }

  def test_requires_keep_bundled_helpers
    plugins = %w[codex claude-code antigravity].map { File.join(LemansRemote::ROOT, "examples", "#{it}.rb") }
    paths = LemansRemote.require_args(plugins + [ "/custom/plugin.rb" ]).each_slice(2).map(&:last)

    assert_equal [ "/opt/lemans/examples/codex.rb", "/opt/lemans/examples/claude-code.rb",
                   "/opt/lemans/examples/antigravity.rb", "/tmp/lemans-remote-requires/plugin.rb" ], paths
    assert_equal "/tmp/lemans-remote-requires/codex.rb", LemansRemote.remote_require("/custom/examples/codex.rb")
  end

  def test_archive_keeps_the_experiment_and_shared_tasks
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      FileUtils.cp_r(BenchFixture::ROOT, root.join("base"))
      FileUtils.cp_r(root.join("base/tasks/hello-world"), root.join("base/tasks/skip"))
      root.join("experiments").mkpath
      root.join("experiments/guidance.md").write("Guidance")
      file = root.join("experiments/rails.yml")
      file.write("inherit_from: ../base/bench.yml\nname: rails\nsetup: { files: [guidance.md] }\n")
      root.join("unrelated").write("private")
      bench = Lemans::Config.load_file(file)
      archive = LemansRemote::BenchArchive.new(bench:, selected_tasks: [ "hello-world" ])
      archive.pack(to: root.join("bench.tgz").to_s)
      unpacked = root.join("unpacked")
      unpacked.mkpath
      assert system("tar", "-xzf", root.join("bench.tgz").to_s, "-C", unpacked.to_s)
      copy = Lemans::Config.load_file(unpacked.join(archive.config_path))

      assert_equal "rails", copy.name
      assert_equal [ "hello-world" ], copy.tasks.map(&:name)
      assert_equal "Guidance", copy.setup.files.first.first.read
      refute_predicate unpacked.join("unrelated"), :exist?
    end
  end

  def test_gem_launcher
    out, err, status = Open3.capture3(RbConfig.ruby, "-e", "load ARGV.shift", COMMAND, "--help")

    assert_predicate status, :success?, err
    assert_includes out, "provision"
  end

  def test_retry_only_the_selected_bench
    Dir.mktmpdir do |dir|
      store = Lemans::Stores::FS.new(dir)
      [ nil, "baseline", "toolbox" ].each do |bench|
        result = Lemans::Result.from_task(load_task, bench:)
        store.save(result.failed!(:environment_error, "sandbox lost"))
      end

      planner = LemansRemote::RetryPlanner.new(dir, bench: "toolbox")

      assert_equal 1, planner.invalid_attempts
      assert_equal "toolbox", Lemans::Stores::FS.new(planner.groups.first.dirs.first).fetch.first.bench
    end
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
