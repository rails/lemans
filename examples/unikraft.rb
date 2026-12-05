# frozen_string_literal: true

# Native Unikraft Cloud microVMs, with the sandbox plugin for commands and files.
#
#   export UNIKRAFT_API_KEY=...                 # UKC_TOKEN also works
#   export UKC_METRO=fra                        # default: fra
#   export UNIKRAFT_IMAGE_NAMESPACE=my-org      # Dockerfile builds only
#   lemans -r ./examples/unikraft.rb run --backend unikraft
#
# Use a Unikraft Linux image (e.g. official/debian:13) with bash and GNU coreutils.
# Dockerfile builds use the unikraft CLI and local BuildKit to publish x86_64
# images under <namespace>/lemans, tagged by the build context and Dockerfile.
# Commands start in / and inherit the image environment.
# On Hobby, set environment.resources.cpus to 1. The writable root filesystem
# uses guest memory; this example does not provision persistent storage.
# Set network.mode to public in environment, agent.environment and
# verifier.environment. Hobby has no external firewall for none or allowlist.

require "base64"
require "concurrent/map"
require "digest"
require "faraday"
require "json"
require "open3"
require "securerandom"
require "shellwords"

class UnikraftEnvironment < Lemans::Environment
  NAME = "unikraft"
  CHUNK_SIZE = 512 * 1024
  BUILD_LOCKS = Concurrent::Map.new

  def start
    return self if @instance

    assert_public!(network)
    connection
    image_ref = image.built? ? build_image : image.name
    @name = "lemans-#{SecureRandom.hex(8)}"
    params = { name: @name, image: image_ref, memory_mb: resources.memory, vcpus: resources.cpus,
               args: [ "/bin/sleep", (ttl || 3600).ceil.to_s ], autostart: true, features: [ "delete-on-stop" ],
               annotations: labels, env:,
               plugins: [ { name: "sandbox", image: "plugins/sandbox:latest", config: { inherit_env: true } } ] }
    @instance = request(:post, "/instances", params).fetch("instances").first.fetch("uuid")
    await_plugin
    self
  rescue Lemans::InfrastructureError
    stop
    raise
  end

  def exec(command, timeout: nil, env: {})
    timeout ||= DEFAULT_TIMEOUT
    started = now
    args = [ "/usr/bin/timeout", "--kill-after=2s", timeout.to_s, "/bin/bash", "-c", "exec 2>&1\n#{command}" ]
    info = request(:post, plugin("/commands"), { cmd: args, env: self.env.merge(env), req_timeout_s: 1 })
    path = plugin("/commands/#{info.fetch("uuid")}")
    streams = { "stdout" => "".b, "stderr" => "".b }
    loop do
      if info["exitcode"] || info["capped"]
        read_output(path, streams, info["logs"])
        break if info["exitcode"]

        request(:post, "#{path}/logs/release", streams.transform_values(&:bytesize))
      end
      raise Lemans::InfrastructureError, "unikraft: command did not stop after #{timeout}s" if timeout.positive? && now > started + timeout + 15

      sleep 0.5
      info = request(:get, path)
    end
    output = streams.values.join.force_encoding(Encoding::UTF_8).scrub
    request(:delete, path)
    ExecResult.new(command:, exit_code: info.fetch("exitcode"), output:, duration: (now - started).round(3))
  end

  def upload(local_path, remote_path)
    target = remote_path.to_s
    staging = File.join(File.dirname(target), ".lemans-#{SecureRandom.hex(8)}")
    File.open(local_path, "rb") do |file|
      data = Base64.strict_encode64(file.read(CHUNK_SIZE).to_s)
      request(:post, plugin("/fs/upload"), { path: staging, filename: File.basename(staging), parents: true, encoding: "base64", data: })
      while (chunk = file.read(CHUNK_SIZE))
        request(:post, plugin("/fs/write"), { path: staging, append: true, encoding: "base64", data: Base64.strict_encode64(chunk) })
      end
      exec!(Shellwords.join([ "/bin/mv", "-fT", "--", staging, target ]), env: { "BASH_ENV" => "/dev/null" })
    end
  rescue Lemans::InfrastructureError
    exec("/bin/rm -f -- #{Shellwords.escape(staging)}", env: { "BASH_ENV" => "/dev/null" })
    raise
  end

  def download(remote_path, local_path)
    bytes = request(:post, plugin("/fs/read_raw"), { path: remote_path.to_s }, raw: true)
    path = Pathname(local_path)
    path.dirname.mkpath
    path.binwrite(bytes)
  end

  def switch_network_policy!(policy)
    assert_public!(policy)
    @network = policy
  end

  def stop
    return unless @name

    target = @instance ? { uuid: @instance } : { name: @name }
    request(:delete, "/instances", [ target ], missing_ok: true)
    @instance = @name = nil
  rescue Lemans::InfrastructureError => e
    warn "lemans: could not delete Unikraft instance #{@name}: #{e.message}"
  end

  private

  def read_output(path, streams, logs)
    loop do
      ranges = streams.transform_values { |bytes| { offset: bytes.bytesize, limit: CHUNK_SIZE } }
      logs ||= request(:get, "#{path}/logs", ranges)
      streams.each do |name, bytes|
        chunk = Base64.strict_decode64(logs.fetch(name))
        if logs.fetch("#{name}_first") > bytes.bytesize || (chunk.empty? && logs.fetch("#{name}_available") > bytes.bytesize)
          raise Lemans::InfrastructureError, "unikraft: sandbox command output is incomplete"
        end
        bytes << chunk
      end
      return if streams.all? { |name, bytes| bytes.bytesize >= logs.fetch("#{name}_available") }

      logs = nil
    end
  end

  def assert_public!(policy)
    return if policy.public?

    raise Lemans::ConfigError, "unikraft: the Hobby microVM supports only public networking (requested #{policy.mode})"
  end

  def build_image
    namespace = ENV.fetch("UNIKRAFT_IMAGE_NAMESPACE") { raise Lemans::ConfigError, "unikraft: set UNIKRAFT_IMAGE_NAMESPACE for Dockerfile builds" }
    tag = Digest::SHA256.hexdigest("#{image.digest}/#{image.dockerfile_path.basename}")
    ref = "unikraft.io/#{namespace}/lemans:#{tag}"
    BUILD_LOCKS.compute_if_absent(ref) { Mutex.new }.synchronize do
      cli_env = { "UKC_TOKEN" => token, "UNIKRAFT_PROFILE_ENV" => "true" }
      return ref if system(cli_env, "unikraft", "image", "get", ref, "--timeout=30s", out: File::NULL, err: File::NULL)

      output, status = Open3.capture2e(cli_env, "unikraft", "build", image.dockerfile_path.expand_path.to_s,
                                       "--arch", "x86_64", "--output", ref, "--timeout=#{(build_timeout || 600).ceil}s")
      raise Lemans::InfrastructureError, "unikraft: image build failed: #{output.slice(-2000..) || output}" unless status.success?
    end

    ref
  rescue Errno::ENOENT
    raise Lemans::ConfigError, "unikraft: install the unikraft CLI for Dockerfile builds"
  end

  def await_plugin
    deadline = now + (build_timeout || 60)
    begin
      request(:get, plugin("/commands"))
    rescue Lemans::InfrastructureError => e
      raise unless e.message.match?(/HTTP (?:502|503|504)/) && now < deadline

      sleep 0.5
      retry
    end
  end

  def plugin(path) = "/instances/#{@instance}/plugins/sandbox#{path}"

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def token
    ENV["UNIKRAFT_API_KEY"] || ENV["UKC_TOKEN"] || raise(Lemans::ConfigError, "unikraft: set UNIKRAFT_API_KEY or UKC_TOKEN")
  end

  def connection
    @connection ||= Faraday.new("https://api.#{ENV.fetch("UKC_METRO", "fra")}.unikraft.cloud",
                                headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" })
  end

  def request(method, path, body = nil, raw: false, missing_ok: false)
    response = connection.run_request(method, "/v1#{path}", body && JSON.generate(body), nil)
    return if missing_ok && response.status == 404
    return response.body.b if raw && response.success?

    payload = JSON.parse(response.body)
    return payload["data"] if response.success? && payload["status"] == "success"

    instance_error = payload.dig("data", "instances", 0)
    # Bulk deletion reports an already expired VM as error 8 inside HTTP 200.
    return if missing_ok && instance_error&.fetch("error", nil) == 8

    message = instance_error&.fetch("message", nil) || payload["message"]
    raise Lemans::InfrastructureError, "unikraft: #{method.upcase} #{path} HTTP #{response.status}: #{message}"
  rescue JSON::ParserError
    raise Lemans::InfrastructureError, "unikraft: #{method.upcase} #{path} HTTP #{response.status} returned invalid JSON"
  rescue Faraday::Error => e
    raise Lemans::InfrastructureError, "unikraft: #{method.upcase} #{path} failed: #{e.message}"
  end
end

Lemans::Environments.register(UnikraftEnvironment::NAME, UnikraftEnvironment)
