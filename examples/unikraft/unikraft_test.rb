# frozen_string_literal: true

require "test_helper"
require_relative "../unikraft"

class UnikraftEnvironmentTest < Minitest::Test
  def environment(policy)
    Lemans::Environments.build("unikraft", image: Lemans::Config::ImageSpec.registry("official/debian:13"),
                               resources: Lemans::Config::Environment::Resources.new(cpus: 1, memory: 512),
                               network: policy)
  end

  def test_restricted_policies
    public_net = Lemans::Config::NetworkPolicy.new
    running = environment(public_net)
    [ Lemans::Config::NetworkPolicy.new("none"), Lemans::Config::NetworkPolicy.new("allowlist", [ "example.org" ]) ].each do |policy|
      message = "unikraft: the Hobby microVM supports only public networking (requested #{policy.mode})"
      assert_equal message, assert_raises(Lemans::ConfigError) { environment(policy).start }.message
      assert_equal message, assert_raises(Lemans::ConfigError) { running.switch_network_policy!(policy) }.message
      assert_same public_net, running.network
    end
  end

  def test_unlimited_command
    running = environment(Lemans::Config::NetworkPolicy.new)
    logs = { "stdout" => "", "stderr" => "", "stdout_available" => 0, "stderr_available" => 0, "stdout_first" => 0, "stderr_first" => 0 }
    request = lambda do |method, _, *args|
      case method
      when :post
        assert_equal %w[/usr/bin/timeout --kill-after=2s 0], args.first.fetch(:cmd).first(3)
        { "uuid" => "cmd" }
      when :get then { "exitcode" => 0, "logs" => logs }
      end
    end
    clock = 0
    running.stub(:request, request) do
      running.stub(:now, -> { clock += 30 }) do
        assert_predicate running.exec("work", timeout: 0), :success?
      end
    end
  end

  def test_capped_command_resumes_and_preserves_output
    cmds = "/v1/instances/vm/plugins/sandbox/commands"
    logs = ->(s, first) { { stdout: Base64.strict_encode64(s), stdout_first: first, stdout_available: first + s.bytesize,
                            stderr: "", stderr_first: 0, stderr_available: 0 } }
    ok = ->(data) { [ 200, {}, JSON.generate(status: "success", data:) ] }
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post("/v1/instances") { ok.call(instances: [ { uuid: "vm" } ]) }
      stub.get(cmds) { ok.call(commands: []) }
      stub.post(cmds) { ok.call(uuid: "cmd", capped: true, logs: logs.call("one", 0)) }
      stub.post("#{cmds}/cmd/logs/release") do |req|
        assert_equal({ "stdout" => 3, "stderr" => 0 }, JSON.parse(req.body))
        ok.call(nil)
      end
      stub.get("#{cmds}/cmd") { ok.call(exitcode: 23) }
      stub.get("#{cmds}/cmd/logs") do |req|
        assert_equal 3, JSON.parse(req.body).dig("stdout", "offset")
        ok.call(logs.call("two", 3))
      end
      stub.delete("#{cmds}/cmd") { ok.call(nil) }
      stub.delete("/v1/instances") do |req|
        assert_equal [ { "uuid" => "vm" } ], JSON.parse(req.body)
        [ 200, {}, JSON.generate(status: "error", data: { instances: [ { error: 8 } ] }) ]
      end
    end
    backend = environment(Lemans::Config::NetworkPolicy.new)
    backend.stub(:connection, Faraday.new { |f| f.adapter :test, stubs }) do
      backend.start
      result = backend.exec("work")

      assert_equal 23, result.exit_code
      assert_equal "onetwo", result.output
      assert_silent { 2.times { backend.stop } }
    end
    stubs.verify_stubbed_calls
  end
end
