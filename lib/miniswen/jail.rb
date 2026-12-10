# frozen_string_literal: true

require "open3"
require "shellwords"

require "miniswen/local"
require "miniswen/jail/proxy"

module Miniswen
  # Jailed commands see the image environment and a read-only system. Public
  # mode inherits the sandbox network. An allowlist uses a private network
  # namespace and an HTTP proxy on loopback.
  class Jail < Local
    PROXY_PORT = 3128
    PROXY_SOCKET = "/var/lib/miniswen/run/miniswen-proxy.sock"

    def initialize(workdir: Dir.pwd, allowed_hosts: nil, public_network: false)
      @workdir = workdir
      @allowed_hosts = allowed_hosts
      @public_network = public_network
    end

    def start
      _, @stdout, @stderr, @holder = Open3.popen3(
        container_env,
        "setpriv", "--pdeathsig=KILL", "unshare", *network_namespace, "--mount", "--pid", "--fork", "--kill-child", "--mount-proc",
        "sh", "-c", setup,
        pgroup: true, unsetenv_others: true
      )
      raise InfrastructureError, "jail did not start: #{@stderr.read}" unless @stdout.gets == "ready\n"

      @proxy = Proxy.new(hosts: @allowed_hosts, socket: PROXY_SOCKET).start if @allowed_hosts
      self
    end

    def stop
      Process.kill(:KILL, -@holder.pid) if @holder&.alive?
      @proxy&.stop
    end

    private

    def network_namespace = @public_network ? [] : [ "--net" ]

    def setup = <<~SH
      set -eu
      # Bring loopback up
      #{'ip link set lo up' unless @public_network}
      # Make the workdir its own mount
      mount --bind #{Shellwords.escape(@workdir)} #{Shellwords.escape(@workdir)}
      # Make private temp dirs their own mounts
      for dir in /tmp /run /root; do mkdir -p "/var/lib/miniswen$dir" && mount --bind "/var/lib/miniswen$dir" "$dir"; done
      #{forwarder_command if @allowed_hosts}
      # Make everything without its own mount read-only
      mount -o remount,bind,ro /
      echo ready
      exec sleep infinity
    SH

    def forwarder_command
      forward = "Miniswen::Jail::Proxy.forward(#{PROXY_PORT}, #{"/run/#{File.basename(PROXY_SOCKET)}".inspect})"
      [ RbConfig.ruby, "-I", File.expand_path("..", __dir__), "-rminiswen/jail", "-e", forward ].map { Shellwords.escape(it) }.join(" ")
    end

    def spawn_arguments(command, env)
      [ command_env(env),
        "nsenter", "--target", @holder.pid.to_s, *network_namespace, "--mount", "--pid=/proc/#{@holder.pid}/ns/pid_for_children", "--wdns=#{@workdir}",
        "--", "setpriv", "--bounding-set=-all", "--inh-caps=-all", "--no-new-privs", "--", "bash", "-c", command ]
    end

    def spawn_options = super.merge(unsetenv_others: true)

    def command_env(env)
      variables = container_env.merge(env.to_h).slice(*container_variables)
      return variables unless @allowed_hosts

      proxy = "http://127.0.0.1:#{PROXY_PORT}"
      variables.merge("http_proxy" => proxy, "https_proxy" => proxy, "no_proxy" => "localhost,127.0.0.1")
    end

    def container_env
      @container_env ||= File.read("/proc/1/environ").split("\0").to_h { it.split("=", 2) }
    end

    def container_variables
      @container_variables ||= container_env.keys | Agent::EXEC_ENV.keys
    end
  end
end
