# frozen_string_literal: true

# Native Unikraft Cloud microVMs, with the sandbox plugin for commands and files.
#
#   export UNIKRAFT_API_KEY=...                 # UKC_TOKEN also works
#   export UKC_METRO=was                        # default: was
#   export UNIKRAFT_IMAGE_NAMESPACE=my-org      # Dockerfile builds only
#   lemans -r ./examples/unikraft.rb run --backend unikraft
#
# Use a Unikraft Linux image (e.g. official/debian:13) with bash and GNU coreutils.
# Dockerfile builds use the unikraft CLI and local BuildKit to publish x86_64
# images under <namespace>/lemans, tagged by the build context and Dockerfile.
# Commands start in / and inherit the image environment.

require "base64"
require "concurrent/map"
require "digest"
require "open3"
require "securerandom"
require "shellwords"
require "unikraft/cloud"

class UnikraftEnvironment < Lemans::Environment
  NAME = "unikraft"
  CHUNK_SIZE = 512 * 1024
  BUILD_LOCKS = Concurrent::Map.new

  def start
    return self if @instance

    image_ref = image.built? ? build_image : image.name
    @client = Unikraft::Cloud.new(token:, metro: ENV.fetch("UKC_METRO", "was"))
    @name = "lemans-#{SecureRandom.hex(8)}"
    @instance = @client.instances.create(
      name: @name, image: image_ref, memory_mb: resources.memory, vcpus: resources.cpus,
      args: [ "/bin/sleep", (ttl || 3600).ceil.to_s ], autostart: true, features: [ "delete-on-stop" ],
      annotations: labels, env:,
      plugins: [ { name: "sandbox", image: "plugins/sandbox:latest", config: { inherit_env: true } } ]
    )
    @plugin = @client.session.transport("#{@instance.location.base_url}/v1/instances/#{@instance.uuid}/plugins/sandbox")
    Unikraft::Cloud::Core::Ready.wait_until_ready(timeout: build_timeout || 60, what: "sandbox #{@name}") do |remaining|
      plugin_request(:get, "/commands", timeout: remaining)
    end
    self
  rescue Unikraft::Cloud::Error => e
    stop
    raise Lemans::InfrastructureError, "unikraft: could not start instance: #{e.message}"
  end

  def exec(command, timeout: nil, env: {})
    timeout ||= DEFAULT_TIMEOUT
    started = now
    args = [ "/usr/bin/timeout", "--kill-after=2s", timeout.to_s, "/bin/bash", "-c", "exec 2>&1\n#{command}" ]
    info = plugin_request(:post, "/commands", { cmd: args, env: self.env.merge(env), req_timeout_s: 1, logs_limit: CHUNK_SIZE })
    path = "/commands/#{info.fetch(:uuid)}"
    streams = { stdout: "".b, stderr: "".b }
    loop do
      if info[:exitcode] || info[:capped]
        read_output(path, streams, info[:logs] || plugin_request(:get, "#{path}/logs"))
        break if info[:exitcode]

        plugin_request(:post, "#{path}/logs/release", streams.transform_values(&:bytesize))
      end
      raise Lemans::InfrastructureError, "unikraft: command did not stop after #{timeout}s" if timeout.positive? && now > started + timeout + 15

      sleep 0.5
      info = plugin_request(:get, path)
    end
    output = streams.values.join.force_encoding(Encoding::UTF_8).scrub
    plugin_request(:delete, path)
    ExecResult.new(command:, exit_code: info.fetch(:exitcode), output:, duration: (now - started).round(3))
  rescue Unikraft::Cloud::Error => e
    raise Lemans::InfrastructureError, "unikraft: exec failed: #{e.message}"
  end

  def upload(local_path, remote_path)
    target = remote_path.to_s
    staging = File.join(File.dirname(target), ".lemans-#{SecureRandom.hex(8)}")
    File.open(local_path, "rb") do |file|
      data = Base64.strict_encode64(file.read(CHUNK_SIZE).to_s)
      plugin_request(:post, "/fs/upload", { path: staging, filename: File.basename(staging), parents: true, encoding: "base64", data: })
      while (chunk = file.read(CHUNK_SIZE))
        plugin_request(:post, "/fs/write", { path: staging, append: true, encoding: "base64", data: Base64.strict_encode64(chunk) })
      end
      exec!(Shellwords.join([ "/bin/mv", "-fT", "--", staging, target ]), env: { "BASH_ENV" => "/dev/null" })
    end
  rescue Unikraft::Cloud::Error, Lemans::InfrastructureError => e
    exec("/bin/rm -f -- #{Shellwords.escape(staging)}", env: { "BASH_ENV" => "/dev/null" })
    raise Lemans::InfrastructureError, "unikraft: could not upload #{target}: #{e.message}"
  end

  def download(remote_path, local_path)
    bytes = @plugin.bytes(method: :post, path: "/fs/read_raw", body: { path: remote_path.to_s })
    path = Pathname(local_path)
    path.dirname.mkpath
    path.binwrite(bytes)
  rescue Unikraft::Cloud::Error => e
    raise Lemans::InfrastructureError, "unikraft: could not download #{remote_path}: #{e.message}"
  end

  def switch_network_policy!(policy) = @network = policy

  def with_stdio_command(*command)
    unless system("unikraft", "version", out: File::NULL, err: File::NULL)
      raise Lemans::ConfigError, "unikraft: install the unikraft CLI on the host for streaming commands"
    end

    yield [ "unikraft", "instance", "exec", "-T", @instance.uuid, "--", *command ], env: cli_env.merge("UKC_METRO" => @instance.metro)
  end

  def stop
    return unless @name

    begin
      (@instance || @client.instances.get(name: @name)).delete
    rescue Unikraft::Cloud::Error => e
      # Bulk deletion reports an already expired VM as error 8 inside HTTP 200.
      unless e.status == 404 || (e.body.is_a?(Unikraft::Cloud::Model) && e.body.to_h.dig(:data, :instances, 0, :error) == 8)
        warn "lemans: could not delete Unikraft instance #{@name}: #{e.message}"
        return
      end
    end
    @plugin = @instance = @name = nil
  ensure
    @client&.close
  end

  private

  def read_output(path, streams, logs)
    streams.each do |name, bytes|
      first = logs.fetch(:"#{name}_first")
      available = logs.fetch(:"#{name}_available")
      raise Lemans::InfrastructureError, "unikraft: sandbox command output is incomplete" if first > bytes.bytesize

      chunk = Base64.strict_decode64(logs.fetch(name))
      bytes << chunk.byteslice(bytes.bytesize - first..).to_s
      while bytes.bytesize < available
        last = [ bytes.bytesize + CHUNK_SIZE, available ].min - 1
        chunk = @plugin.bytes(method: :get, path: "#{path}/logs/raw/#{name}", headers: { "Range" => "bytes=#{bytes.bytesize}-#{last}" })
        raise Lemans::InfrastructureError, "unikraft: sandbox command output is incomplete" if chunk.empty?

        bytes << chunk
      end
    end
  end

  def build_image
    namespace = ENV.fetch("UNIKRAFT_IMAGE_NAMESPACE") { raise Lemans::ConfigError, "unikraft: set UNIKRAFT_IMAGE_NAMESPACE for Dockerfile builds" }
    tag = Digest::SHA256.hexdigest("#{image.digest}/#{image.dockerfile_path.basename}")
    ref = "unikraft.io/#{namespace}/lemans:#{tag}"
    BUILD_LOCKS.compute_if_absent(ref) { Mutex.new }.synchronize do
      return ref if system(cli_env, "unikraft", "image", "get", ref, "--timeout=30s", out: File::NULL, err: File::NULL)

      output, status = Open3.capture2e(cli_env, "unikraft", "build", image.dockerfile_path.expand_path.to_s,
                                       "--arch", "x86_64", "--output", ref, "--timeout=#{(build_timeout || 600).ceil}s")
      raise Lemans::InfrastructureError, "unikraft: image build failed: #{output.slice(-2000..) || output}" unless status.success?
    end

    ref
  rescue Errno::ENOENT
    raise Lemans::ConfigError, "unikraft: install the unikraft CLI for Dockerfile builds"
  end

  def plugin_request(method, path, body = nil, **options)
    Unikraft::Cloud::Core::Response.unwrap(@plugin.request(method:, path:, body:, **options))
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def cli_env = { "UKC_TOKEN" => token, "UNIKRAFT_PROFILE_ENV" => "true" }

  def token
    ENV["UNIKRAFT_API_KEY"] || ENV["UKC_TOKEN"] || raise(Lemans::ConfigError, "unikraft: set UNIKRAFT_API_KEY or UKC_TOKEN")
  end
end

Lemans::Environments.register(UnikraftEnvironment::NAME, UnikraftEnvironment)
