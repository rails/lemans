# frozen_string_literal: true

require "test_helper"
require "yaml"

class TrialVerifierTest < Minitest::Test
  include BenchFixture

  # A bench root with shared verification files, borrowing the fixture's
  # profile and tasks: only the verification/ convention is under test.
  def in_corpus_with_verification
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("verification").mkpath
      root.join("verification/verify").write("#!/usr/bin/env ruby\nputs :graded\n")
      root.join("verification/test.sh").write("echo bench copy\n")

      contents = YAML.safe_load_file(BenchFixture::ROOT.join("bench.yml"), aliases: true)
      contents["tasks"] = BenchFixture::ROOT.join("tasks").to_s
      root.join("bench.yml").write(YAML.dump(contents))
      yield Lemans::Config.load_file(root.to_s), root
    end
  end

  # The one sandbox of the trial: running the verifier command plants a reward
  # and a check log, the way a real test.sh would.
  def sandbox(reward: "1", **)
    TestEnvironment.new(on_command: lambda { |files|
      files["/logs/verifier/reward.txt"] = reward
      files["/logs/verifier/checks.txt"] = "the checks ran"
    }, **)
  end

  def build_verifier(task, env)
    patch = Lemans::Trial::Patch.new(task, env)
    patch.seal!
    Lemans::Trial::Verifier.new(task, env, patch)
  end

  def verify(env, config: load_config, evidence: {})
    verifier = build_verifier(load_task(config), env)
    verification = verifier.verify! do |file, path|
      evidence[path] = file.read
    end
    [ verification, evidence ]
  end

  def test_it_verifies_with_freshly_uploaded_tests
    env = sandbox(reward: "1")
    env.define_singleton_method(:start) { raise "sandbox already started" }

    verification, evidence = verify(env)

    assert_in_delta 1.0, verification.reward
    assert_equal "the suite ran", evidence.fetch("verifier.log")
    # The tests arrived only at verification time, after a wipe of anything
    # the agent may have planted at /tests.
    assert_includes env.commands, "rm -rf /tests && mkdir -p /tests"
    # The command ran from the workdir with /tests on the LOAD_PATH; the
    # reporter loads only when a command says -report-lemans.
    command = env.commands.find { it.start_with?("cd /app && ") }

    assert_includes command, %(export RUBYOPT="${RUBYOPT:+$RUBYOPT }-I/tests")
    assert_includes command, "&& ( "
    assert_includes env.uploads.map(&:last), "/tests/test.sh"
    assert_includes env.uploads.map(&:last), "/tests/eport-lemans.rb"
    # The evidence came out through the collector; the sandbox is the trial's
    # to stop, not ours.
    assert_equal "the checks ran", evidence["checks.txt"]
    refute_predicate env, :stopped
  end

  def test_large_log_is_saved_before_grading
    task = load_task
    expected = "first\n" + "one line\n" * 25_000 + "last\n"
    [ "1", "invalid" ].each do |reward|
      env = sandbox(reward:)
      env.define_singleton_method(:exec) do |command, **options|
        result = super(command, **options)
        next result unless command.include?("export RUBYOPT=")

        Lemans::Environment::ExecResult.capture(command) do |buffer|
          buffer.write(expected)
          result.exit_code
        end
      end
      Dir.mktmpdir do |dir|
        store = Lemans::Stores::FS.new(dir)
        result = Lemans::Result.from_task(task, model: "test", agent: "oracle")
        collector = ->(io, path) { store.save_artifact(result, io, path:) }
        verifier = build_verifier(task, env)
        if reward == "invalid"
          error = assert_raises(Lemans::VerifierError) { verifier.verify!(&collector) }
          assert_includes error.message, "not a reward"
        else
          verification = verifier.verify!(&collector)
          assert_equal 1.0, verification.reward
        end

        assert_equal expected, store.read_artifact(result, "verifier.log")
      end
    end
  end

  def test_corpus_verification_files_ship_with_the_tests_and_the_task_wins_collisions
    in_corpus_with_verification do |config, root|
      env = sandbox(reward: "1")
      verify(env, config:)

      uploaded = env.uploads.to_h { |local, remote| [ remote, local ] }

      assert_equal root.join("verification/verify").to_s, uploaded["/tests/verify"]
      # The task ships its own test.sh; the bench copy must not shadow it.
      assert_equal BenchFixture::ROOT.join("tasks/hello-world/tests/test.sh").to_s, uploaded["/tests/test.sh"]
      assert_includes env.commands, "chmod +x /tests/verify"
      # The shared files grade every trial, so the verifier owns their listing.
      assert_includes config.verifier.files.map(&:last), "verify"
    end
  end

  def test_a_wipe_that_fails_invalidates_the_trial_instead_of_trusting_a_stale_reward
    assert_raises(Lemans::VerifierError) { verify(sandbox(refuses: /\Arm -f /)) }
  end

  def test_without_a_reward_file_a_clean_exit_is_full_marks
    silent = TestEnvironment.new(on_command: ->(files) { files["/logs/verifier/checks.txt"] = "ran" })
    verification, = verify(silent)

    assert_in_delta 1.0, verification.reward
  end

  def test_without_a_reward_file_a_failing_exit_is_zero
    verification, = verify(TestEnvironment.new(refuses: /test\.sh/))

    assert_in_delta 0.0, verification.reward
  end

  def test_recorded_failures_outweigh_a_clean_exit
    failing = JSON.generate(checks: { "T#test_b" => "fail" }, failures: [ "T#test_b" ])
    verification, = verify(TestEnvironment.new(files: { "/logs/verifier/checks.json" => failing }))

    assert_in_delta 0.0, verification.reward
  end

  def test_base_reward
    verify_with = lambda do |reward, base_reward, extra = "pass"|
      checks = { checks: { "T#test_a" => extra, "T#test_b" => "fail (allowed)" },
                 grading: { base_reward:, points: { "T#test_a" => 3, "T#test_b" => 1 } } }
      verify(sandbox(reward:, files: { "/logs/verifier/checks.json" => JSON.generate(checks) })).first.reward
    end

    assert_in_delta 0.9, verify_with.("1", 0.6)
    assert_in_delta 0.6, verify_with.("1", 0.6, "fail (allowed)")
    assert_in_delta 0.0, verify_with.("0", 0.6)

    [ 0, 0.004, 1.5 ].each do |base_reward|
      error = assert_raises(Lemans::VerifierError) { verify_with.("1", base_reward) }

      assert_equal "base_reward #{base_reward} must be between 0.01 and 1", error.message
    end
  end

  def test_a_crash_exit_fails_closed_instead_of_reading_as_zero
    error = assert_raises(Lemans::VerifierError) { verify(TestEnvironment.new(crashes: /test\.sh/)) }

    assert_includes error.message, "exited 2"
  end

  def test_restore_runs_after_setup_and_before_preverify
    config = load_config
    config.verifier.setup.commands = [ "prepare_verifier" ]
    config.verifier.restore_paths = [ "bin" ]
    config.verifier.preverify = "ruby -report-lemans bin/rails test"
    env = sandbox
    verify(env, config:)

    restore = env.commands.index { it.include?("checkout") }
    command = env.commands.find { it.include?("export RUBYOPT=") }

    assert_operator env.commands.index("prepare_verifier"), :<, restore
    assert_operator restore, :<, env.commands.index(command)
    assert_includes command, "( ruby -report-lemans bin/rails test ) && ( "
  end

  def test_a_reward_that_exists_but_cannot_be_read_fails_closed
    error = assert_raises(Lemans::VerifierError) { verify(sandbox(reward: "0.5", refuses: /\Acat /)) }

    assert_includes error.message, "could not read"
  end

  def test_a_verifier_error_passes_through_without_being_rewrapped
    error = assert_raises(Lemans::VerifierError) { verify(sandbox(reward: "2.5")) }

    # A nil cause proves the salvage rescue re-raised the original error
    # instead of wrapping a VerifierError in another VerifierError.
    assert_nil error.cause
  end

  def test_a_reward_that_is_not_a_number_fails_closed
    error = assert_raises(Lemans::VerifierError) { verify(sandbox(reward: "banana")) }

    assert_includes error.message, "not a reward"
  end

  def test_a_reward_outside_the_range_fails_closed
    assert_raises(Lemans::VerifierError) { verify(sandbox(reward: "2.5")) }
  end

  def test_an_evidence_file_that_escapes_its_directory_is_refused
    hostile = sandbox(reward: "1")
    hostile.files["/logs/verifier/../../etc/passwd"] = "oops"

    error = assert_raises(Lemans::VerifierError) { verify(hostile) }

    assert_includes error.message, "escapes"
  end

  def test_a_sandbox_that_dies_while_verifying_is_a_verifier_error
    evidence = {}
    error = assert_raises(Lemans::VerifierError) { verify(sandbox(fails: /test\.sh/), evidence:) }

    assert_includes error.message, "went away"
    assert_equal "the checks ran", evidence["checks.txt"]
  end
end
