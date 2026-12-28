# frozen_string_literal: true

require "test_helper"
require "tmpdir"

# These tests only verify commands issued, not e2e Docker communcation
class DockerEnvironmentTest < Minitest::Test
  def test_start
    environment = environment_for(
      env: { "API_KEY" => "sk-1" },
      labels: { "lemans.task" => "t1" },
      network: policy("none")
    )
    calls = scripted(environment)

    environment.start

    run = calls.first[:argv]
    assert_equal %w[docker run], run.take(2)
    assert_includes run.each_cons(2).to_a, [ "--cpus", "2" ]
    assert_includes run.each_cons(2).to_a, [ "--memory", "2048m" ]
    assert_includes run.each_cons(2).to_a, [ "--env", "API_KEY=sk-1" ]
    assert_includes run.each_cons(2).to_a, [ "--label", "lemans.task=t1" ]
    assert_equal [ "-c", "tail -f /dev/null" ], run.last(2)
    assert_includes run.each_cons(2).to_a, [ "--network", "none" ]
    assert_includes run.each_cons(2).to_a, [ "--cap-add", "SYS_ADMIN" ]
    assert_includes run.each_cons(2).to_a, [ "--cap-add", "NET_ADMIN" ]
    assert_includes run.each_cons(2).to_a, [ "--security-opt", "apparmor=unconfined" ]
    assert_equal environment.container, run[run.index("--name") + 1]
    assert_equal environment.build_timeout, calls.first[:timeout]
  end

  def test_switch_network_policy_to_none
    environment, calls = started(answers: { "inspect" => [ 0, "bridge custom " ] })

    environment.switch_network_policy!(policy("none"))

    disconnected = calls.select { it[:argv][1] == "network" }.map { it[:argv][2, 2] }
    assert_equal [ %w[disconnect bridge], %w[disconnect custom] ], disconnected
    assert environment.network.none?
  end

  def test_switch_network_policy_to_public
    environment, calls = started(answers: { "inspect" => [ 0, "none " ] })

    environment.switch_network_policy!(policy("public"))

    network_calls = calls.select { it[:argv][1] == "network" }.map { it[:argv][2, 2] }
    assert_equal [ %w[disconnect none], %w[connect bridge] ], network_calls
    assert environment.network.public?
  end

  def test_switch_network_policy_to_allowlist
    environment, calls = started(answers: { "inspect" => [ 0, "bridge " ], "network inspect" => [ 1, "no such network" ],
                                            "logs" => [ 0, "listening on 3128" ] })
    proxy = "#{environment.container}-proxy"
    net = "#{environment.container}-net"

    environment.switch_network_policy!(policy("allowlist", %w[openrouter.ai rubygems.org]))

    argvs = calls.map { it[:argv][1..] }
    assert_includes argvs, [ "network", "disconnect", "bridge", environment.container ]
    assert_includes argvs, [ "network", "create", "--internal", net ]
    run = argvs.find { it.first == "run" }
    assert_equal [ "--network", net ], run[run.index("--network"), 2]
    assert_equal %w[openrouter.ai rubygems.org], run.last(2)
    assert_includes argvs, [ "network", "connect", "bridge", proxy ]
    assert_equal [ "network", "connect", net, environment.container ], argvs.last
    assert environment.network.allowlist?

    calls.clear
    environment.exec("curl https://openrouter.ai", env: { "https_proxy" => "mine" })

    assert_includes calls.last[:argv].each_cons(2).to_a, [ "--env", "http_proxy=http://#{proxy}:3128" ]
    assert_includes calls.last[:argv].each_cons(2).to_a, [ "--env", "https_proxy=mine" ]

    calls.clear
    environment.stop

    assert_equal [ [ "rm", "--force", proxy ], [ "network", "rm", net ] ], calls.drop(1).map { it[:argv][1..] }
  end

  def test_allowlist_start_and_limits
    environment = environment_for(network: policy("allowlist", %w[rubygems.org]))
    calls = scripted(environment, answers: { "logs" => [ 0, "listening on 3128" ] })

    environment.start

    proxy_run, container_run = calls.select { it[:argv][1] == "run" }.map { it[:argv] }
    assert_equal "rubygems.org", proxy_run.last
    assert_includes proxy_run, Lemans::Environments::Docker.proxy_image.name
    assert_includes container_run.each_cons(2).to_a, [ "--network", "#{environment.container}-net" ]

    error = assert_raises(Lemans::ConfigError) { environment_for(network: policy("allowlist", %w[10.0.0.0/8 rubygems.org])) }

    assert_includes error.message, "host names only (10.0.0.0/8)"

    silent = environment_for
    scripted(silent, answers: { "logs" => [ 0, "" ] })
    silent.define_singleton_method(:sleep) { |_| nil }

    assert_raises(Lemans::InfrastructureError) { silent.send(:start_proxy!, %w[rubygems.org]) }
  end

  def test_exec
    environment, calls = started(answers: { "exec" => [ 3, "went sideways" ] })

    result = environment.exec("bundle exec rake", timeout: 90, env: { "RAILS_ENV" => "test" })

    argv = calls.last[:argv]
    assert_equal [ "timeout", "90", "bash", "-c", "bundle exec rake" ], argv.last(5)
    assert_includes argv.each_cons(2).to_a, [ "--env", "RAILS_ENV=test" ]
    assert_includes argv.each_cons(2).to_a, [ "--user", "0" ]
    assert_equal 90 + Lemans::Environments::Docker::EXEC_SLACK, calls.last[:timeout]
    assert_equal 3, result.exit_code
    assert_equal "went sideways", result.output
    assert_operator result.duration, :>=, 0
  end

  def test_exec_without_a_deadline
    environment, calls = started
    environment.exec("run-agent", timeout: 0)
    environment.exec("setup")

    refute_includes calls.first[:argv], "timeout"
    assert_equal [ environment.container, "bash", "-c", "run-agent" ], calls.first[:argv].last(4)
    assert_nil calls.first[:timeout]
    assert_equal Lemans::Environment::DEFAULT_TIMEOUT + Lemans::Environments::Docker::EXEC_SLACK, calls.last[:timeout]

    result = environment_for.send(:capture, RbConfig.ruby, "-e", 'print "done"', timeout: nil)
    assert_equal [ 0, "done" ], [ result.exit_code, result.output ]
  end

  def test_capture_large_output
    command = 'STDOUT.sync = true; print "begin", "x" * 250_000; warn "end"; exit 3'
    result = environment_for.send(:capture, RbConfig.ruby, "-e", command, timeout: 10)

    assert_equal 3, result.exit_code
    assert_equal "begin" + "x" * 250_000 + "end\n", result.output
    assert_equal "begin", result.open_output { it.read(5) }
  end

  def test_upload
    environment, calls = started

    environment.upload("/tmp/seed.patch", "/lemans/setup/seed.patch")

    assert_equal [ "docker", "exec", "--user", "0", environment.container, "mkdir", "-p", "/lemans/setup" ],
                 calls[-2][:argv]
    assert_equal [ "docker", "cp", "/tmp/seed.patch", "#{environment.container}:/lemans/setup/seed.patch" ],
                 calls[-1][:argv]
  end

  def test_start_reuses_the_image
    Dir.mktmpdir do |dir|
      Pathname(dir).join("Dockerfile").write("FROM ruby:3.4-slim\n")
      image = Lemans::Config::ImageSpec.dockerfile(Pathname(dir).join("Dockerfile"), slug: "a-task")

      cached = environment_for(image:)
      calls = scripted(cached, answers: { "image" => [ 0, "" ] })
      cached.start
      assert_empty(calls.select { it[:argv][1] == "build" })

      fresh = environment_for(image:)
      calls = scripted(fresh, answers: { "image" => [ 1, "no such image" ] })
      fresh.start
      build = calls.find { it[:argv][1] == "build" }[:argv]
      assert_equal [ "--tag", image.name, dir ], build.last(3)
    end
  end

  def test_failed_start_cleanup
    environment = environment_for
    calls = scripted(environment, answers: { "run" => [ 125, "port is already allocated" ] })

    error = assert_raises(Lemans::InfrastructureError) { environment.start }

    assert_match(/could not start container/, error.message)
    removal = calls.find { it[:argv][1] == "rm" }
    assert_equal %w[docker rm --force --volumes], removal[:argv].take(4)
    assert_nil environment.container
  end

  private

  def policy(mode, hosts = nil) = Lemans::Config::NetworkPolicy.new(mode, hosts)

  def reference_image = Lemans::Config::ImageSpec.registry("ghcr.io/lemans/reference:1")

  def resources_with = Lemans::Config::Environment::Resources.new(cpus: 2, memory: 2048, storage: 5120)

  def environment_for(image: reference_image, network: policy("public"), env: {}, labels: {})
    Lemans::Environments::Docker.new(image:, resources: resources_with, network:, env:, labels:)
  end

  def scripted(environment, answers: {})
    calls = []
    environment.define_singleton_method(:capture) do |*argv, timeout:, command: argv.join(" "), on_output: nil|
      calls << { argv:, timeout: }
      exit_code, output = answers.fetch(argv[1..2].join(" ")) { answers.fetch(argv[1], [ 0, "" ]) }
      Lemans::Environment::ExecResult.new(command:, exit_code:, output:, duration: 0)
    end
    calls
  end

  def started(answers: {}, **options)
    environment = environment_for(**options)
    calls = scripted(environment, answers:)
    environment.start
    calls.clear
    [ environment, calls ]
  end
end
