# frozen_string_literal: true

require "test_helper"
require_relative "../unikraft"

class UnikraftEnvironmentTest < Minitest::Test
  def environment(policy)
    Lemans::Environments.build("unikraft", image: Lemans::Config::ImageSpec.registry("official/debian:13"),
                               resources: Lemans::Config::Environment::Resources.new(cpus: 1, memory: 512),
                               network: policy)
  end

  def test_switch_network_policy
    running = environment(Lemans::Config::NetworkPolicy.new)
    [ Lemans::Config::NetworkPolicy.new("none"), Lemans::Config::NetworkPolicy.new("allowlist", [ "example.org" ]) ].each do |policy|
      running.switch_network_policy!(policy)

      assert_same policy, running.network
    end
  end

  def test_unlimited_command
    running = environment(Lemans::Config::NetworkPolicy.new)
    request = lambda do |method, _, body = nil|
      case method
      when :post
        assert_equal %w[/usr/bin/timeout --kill-after=2s 0], body.fetch(:cmd).first(3)
        { uuid: "cmd" }
      when :get then { exitcode: 0, logs: logs("") }
      end
    end
    clock = 0
    running.stub(:plugin_request, request) do
      running.stub(:now, -> { clock += 30 }) do
        assert_predicate running.exec("work", timeout: 0), :success?
      end
    end
  end

  def test_capped_command_resumes_and_preserves_output
    platform = Minitest::Mock.new(Object.new)
    plugin = Minitest::Mock.new
    platform.expect(:request, { status: "success", data: { instances: [ { uuid: "vm" } ] } }) do |method:, path:, body:, **|
      method == "POST" && path == "/v1/instances" && body[:image] == "official/debian:13" && body[:plugins].first.dig(:config, :inherit_env)
    end
    platform.expect(:request, { status: "error", data: { instances: [ { error: 8 } ] } }) do |method:, path:, body:, **|
      method == "DELETE" && path == "/v1/instances" && body == [ { uuid: "vm" } ]
    end
    success = { status: "success" }
    plugin.expect(:request, success, method: :get, path: "/commands", body: nil, timeout: Numeric)
    plugin.expect(:request, success.merge(data: { uuid: "cmd", capped: true, logs: logs("one", available: 5) })) do |method:, path:, **|
      method == :post && path == "/commands"
    end
    plugin.expect(:bytes, "12".b, method: :get, path: "/commands/cmd/logs/raw/stdout", headers: { "Range" => "bytes=3-4" })
    plugin.expect(:request, success, method: :post, path: "/commands/cmd/logs/release", body: { stdout: 5, stderr: 0 })
    plugin.expect(:request, success.merge(data: { exitcode: 23 }), method: :get, path: "/commands/cmd", body: nil)
    plugin.expect(:request, success.merge(data: logs("two", first: 5)), method: :get, path: "/commands/cmd/logs", body: nil)
    plugin.expect(:request, success, method: :delete, path: "/commands/cmd", body: nil)

    with_sdk(platform, plugin) do |backend|
      backend.start
      backend.stub(:system, true) do
        backend.with_stdio_command("codex-exec-server", "--listen", "stdio") do |argv, env:|
          assert_equal %w[unikraft instance exec -T vm -- codex-exec-server --listen stdio], argv
          assert_equal({ "UKC_TOKEN" => "test", "UKC_METRO" => "was", "UNIKRAFT_PROFILE_ENV" => "true" }, env)
        end
      end
      result = backend.exec("work")

      assert_equal 23, result.exit_code
      assert_equal "one12two", result.output
      assert_silent { 2.times { backend.stop } }
    end
    platform.verify
    plugin.verify
  end

  def test_failed_create_cleans_up_by_name
    platform = Minitest::Mock.new(Object.new)
    name = nil
    platform.expect(:request, nil) do |method:, body:, **|
      assert_equal "POST", method
      name = body.fetch(:name)
      raise Unikraft::Cloud::Error.new("connection lost", kind: :network)
    end
    platform.expect(:request, { status: "success", data: { instances: [ { uuid: "vm" } ] } }) do |method:, body:, **|
      method == "DELETE" && body == [ { name: name } ]
    end

    with_sdk(platform) do |backend|
      error = assert_raises(Lemans::InfrastructureError) { backend.start }

      assert_includes error.message, "connection lost"
      assert_silent { backend.stop }
    end
    platform.verify
  end

  private

  def with_sdk(platform, plugin = nil)
    transport = ->(base_url:, **) { base_url == "https://api.was.unikraft.cloud/v1/instances/vm/plugins/sandbox" ? plugin : platform }
    client = Unikraft::Cloud.new(token: "test", metro: "was", transport:)
    backend = environment(Lemans::Config::NetworkPolicy.new)
    backend.stub(:token, "test") { Unikraft::Cloud.stub(:new, client) { yield backend } }
  end

  def logs(text, first: 0, available: first + text.bytesize)
    { stdout: Base64.strict_encode64(text), stdout_first: first, stdout_available: available,
      stderr: "", stderr_first: 0, stderr_available: 0 }
  end
end
