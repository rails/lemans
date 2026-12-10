# frozen_string_literal: true

#   lemans -r ./examples/daytona.rb run --backend daytona

require "concurrent"
require "securerandom"
require "tempfile"
require "timeout"

module Lemans
  module Environments
    class Daytona < Environment
      DEFAULT_BUILD_TIMEOUT = 600
      TRANSFER_TIMEOUT = 900
      START_TIMEOUT = 180

      attr_reader :sandbox_id

      CLIENT = Concurrent::Delay.new { Client.connect(ENV) }

      def self.client = CLIENT.value!

      def initialize(image:, resources:, network:, env: {}, labels: {}, logger: nil, build_timeout: nil, ttl: 3600)
        super(image:, resources:, network:, env:, labels:, ttl:, build_timeout: build_timeout || DEFAULT_BUILD_TIMEOUT)
        @logger = logger
      end

      def start
        client = self.class.client
        rules = network_rules(network)
        image_id = ImageStore.new(client, image, timeout: build_timeout, logger: @logger).prepare
        operation = client.request(:post, "sandboxes", body: create_params(image_id, client.region, rules), replay: true).body
        @sandbox_id = operation.fetch("id")
        Timeout.timeout(START_TIMEOUT, InfrastructureError, "daytona: #{sandbox_id} did not start within #{START_TIMEOUT}s") do
          vm = client.wait_for(sandbox_path, status: "running", pending: %w[queued pending assigned booting])
          raise InfrastructureError, "daytona: expected Linux microVM, got #{vm['class'].inspect}" unless vm.fetch("class") == "linux"

          await_policy(client.request(:get, policy_path).body) unless network.public?
        end
        @applied_network = network
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @toolbox = client.toolbox(operation)
        @shell = Shell.new(@toolbox)
        self
      rescue StandardError
        stop
        raise
      end

      def exec(command, timeout: nil, env: {})
        @shell.exec(command, timeout: timeout || DEFAULT_TIMEOUT, env:)
      rescue InfrastructureError => e
        raise unless @started_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at > ttl

        raise InfrastructureError, "daytona: exec failed after the sandbox's #{ttl}s TTL expired (raise environment.sandbox_ttl): #{e.message}"
      end

      def upload(local_path, remote_path)
        File.open(local_path, "rb") do |io|
          file = Faraday::Multipart::FilePart.new(io, "application/octet-stream", File.basename(remote_path))
          @toolbox.request(:post, "files/upload", params: { path: remote_path.to_s, atomic: true },
                           body: { file: }, timeout: TRANSFER_TIMEOUT)
        end
      rescue SystemCallError => e
        raise InfrastructureError, "daytona: could not upload #{local_path}: #{e.message}"
      end

      def download(remote_path, local_path)
        path = Pathname(local_path)
        path.dirname.mkpath
        Tempfile.create(".lemans-download", path.dirname, binmode: true) do |file|
          @toolbox.request(:get, "files/download", params: { path: remote_path.to_s }, timeout: TRANSFER_TIMEOUT, replay: false) do |req|
            req.options.on_data = ->(chunk, _, env) { file.write(chunk) if env.success? }
          end
          file.close
          File.rename(file.path, path)
        end
      rescue SystemCallError => e
        raise InfrastructureError, "daytona: could not download #{remote_path}: #{e.message}"
      end

      def switch_network_policy!(policy)
        return if policy.to_h == @applied_network&.to_h

        rules = network_rules(policy)
        @applied_network = nil
        Timeout.timeout(60, InfrastructureError, "daytona: #{sandbox_id} did not apply the #{policy.mode} network policy") do
          current = self.class.client.request(:get, policy_path)
          updated = self.class.client.request(:put, policy_path, body: rules, headers: { "If-Match" => current.headers.fetch("ETag") }, replay: true)
          await_policy(updated.body)
        rescue Client::Error => e
          raise unless [ 409, 412 ].include?(e.status)

          sleep 0.3
          retry
        end
        @applied_network = policy
        @network = policy
      end

      def stop
        return unless sandbox_id

        self.class.client.request(:delete, sandbox_path, replay: true)
        @sandbox_id = nil
      rescue StandardError => e
        if e.is_a?(Client::Error) && e.status == 404
          @sandbox_id = nil
        else
          warn "lemans: sandbox #{sandbox_id} may still be running — delete failed: #{e.message}"
        end
      end

      private

      def sandbox_path = "sandboxes/#{sandbox_id}"
      def policy_path = "#{sandbox_path}/network-policy"

      def create_params(image_id, region, rules)
        # v2 counts physical cores (two vCPUs each) and rounds disks up to 10 GiB.
        cores = resources.cpus / 2.0
        disk = [ resources.storage, 10 * 1024 ].max
        {
          image: image_id, region_id: region, cpu: cores, cores_max: cores,
          memory_mib: resources.memory, memory_max_mib: resources.memory, disk_mib: disk, disk_max_mib: disk,
          user: "root", env: env, labels: labels, persistent: false,
          lifecycle_policy: { timeout_seconds: ttl.ceil, on_timeout: "delete", idle_expiry_seconds: -1 },
          network_policy: rules, idempotency_key: SecureRandom.uuid, create_timeout_seconds: START_TIMEOUT, wait_seconds: 0
        }.compact
      end

      def network_rules(policy)
        case policy.mode
        when "public" then { block_all: false }
        when "none" then { block_all: true }
        when "allowlist"
          raise ConfigError, "daytona: network allowlists support IPv4 addresses and CIDRs" if policy.ip_targets.any? { IPAddr.new(it).ipv6? }

          rules = { block_all: true, allow_cidrs: policy.ip_targets }
          rules[:allow_domains] = policy.domains unless policy.domains.empty?
          rules
        else
          raise ConfigError, "daytona: unsupported network mode #{policy.mode.inspect}"
        end
      end

      def await_policy(state)
        revision = state.fetch("desired_revision")
        loop do
          return if state["status"] == "applied" && state["applied_revision"] == revision && state["desired_revision"] == revision

          if state["desired_revision"] != revision || state["status"] == "failed"
            raise InfrastructureError, "daytona: network policy revision #{revision} was not applied: #{state['error'] || state['status']}"
          end
          sleep 0.3
          state = self.class.client.request(:get, policy_path).body
        end
      end
    end
  end
end

require_relative "daytona/build_context"
require_relative "daytona/client"
require_relative "daytona/image_store"
require_relative "daytona/shell"

Lemans::Environments.register("daytona", Lemans::Environments::Daytona)
