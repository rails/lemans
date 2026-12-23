# frozen_string_literal: true

require "digest"
require "yaml"
require "pathname"

module Lemans
  # Benchmark configuration and task definitions container.
  class Config
    attr_reader :root, :config_path, :parent, :name, :tasks_dir, :version, :instruction_suffix,
                :backend, :concurrency, :attempts

    # Nested configs
    attr_reader :environment, :agent, :verifier, :setup

    using Ext::DeepMerge

    FILENAMES = %w[bench.yaml bench.yml].freeze

    class << self
      # A task directory's bench.yml is loaded with the bench as its `parent`:
      # inherit_from is implied.
      def load_file(path, parent: nil)
        config_path = Pathname(path).expand_path
        if config_path.directory?
          filename = FILENAMES.find { config_path.join(it).file? }
          raise ConfigError, "bench.yml not found in #{path}" unless filename

          config_path = config_path.join(filename)
        end
        raise ConfigError, "bench not found: #{path}" unless config_path.file?

        contents = YAML.safe_load_file(config_path.to_s, aliases: true) || {}
        raise ConfigError, "#{config_path} must be a mapping of sections" unless contents.is_a?(Hash)

        root = config_path.dirname
        name = parent ? parent.name : contents["name"]
        if contents["inherit_from"]
          inherited = load_file(root.join(contents["inherit_from"]))
          contents["tasks"] = inherited.tasks_dir unless parent || contents.key?("tasks")
          parent = inherited
        end

        if parent
          # Local conventions win over the inherited config (unless declared, even as ~)
          environment = (contents["environment"] ||= {})
          environment["dockerfile"] = root.join("environment/Dockerfile").to_s if root.join("environment/Dockerfile").file? && !environment.key?("dockerfile")
          verifier = (contents["verifier"] ||= {})
          verifier["verification"] = root.join(Verifier::VERIFICATION_DIR).to_s if root.join(Verifier::VERIFICATION_DIR).directory? && !verifier.key?("verification")
          # Inherited hosts make no sense under a mode that takes none
          [ %w[environment], %w[agent environment], %w[verifier environment] ].each do |section|
            network = contents.dig(*section, "network")
            network["hosts"] ||= nil if network&.key?("mode") && network["mode"] != "allowlist"
          end
          contents = parent.to_h.deep_merge(contents)
        end

        sections = {}
        sections[:version] = contents["version"]
        sections[:tasks_dir] = contents["tasks"]
        sections[:instruction_suffix] = contents["instruction_suffix"]
        sections[:setup] = Setup.from_config(contents["setup"], root:)
        sections[:agent] = Agent.from_config(contents["agent"], root:)
        sections[:environment] = Environment.from_config(contents["environment"])
        sections[:verifier] = Verifier.from_config(contents["verifier"], root:)
        sections.compact!

        # Older benches declared environment-phase commands under `environment.setup`.
        if (commands = contents.dig("environment", "setup"))
          sections[:setup] ||= Setup.new
          sections[:setup].commands = Array(commands) + sections[:setup].commands
        end

        new(root, config_path:, parent:, name:, **sections)
      rescue Psych::Exception => e
        raise ConfigError, "#{path}: #{e.message}"
      end
    end

    def initialize(root = Pathname("./"), config_path: Pathname("./bench.yml"), parent: nil, name: nil, version: nil, tasks_dir: "tasks",
                   instruction_suffix: nil, setup: nil, agent: Agent.new,
                   environment: Environment.new, verifier: Verifier.new)
      @root = root
      @config_path = config_path
      @parent = parent
      @name = name
      @version = version
      @tasks_dir = root.join(tasks_dir)
      @instruction_suffix = instruction_suffix
      @setup = setup || Setup.new
      @agent = agent
      @environment = environment
      @environment.dockerfile = root.join(@environment.dockerfile) if @environment.dockerfile
      @environment.dockerfile ||= default_dockerfile unless @environment.image
      @environment.profiles.each_value { it.dockerfile = root.join(it.dockerfile) if it.dockerfile }
      @verifier = verifier
      @verifier.verification ||= root.join(Verifier::VERIFICATION_DIR)
      @concurrency = 4
      @attempts = 1
      @backend = @environment.backend
    end

    def tasks = @tasks ||= parse_tasks

    def load_options(agent: nil, model: nil, max_output_tokens: nil, attempts: nil, concurrency: nil, backend: nil, **)
      @agent.name = agent if agent
      @agent.models = Array(model) if model
      @agent.max_output_tokens = max_output_tokens if max_output_tokens
      @attempts = attempts if attempts
      @concurrency = concurrency if concurrency
      @backend = environment.backend = backend if backend
      tasks.each do |task|
        next if task.config.equal?(self)

        task.config.load_options(agent:, model:, max_output_tokens:, attempts:, concurrency:, backend:)
      end
    end

    def agent_name = agent.name

    def models = agent.models

    # The bench.yml this config reads as, paths resolved: what a bench
    # inheriting from it merges over. Tasks are a bench's own.
    def to_h
      {
        "version" => version,
        "instruction_suffix" => instruction_suffix,
        "setup" => setup.to_h,
        "agent" => agent.to_h,
        "environment" => environment.to_h,
        "verifier" => verifier.to_h
      }.compact
    end

    # Resolved once: an hours-long run reports the bench it started from, not
    # later tree drift.
    def revision
      @revision ||= Revision.detect(root)
    end

    # Digest captures the state of the config and verification files. Used for resuming runs mostly
    def digest
      @digest ||= begin
        sha = Digest::SHA256.new
        sha << TreeDigest.call(verifier.verification)
        [ setup, agent.setup, verifier.setup ].each do |section|
          section.files.each { |local, _| sha << Digest::SHA256.file(local).hexdigest }
        end
        sha << TreeDigest.call(environment.dockerfile.dirname) if environment.dockerfile
        environment.profiles.each_value { sha << TreeDigest.call(it.dockerfile.dirname) if it.dockerfile }
        sha << Digest::SHA256.file(config_path.to_s).hexdigest if config_path.file?
        sha << parent.digest if parent
        sha.hexdigest[0, 16]
      end
    end

    private

    def default_dockerfile
      path = root.join("environment/Dockerfile")
      path.file? ? path : nil
    end

    def parse_tasks
      return [] unless tasks_dir.directory?

      tasks_dir.children.select(&:directory?).sort.map { TaskDefinition.load_from_directory(self, it) }
    end
  end
end
