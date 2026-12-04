# frozen_string_literal: true

require "optparse"
require "fileutils"
require "open3"

require "miniswen/version"
require "miniswen/cli/reporter"

module Miniswen
  class CLI # :nodoc:
    attr_reader :instruction, :model, :options

    def initialize
      @instruction = nil
      @model = ENV.fetch("MINISWEN_MODEL", nil)
      @options = {}
      @verbose = false
      @show_output = false
      @reasoning = true
      @quiet = false
      @results_path = nil
      @atif_path = nil
      @refresh_registry = false
      @skip_registry_refresh = false
      @jail = false
      @allowed_hosts = nil
      @workdir = nil
      @history = nil
    end

    def run
      parse_args!
      if @jail && @workdir
        @results_path = File.expand_path(@results_path, @workdir) if @results_path
        @atif_path = File.expand_path(@atif_path, @workdir) if @atif_path
      elsif @workdir
        Dir.chdir(@workdir)
      end

      # Require the core library after parsing options,
      # so env flags kick in
      require "miniswen"

      refresh_registry_and_exit if @refresh_registry

      Miniswen.refresh_registry! unless @skip_registry_refresh

      require "miniswen/local"

      reporter = @quiet ? nil : Reporter.new(verbose: @verbose, tool_output: @verbose || @show_output, reasoning: @reasoning)
      environment =
        if @docker_id
          require "miniswen/environment/docker"
          Environment::Docker.new(@docker_id)
        elsif @jail
          require "miniswen/jail"
          workdir = File.realpath(@workdir || Dir.pwd)
          validate_paths!(workdir)
          Jail.new(workdir:, allowed_hosts: @allowed_hosts, artifact_paths:).start
        else
          Local.new
        end

      begin
        agent = Agent.new(model:, reporter:, environment:, **options)
        result = agent.run(instruction, history: @history && Agent::Result.from_h(JSON.parse(@history)))
      rescue StandardError => e
        result = agent.partial_result(error_message(e)) if agent
        raise
      ensure
        environment.stop
        write_results(result) if result
      end

      if result.success?
        reporter&.print_summary(result)
      else
        reporter&.print_failure(result)
        Kernel.exit(1)
      end
    end

    private

    def artifact_paths = [ @results_path, @atif_path, @history_path ].compact

    def validate_paths!(workdir)
      directory = File.join(workdir, "")
      if directory.start_with?("/tmp/", "/run/", "/root/", "/dev/shm/")
        raise InfrastructureError, "jail workdir is inside a private mount: #{workdir}"
      end

      each_path_location(artifact_paths) do |path, location|
        raise InfrastructureError, "protected path inside jail workdir: #{path}" if location.start_with?(directory)
      end

      # The agent can edit its workdir, so keep the trajectory writer, Ruby, gems,
      # and the tools the jail invokes read-only wherever they are installed.
      runtime = [ File.expand_path("..", __dir__), $PROGRAM_NAME, *Gem.path, *RbConfig::CONFIG.values_at("bindir", "libdir", "rubyarchdir"),
                  *Jail::SYSTEM_PATH.split(":") ]
      each_path_location(runtime) do |path, location|
        if location.start_with?(directory) || directory.start_with?(location)
          raise InfrastructureError, "jail workdir overlaps the runner: #{path}"
        end
      end
    end

    def each_path_location(paths)
      return if paths.empty?

      resolved, status = Open3.capture2("/usr/bin/realpath", "--canonicalize-missing", "--zero", "--", *paths)
      raise InfrastructureError, "cannot resolve jail paths" unless status.success?
      paths.zip(resolved.split("\0")).each do |path, real|
        [ File.expand_path(path), real ].uniq.each { yield path, File.join(it, "") }
      end
    end

    def write_results(result)
      if @results_path
        FileUtils.mkdir_p(File.dirname(@results_path))
        File.write(@results_path, JSON.generate(result.to_h))
      end

      if @atif_path
        FileUtils.mkdir_p(File.dirname(@atif_path))
        write_atif(result)
      end
    end

    def error_message(error)
      error.is_a?(Miniswen::Error) ? error.message : "#{error.class}: #{error.message}"
    end

    def write_atif(result)
      trajectory = Trajectory.from(result, model: model)
      File.write(@atif_path, JSON.pretty_generate(trajectory.to_atif))
    end

    def refresh_registry_and_exit
      refreshed = Miniswen.refresh_registry!
      $stdout.puts Miniswen.registry_revision if refreshed
      Kernel.exit(refreshed ? 0 : 1)
    end

    def parse_args!
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: miniswen -m MODEL (-p INSTRUCTION | --continue-from PATH) [...options]"

        opts.on("-m MODEL", "--model=MODEL", String,
                "LLM to use (litellm format, e.g.: openrouter/openai/gpt-5.6-luna") do |v|
          @model = v
        end

        opts.on("-p INSTRUCTION", "--prompt=INSTRUCTION", String, "Instruction prompt") do |v|
          @instruction = File.file?(v) ? File.read(v) : v
        end

        opts.on("--continue-from=PATH", String, "Continue the session saved by --results-path at PATH (no -p needed)") do |v|
          @history_path = File.expand_path(v)
          @history = File.read(@history_path)
        end

        opts.on("--max-steps=STEPS", Integer, "Max steps count") do |v|
          options[:max_steps] = v
        end

        opts.on("--max-cost=COST", Float, "Max cost (USD)") do |v|
          options[:max_cost] = v
        end

        opts.on("--max-time=TIME", Float, "Max inference duration (seconds)") do |v|
          options[:max_time] = v
        end

        opts.on("--exec-timeout=TIMEOUT", Float, "Tool execution timeout (seconds)") do |v|
          options[:exec_timeout] = v
        end

        opts.on("--max-output-tokens=TOKENS", Integer, "Output cap per model call (default: the provider's)") do |v|
          options[:max_output_tokens] = v
        end

        opts.on("-q", "--quiet", "Disable progress output") do
          @quiet = true
        end

        opts.on("--show-output", "Print tool output instead of just the exit status") do
          @show_output = true
        end

        opts.on("--no-reasoning", "Hide the model's reasoning") do
          @reasoning = false
        end

        opts.on("--results-path=PATH", String, "Write the run result as JSON to PATH") do |v|
          @results_path = v
        end

        opts.on("--atif-path=PATH", String, "Write the ATIF trajectory to PATH") do |v|
          @atif_path = v
        end

        opts.on("--docker=ID", String, "Docker container ID to exec commands on") do |v|
          @docker_id = v
        end

        opts.on("--jail", "Run every command in its own namespaces: none of the harness's environment, no network, read-only system, none of its files") do
          @jail = true
        end

        opts.on("--allow-hosts=HOSTS", String, "Let jailed commands reach these hosts through a proxy (comma-separated)") do |v|
          @allowed_hosts = v.split(",").map(&:strip).reject(&:empty?)
        end

        opts.on("--workdir=DIR", String, "Run commands in DIR instead of the current directory") do |v|
          @workdir = v
        end

        opts.on("--refresh-registry", "Refresh the model registry, persist it, and exit") do
          @refresh_registry = true
        end

        opts.on("--no-refresh-registry", "Skip the model registry refresh on startup") do
          @skip_registry_refresh = true
        end

        opts.on("-v", "--version", "Print version") do
          $stdout.puts Miniswen::VERSION
          exit 0
        end

        opts.on("-vv", "Print verbose logs") do
          @verbose = true
          ENV["MINISWEN_DEBUG"] = "1"
          ENV["RUBYLLM_LOG_LEVEL"] = "debug"
        end
      end

      parser.parse!

      raise "--docker and --jail are mutually exclusive" if @docker_id && @jail

      return if @refresh_registry

      raise "Use -m to specify the model" unless @model
      raise "Please, provide instructions via -p option" unless @instruction || @history
    end
  end
end
