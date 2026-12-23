# frozen_string_literal: true

require "test_helper"

class ConfigTest < Minitest::Test
  def load_config = Lemans::Config.load_file(BenchFixture::ROOT.to_s)

  def test_load_file
    config = load_config

    assert_equal 1, config.version
    assert_equal "miniswen", config.agent_name
    assert_equal [ "openrouter/z-ai/glm-5.2" ], config.models
    assert_equal "allowlist", config.environment.network.mode
    assert_equal 2048, config.environment.resources.memory
    assert_equal "allowlist", config.agent.environment.network.mode
    assert_equal "/logs/verifier/reward.txt", config.verifier.reward_path
  end

  def test_defaults
    config = Lemans::Config.new

    assert_equal "miniswen", config.agent_name
    assert_empty config.models
    assert_equal 4, config.concurrency
    assert_equal 1, config.attempts
    assert_empty config.tasks
  end

  def test_backend_precedence
    assert_equal "docker", Lemans::Config.new.backend

    environment = Lemans::Config::Environment.from_config("backend" => "bench-backend")
    config = Lemans::Config.new(environment:)
    assert_equal "bench-backend", config.backend

    config.load_options(backend: "cli-backend")
    assert_equal "cli-backend", config.backend
  end

  def test_remote_revision
    previous = ENV["COMMIT_SHA"]
    [ true, false ].each do |dirty|
      revision = Lemans::Config::Revision.new("abc123", dirty)
      ENV["COMMIT_SHA"] = revision.to_env

      assert_equal revision.as_json, Lemans::Config.new.revision.as_json
    end
    assert_nil Lemans::Config::Revision.new.to_env
  ensure
    ENV["COMMIT_SHA"] = previous
  end

  def test_tasks
    task = load_config.tasks.fetch(0)

    assert_equal "hello-world", task.name
    assert_match(/\A[0-9a-f]{16}\z/, task.digest)
  end

  def test_default_dockerfile
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("environment").mkpath
      root.join("environment/Dockerfile").write("FROM scratch\n")
      root.join("bench.yml").write("version: 1\n")

      config = Lemans::Config.load_file(dir)

      assert_equal root.join("environment/Dockerfile"), config.environment.dockerfile

      root.join("bench.yml").write("environment:\n  image: ruby:3.4\n")
      config = Lemans::Config.load_file(dir)

      assert_nil config.environment.dockerfile

      root.join("bench.yml").write("environment:\n  dockerfile: environment/Dockerfile\n")
      config = Lemans::Config.load_file(dir)

      assert_equal root.join("environment/Dockerfile"), config.environment.dockerfile
    end
  end

  def test_profile_dockerfile_resolution
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("bench.yml").write(<<~YAML)
        environment:
          image: ruby:3.4
          profiles:
            campfire:
              dockerfile: docker/campfire/Dockerfile
            fizzy:
              image: ghcr.io/x/fizzy
      YAML

      config = Lemans::Config.load_file(dir)

      assert_equal root.join("docker/campfire/Dockerfile"), config.environment.profiles["campfire"].dockerfile
      assert_equal "ghcr.io/x/fizzy", config.environment.profiles["fizzy"].image
    end
  end

  def test_inherited_paths_anchor_once
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("fixtures").mkpath
      root.join("fixtures/seed.sql").write("select 1;\n")
      root.join("verification").mkpath
      root.join("bench.yml").write(<<~YAML)
        setup: { files: [fixtures/seed.sql] }
        environment:
          image: ruby:3.4
          profiles:
            campfire:
              dockerfile: docker/campfire/Dockerfile
      YAML
      root.join("docker/campfire").mkpath
      root.join("docker/campfire/Dockerfile").write("FROM scratch\n")
      root.join("tasks/bots/tests").mkpath
      root.join("tasks/bots/tests/test.sh").write("exit 0\n")
      root.join("tasks/bots/instruction.md").write("---\nenvironment: campfire\n---\nGo.\n")
      root.join("tasks/bots/bench.yml").write("verifier: { timeout: 1h }\n")
      root.join("tasks/local/tests").mkpath
      root.join("tasks/local/tests/test.sh").write("exit 0\n")
      root.join("tasks/local/instruction.md").write("Go.\n")
      root.join("tasks/local/environment").mkpath
      root.join("tasks/local/environment/Dockerfile").write("FROM ruby\n")
      root.join("tasks/local/bench.yml").write("verifier: { timeout: 1h }\n")

      config = Lemans::Config.load_file(root.relative_path_from(Pathname.pwd).to_s)
      bots, local = %w[bots local].map { |name| config.tasks.find { it.name == name } }

      assert_equal root, config.root
      assert_equal root.join("docker/campfire/Dockerfile"), bots.config.environment.profiles["campfire"].dockerfile
      assert_equal root.join("docker/campfire/Dockerfile"), bots.environment_image.dockerfile_path
      assert_equal root.join("tasks/local/environment/Dockerfile"), local.config.environment.dockerfile
      assert_equal [ [ root.join("fixtures/seed.sql"), "fixtures/seed.sql" ] ], local.config.setup.files
      assert_equal root.join("verification"), local.config.verifier.verification
    end
  end

  def test_load_options
    config = load_config
    config.load_options(agent: "oracle", model: "test-model", max_output_tokens: 32_768, attempts: 3, concurrency: 2,
                        backend: "shell", bench: ".")

    assert_equal "oracle", config.agent_name
    assert_equal [ "test-model" ], config.models
    assert_equal 32_768, config.agent.max_output_tokens
    assert_equal 3, config.attempts
    assert_equal 2, config.concurrency
    assert_equal "shell", config.backend
  end

  def test_digest
    assert_equal load_config.digest, load_config.digest
    assert_match(/\A[0-9a-f]{16}\z/, load_config.digest)
  end

  def test_named_experiments
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("bench.yml").write("name: baseline\ntasks: cases\nenvironment: { image: ruby }\n")
      task = root.join("cases/hello")
      task.mkpath
      task.join("instruction.md").write("---\nsetup: [task-prep]\n---\nGo.\n")
      task.join("verification_test.rb").write("")
      task.join("bench.yml").write("name: local\nagent: { timeout: 1h }\n")
      experiments = root.join("experiments")
      experiments.mkpath
      experiments.join("bench.yml").write("name: other\n")
      experiments.join("base.yaml").write(<<~YAML)
        inherit_from: ..
        setup: [prepare]
        agent:
          setup: { files: [tool.sh], commands: [install] }
      YAML
      experiments.join("tool.sh").write("exit 0")
      file = experiments.join("toolbox.yml")
      file.write("inherit_from: base.yaml\nname: toolbox\nagent: { setup: { commands: [configure] } }\n")

      config = Lemans::Config.load_file(file)
      config.load_options(agent: "nop")
      trial = config.tasks.fetch(0)

      assert_equal "baseline", config.parent.parent.name
      assert_nil config.parent.name
      assert_equal root.join("cases"), config.tasks_dir
      assert_equal "toolbox", config.name
      assert_equal "hello", trial.name
      assert_equal "toolbox", Lemans::Result.from_task(trial).bench
      assert_equal %w[prepare task-prep], trial.setup.commands
      assert_equal "nop", trial.config.agent.name
      assert_in_delta 3600, trial.config.agent.timeout
      assert_equal [ [ experiments.join("tool.sh"), "tool.sh" ] ], trial.config.agent.setup.files
      assert_equal %w[configure], trial.config.agent.setup.commands
      assert_equal %w[install], config.parent.agent.setup.commands

      file.write("inherit_from: base.yaml\nagent: { setup: [replace] }\n")
      setup = Lemans::Config.load_file(file).agent.setup
      assert_empty setup.files
      assert_equal %w[replace], setup.commands
      file.write("inherit_from: base.yaml\nagent: { setup: ~ }\n")
      assert_empty Lemans::Config.load_file(file).agent.setup
    end
  end

  def test_setup_files_affect_resume
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("bench.yml").write(<<~YAML)
        setup: { files: [project] }
        agent: { setup: { files: [tool] } }
        verifier: { setup: { files: [verify] } }
      YAML
      files = %w[project tool verify].map { root.join(it) }
      files.each { it.write("initial") }
      files.each do |file|
        before = Lemans::Config.load_file(root).digest
        file.write("changed")

        refute_equal before, Lemans::Config.load_file(root).digest
      end
    end
  end

  def test_inherit_from
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("environment").mkpath
      root.join("environment/Dockerfile").write("FROM scratch\n")
      root.join("fixtures").mkpath
      root.join("fixtures/seed.sql").write("select 1;\n")
      root.join("verification").mkpath
      root.join("bench.yml").write(<<~YAML)
        version: 1
        setup: { files: [fixtures/seed.sql], commands: [bin/prep] }
        agent:
          name: miniswen
          model: m
          timeout: 30m
          cost_limit: 5.0
          environment:
            network: { mode: allowlist, hosts: [openrouter.ai] }
        verifier:
          timeout: 10m
      YAML
      stage = root.join("stage-2")
      stage.join("tasks/heavy/tests").mkpath
      stage.join("tasks/heavy/tests/test.sh").write("exit 0\n")
      stage.join("tasks/heavy/instruction.md").write("Go.\n")
      stage.join("bench.yml").write(<<~YAML)
        inherit_from: ../bench.yml
        tasks: tasks
        agent:
          timeout: 2h
          environment:
            network: { hosts: [openrouter.ai, rubygems.org] }
        verifier: { timeout: 1h }
      YAML

      config = Lemans::Config.load_file(stage.to_s)

      assert_equal 1, config.version
      assert_equal "miniswen", config.agent_name
      assert_in_delta 7200, config.agent.timeout
      assert_in_delta 5.0, config.agent.cost_limit
      assert_equal %w[openrouter.ai rubygems.org], config.agent.environment.network.hosts
      assert_in_delta 3600, config.verifier.timeout
      assert_equal [ "heavy" ], config.tasks.map(&:name)
      # The parent's paths come resolved; the tasks are the suite's own.
      assert_equal root.join("environment/Dockerfile"), config.environment.dockerfile
      assert_equal [ [ root.join("fixtures/seed.sql"), "fixtures/seed.sql" ] ], config.setup.files
      assert_equal [ "bin/prep" ], config.setup.commands
      assert_equal root.join("verification"), config.verifier.verification

      # The suite's own conventions win over the inherited ones.
      stage.join("environment").mkpath
      stage.join("environment/Dockerfile").write("FROM ruby\n")
      stage.join("verification").mkpath
      config = Lemans::Config.load_file(stage.to_s)

      assert_equal stage.join("environment/Dockerfile"), config.environment.dockerfile
      assert_equal stage.join("verification"), config.verifier.verification

      # A Dockerfile wins over an image, declared or inherited.
      stage.join("bench.yml").write("inherit_from: ../bench.yml\ntasks: tasks\nenvironment: { image: ruby:3.4 }\n")
      config = Lemans::Config.load_file(stage.to_s)

      assert_equal "ruby:3.4", config.environment.image
      assert_equal stage.join("environment/Dockerfile"), config.environment.dockerfile
      assert_predicate config.tasks.fetch(0).environment_image, :built?

      # An explicit ~ opts out of both the local and the inherited Dockerfile.
      stage.join("bench.yml").write("inherit_from: ../bench.yml\ntasks: tasks\nenvironment: { image: ruby:3.4, dockerfile: ~ }\n")
      config = Lemans::Config.load_file(stage.to_s)

      assert_nil config.environment.dockerfile
      assert_equal "ruby:3.4", config.tasks.fetch(0).environment_image.name
    end
  end

  def test_inherited_network_hosts
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("bench.yml").write(<<~YAML)
        agent: { name: miniswen, model: m, environment: { network: { mode: allowlist, hosts: [openrouter.ai] } } }
        verifier: { environment: { network: { mode: allowlist, hosts: [openrouter.ai] } } }
        environment: { network: { mode: allowlist, hosts: [openrouter.ai] } }
      YAML
      child = root.join("child")
      child.mkpath
      child.join("bench.yml").write(<<~YAML)
        inherit_from: ../bench.yml
        agent: { environment: { network: { mode: public } } }
        verifier: { environment: { network: { mode: none } } }
        environment: { network: { mode: public } }
      YAML
      config = Lemans::Config.load_file(child.to_s)
      policies = [ config.agent.environment, config.verifier.environment, config.environment ].map(&:network)

      assert_equal %w[public none public], policies.map(&:mode)
      assert_equal [ nil ], policies.map(&:hosts).uniq

      child.join("bench.yml").write("inherit_from: ../bench.yml\nagent: { environment: { network: { mode: public, hosts: [a.com] } } }\n")
      assert_raises(Lemans::ConfigError) { Lemans::Config.load_file(child.to_s) }
    end
  end

  def test_a_task_bench_yml_tunes_the_bench_for_that_task
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("environment").mkpath
      root.join("environment/Dockerfile").write("FROM scratch\n")
      root.join("bench.yml").write(<<~YAML)
        instruction_suffix: Follow the project conventions.
        agent:
          name: miniswen
          model: m
          timeout: 30m
          step_limit: 100
          environment:
            network: { mode: allowlist, hosts: [openrouter.ai] }
      YAML
      %w[light heavy].each do |name|
        root.join("tasks/#{name}/tests").mkpath
        root.join("tasks/#{name}/tests/test.sh").write("exit 0\n")
        root.join("tasks/#{name}/instruction.md").write("Go.\n")
      end
      root.join("tasks/heavy/bench.yml").write(<<~YAML)
        agent:
          timeout: 3h
          environment:
            network: { hosts: [openrouter.ai, rubygems.org] }
      YAML

      config = Lemans::Config.load_file(dir)
      heavy, light = config.tasks.partition { it.name == "heavy" }.map(&:first)

      assert_same config, light.config
      assert_same config, heavy.config.parent
      assert_equal "Go.\n\nFollow the project conventions.\n", light.instruction
      assert_equal light.instruction, heavy.instruction
      assert_in_delta 1800, light.config.agent.timeout
      assert_in_delta 10_800, heavy.config.agent.timeout
      assert_equal 100, heavy.config.agent.step_limit
      assert_equal %w[openrouter.ai rubygems.org], heavy.config.agent.environment.network.hosts
      assert_equal [ "openrouter.ai" ], config.agent.environment.network.hosts
      assert_equal root.join("environment/Dockerfile"), heavy.config.environment.dockerfile
      assert_empty heavy.config.tasks
      refute_equal config.digest, heavy.config.digest

      # Run-level choices reach every task's config.
      config.load_options(agent: "oracle", model: "other", max_output_tokens: 65_536, attempts: 3)

      assert_equal "oracle", heavy.config.agent_name
      assert_equal [ "other" ], heavy.config.models
      assert_equal 65_536, heavy.config.agent.max_output_tokens
      assert_equal 3, heavy.config.attempts

      # The task's digest tracks the bench it extends.
      root.join("bench.yml").write(root.join("bench.yml").read.sub("step_limit: 100", "step_limit: 200"))
      reloaded = Lemans::Config.load_file(dir).tasks.find { it.name == "heavy" }

      refute_equal heavy.config.digest, reloaded.config.digest
    end
  end

  def test_missing_bench
    error = assert_raises(Lemans::ConfigError) { Lemans::Config.load_file(BenchFixture::ROOT.parent.to_s) }

    assert_includes error.message, "bench.yml not found"
  end
end
