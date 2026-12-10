# frozen_string_literal: true

require "test_helper"
require_relative "../../examples/daytona"
require "json"
require "open3"

class DaytonaEnvironmentTest < Minitest::Test
  Backend = Lemans::Environments.lookup("daytona")

  def test_vm_create_replay_and_cleanup
    stubs = Faraday::Adapter::Test::Stubs.new
    image = Lemans::Config::ImageSpec.registry("ghcr.io/example/app@sha256:#{"ab" * 32}")
    stubs.get(%r{^/images/lemans-}) { json({}, status: 404) }
    stubs.post("/images") do |env|
      body = JSON.parse(env.body)
      assert_equal({ "ref" => image.reference, "type" => "registry" }, body.fetch("source"))
      assert_equal "us", body.fetch("region_id")
      json({ id: "img_1", status: "pending" }, status: 202)
    end
    stubs.get("/images/img_1") { json({ status: "ready", id: "img_1" }) }

    creates = []
    stubs.post("/sandboxes") do |env|
      creates << JSON.parse(env.body)
      json({ message: "lost response" }, status: 503)
    end
    stubs.post("/sandboxes") do |env|
      creates << JSON.parse(env.body)
      json({ id: "sbx_1", toolbox_proxy_url: "https://toolbox.test/tools" }, status: 202)
    end
    stubs.get("/sandboxes/sbx_1") { json({ status: "booting", class: "linux" }) }
    stubs.get("/sandboxes/sbx_1") { json({ status: "running", class: "linux" }) }
    stubs.get("/sandboxes/sbx_1/network-policy") { policy_response(1, "pending") }
    stubs.get("/sandboxes/sbx_1/network-policy") { policy_response(1, "applied") }
    stubs.post("/sandboxes/sbx_1/access-token") do |env|
      assert_equal "Bearer project-key", env.request_headers["Authorization"]
      json({ access_token: "sandbox-token", expires_at: (Time.now + 300).iso8601 })
    end
    stubs.post("/tools/sbx_1/processes") do |env|
      assert_equal "Bearer sandbox-token", env.request_headers["Authorization"]
      json({ id: "p1", state: "terminal", reason: "exited", exitCode: 0, logs: { frames: [], eof: true } })
    end
    stubs.delete("/sandboxes/sbx_1") { json({ status: "deleting" }, status: 202) }

    with_client(stubs) do
      vm = environment(image:, network: policy("none"))
      vm.start
      assert_equal "sbx_1", vm.sandbox_id
      assert_predicate vm.exec("true"), :success?
      vm.stop
      vm.stop
    end

    assert_equal 2, creates.length
    first, replay = creates
    assert_equal first, replay
    refute_empty first.fetch("idempotency_key")
    assert_equal "img_1", first.fetch("image")
    assert_equal [ 1.0, 1.0, 2048, 2048, 10240, 10240 ], first.values_at("cpu", "cores_max", "memory_mib", "memory_max_mib", "disk_mib", "disk_max_mib")
    assert_equal [ "us", "root", false ], first.values_at("region_id", "user", "persistent")
    assert_equal({ "block_all" => true }, first.fetch("network_policy"))
    assert_equal({ "lemans.trial" => "trial" }, first.fetch("labels"))
    assert_equal({ "APP_MODE" => "test" }, first.fetch("env"))
    assert_equal({ "timeout_seconds" => 3601, "on_timeout" => "delete", "idle_expiry_seconds" => -1 }, first.fetch("lifecycle_policy"))
  end

  def test_network_policy_switch_waits_for_its_revision
    path = "/sandboxes/sbx_1/network-policy"
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.get(path) { policy_response(1, "applied") }
    stubs.put(path) { json({ message: "busy" }, status: 409) }
    stubs.put(path) do |env|
      assert_equal '"1"', env.request_headers["If-Match"]
      assert_equal({ "block_all" => true, "allow_domains" => [ "example.org" ], "allow_cidrs" => [ "192.0.2.0/24" ] }, JSON.parse(env.body))
      policy_response(2, "pending")
    end
    stubs.get(path) { policy_response(1, "applied") }
    stubs.get(path) { policy_response(2, "applied") }
    stubs.get(path) { policy_response(2, "applied") }
    stubs.put(path) do |env|
      assert_equal '"2"', env.request_headers["If-Match"]
      assert_equal({ "block_all" => false }, JSON.parse(env.body))
      policy_response(3, "pending")
    end
    stubs.get(path) { policy_response(4, "applied") }
    with_client(stubs) do
      vm = environment
      vm.instance_variable_set(:@sandbox_id, "sbx_1")
      allowed = policy("allowlist", [ "example.org", "192.0.2.0/24" ])
      vm.switch_network_policy!(allowed)
      vm.switch_network_policy!(allowed)
      assert_same allowed, vm.network

      error = assert_raises(Lemans::InfrastructureError) { vm.switch_network_policy!(policy("public")) }
      assert_includes error.message, "revision 3 was not applied"
    end
  end

  def test_failed_start_reaps_only_the_new_vm
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.get(%r{^/images/lemans-}) { json({ status: "ready", id: "img_1" }) }
    stubs.post("/sandboxes") { json({ id: "sbx_1" }, status: 202) }
    stubs.get("/sandboxes/sbx_1") { json({ status: "failed", error: "boot failed" }) }
    stubs.delete("/sandboxes/sbx_1") { json({}, status: 404) }
    with_client(stubs) do
      vm = environment
      error = assert_raises(Lemans::InfrastructureError) { vm.start }
      assert_includes error.message, "boot failed"
      assert_nil vm.sandbox_id
    end
  end

  def test_dockerfile_context_and_cached_image
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      dockerfile = root.join("eval.Dockerfile")
      source = <<~'DOCKERFILE'
        ARG BASE=alpine
        ARG VERSION="3.22"

        FROM --platform=linux/amd64 $BASE:${VERSION} AS base
        RUN echo "$BASE"
        COPY data /data
        COPY <<'END' /sample
        FROM $BASE
        END
        FROM $BASE:${VERSION}
        COPY --from=base /data /data
      DOCKERFILE
      dockerfile.write(source)
      root.join(".dockerignore").write("ignored\n")
      root.join("data").write("bench input")
      root.join("ignored").write("excluded")
      context = Backend::BuildContext.new(dockerfile)
      context.with_archive do |file|
        entries, = Open3.capture2("tar", "-tf", file.path)
        assert_includes entries.lines.map(&:chomp), "data"
        refute_includes entries.lines.map(&:chomp), "ignored"
        recipe, status = Open3.capture2("tar", "-xOf", file.path, "eval.Dockerfile")
        assert_predicate status, :success?
        assert_equal source.gsub("$BASE:${VERSION}", "alpine:3.22"), recipe
      end
      assert_equal source, dockerfile.read
      digest = context.digest
      root.join("ignored").write("different")
      assert_equal digest, context.digest
      root.join("data").chmod(0o755)
      refute_equal digest, context.digest

      image = Lemans::Config::ImageSpec.dockerfile(dockerfile, slug: "task")
      stubs = Faraday::Adapter::Test::Stubs.new
      names = []
      stubs.get(%r{^/images/lemans-}) { |env| names << env.url.path; json({ status: "failed", id: "img_a" }) }
      stubs.post("/images") do |env|
        body = env.body.read
        assert_includes body, 'name="context"'
        assert_includes body, "bench input"
        assert_includes body, "eval.Dockerfile"
        refute_includes body, "excluded"
        json({ id: "img_a", status: "pending" }, status: 202)
      end
      stubs.get("/images/img_a") { json({ id: "img_a", status: "ready" }) }
      stubs.get(%r{^/images/lemans-}) { |env| names << env.url.path; json({ id: "img_a", status: "ready" }) }
      with_client(stubs) do |client|
        store = Backend::ImageStore.new(client, image, timeout: 10)
        assert_equal "img_a", store.prepare
        assert_equal "img_a", store.prepare
      end
      assert_equal [ names.first ] * 2, names
    end
  end

  def test_client_credentials
    client = Backend::Client
    error = assert_raises(Lemans::ConfigError) { client.connect({}) }
    assert_includes error.message, "DAYTONA_API_KEY or DAYTONA_TOKEN"
    stubs = Faraday::Adapter::Test::Stubs.new
    %w[key alias project-token].each do |token|
      stubs.get("/images/example") do |env|
        assert_equal "Bearer #{token}", env.request_headers["Authorization"]
        json({})
      end
    end
    stubs.post("/auth/token") do |env|
      assert_equal [ "jwt", "project" ], JSON.parse(env.body).values_at("subject_token", "project_id")
      json({ access_token: "project-token", expires_in: 300 })
    end
    with_client(stubs) do
      client.connect({ "DAYTONA_API_KEY" => "key", "DAYTONA_TOKEN" => "alias" }).request(:get, "images/example")
      client.connect({ "DAYTONA_TOKEN" => "alias" }).request(:get, "images/example")
      client.connect({ "DAYTONA_JWT_TOKEN" => "jwt", "DAYTONA_PROJECT_ID" => "project" }).request(:get, "images/example")
    end
  end

  def test_concurrent_image_build
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.get(%r{^/images/lemans-}) { json({}, status: 404) }
    stubs.post("/images") { json({ code: "IMAGE_NAME_TAKEN" }, status: 409) }
    stubs.get(%r{^/images/lemans-}) { json({ id: "img_other", status: "building" }) }
    stubs.get("/images/img_other") { json({ id: "img_other", status: "ready" }) }
    with_client(stubs) do |client|
      image = Lemans::Config::ImageSpec.registry("ruby:3.4-slim")
      assert_equal "img_other", Backend::ImageStore.new(client, image, timeout: 10).prepare
    end
  end

  private

  def with_client(stubs)
    factory = lambda do |url:, &setup|
      Faraday::Connection.new(url) do |connection|
        setup.call(connection)
        connection.adapter :test, stubs
      end
    end
    Faraday.stub(:new, factory) do
      client = Backend::Client.new("https://api.test", region: "us") { "project-key" }
      def client.sleep(*) = nil
      Backend.stub(:client, client) { yield client }
    end
    stubs.verify_stubbed_calls
  end

  def json(body, status: 200, headers: {})
    [ status, { "Content-Type" => "application/json" }.merge(headers), JSON.generate(body) ]
  end

  def policy_response(revision, status)
    json({ desired_revision: revision, applied_revision: status == "applied" ? revision : nil, status: },
         headers: { "ETag" => %("#{revision}") })
  end

  def policy(mode, hosts = nil) = Lemans::Config::NetworkPolicy.new(mode, hosts)

  def environment(image: Lemans::Config::ImageSpec.registry("ruby:3.4-slim"), network: policy("public"))
    vm = Backend.new(image:, resources: Lemans::Config::Environment.new.resources, network:,
      labels: { "lemans.trial" => "trial" }, env: { "APP_MODE" => "test" }, ttl: 3601)
    def vm.sleep(*) = nil
    vm
  end
end
