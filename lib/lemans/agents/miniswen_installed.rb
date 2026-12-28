# frozen_string_literal: true

require "json"
require "rubygems/package"
require "shellwords"
require "tempfile"

module Lemans
  module Agents
    # Runs the miniswen CLI inside the sandbox instead of driving the loop
    # harness-side: the gem is installed while the network is still open, the
    # run writes a results file, and the harness downloads it back into the
    # same Result the shared ATIF tail already knows how to report.
    class MiniswenInstalled < Miniswen
      NAME = "miniswen-installed"
      RESULTS_PATH = "/tmp/lemans-miniswen.result.json"
      HISTORY_PATH = "/tmp/lemans-miniswen.history.json"
      INSTALL_TIMEOUT_SEC = 300
      # The CLI enforces max-time itself, but between steps only: a command
      # started just before the deadline runs to its own exec timeout first,
      # and the outer exec must outlast that too. The slack covers startup.
      EXEC_SLACK_SEC = 60

      def install(_task, environment)
        # Allows to use a locally built miniswen gem before publishing it to RubyGems.
        if (path = ENV["LEMANS_MINISWEN_GEM"])
          spec = Gem::Package.new(path).spec
          unless spec.name == "miniswen" && spec.version.to_s == ::Miniswen::VERSION
            raise ConfigError, "LEMANS_MINISWEN_GEM must contain miniswen #{::Miniswen::VERSION}, got #{spec.full_name}"
          end
          remote = "/tmp/lemans-miniswen.gem"
          environment.upload(path, remote)
          environment.exec!("trap 'rm -f #{remote}' EXIT; gem install #{remote} --no-document", timeout: INSTALL_TIMEOUT_SEC)
        else
          environment.exec!("gem install miniswen -v #{::Miniswen::VERSION} --conservative --no-document", timeout: INSTALL_TIMEOUT_SEC)
        end
        environment.exec("miniswen _#{::Miniswen::VERSION}_ --refresh-registry", timeout: INSTALL_TIMEOUT_SEC)
      rescue Gem::Package::FormatError => e
        raise ConfigError, "LEMANS_MINISWEN_GEM: #{e.message}"
      end

      private

      # An in-sandbox run self-reports: everything but the verifier's reward
      # comes from a file the sandbox wrote.
      def obtain_result(task, environment, history, &log_collector)
        upload_history(environment, history) if history
        command = "rm -f #{RESULTS_PATH} && #{command_for(task, history:)}"
        run = environment.exec(command, timeout: outer_timeout, env: provider_env(environment))
        run.open_output(&log_collector)

        result = begin
          Tempfile.create(%w[miniswen .result.json]) do |file|
            environment.download(RESULTS_PATH, file.path)
            @raw_result = File.read(file.path)
            ::Miniswen::Agent::Result.from_h(JSON.parse(@raw_result))
          end
        rescue StandardError => e
          raise InfrastructureError,
                "miniswen-installed: no usable result file (exit #{run.exit_code}, #{e.message}): " \
                "#{run.output(limit: 2000)}"
        end
        [ result, OUTCOME_FOR_STATUS.fetch(result.status) ]
      end

      def raw_result_for(_run_result) = @raw_result

      def outer_timeout
        return 0 if profile.timeout.zero?

        profile.timeout + profile.exec_timeout + EXEC_SLACK_SEC
      end

      # A missing credential fails the run before the sandbox executes
      # anything: it is the operator's configuration to fix, not a trial result.
      def provider_env(environment)
        agent_for(environment).provider_env
      rescue RubyLLM::ConfigurationError => e
        raise ConfigError, "miniswen-installed: #{e.message}"
      end

      def allowed_hosts
        policy = profile.environment.network
        policy.mode == "allowlist" ? policy.domains : []
      end

      def upload_history(environment, history)
        Tempfile.create(%w[miniswen .history.json]) do |file|
          file.write(JSON.generate(history.to_h))
          file.flush
          environment.upload(file.path, HISTORY_PATH)
        end
      end

      def command_for(task, history: nil)
        argv = [ "miniswen", "_#{::Miniswen::VERSION}_", "--no-refresh-registry", "--jail",
                "-m", model.to_s,
                *(history ? [ "--continue-from", HISTORY_PATH ] : [ "-p", task.instruction ]),
                "--results-path", RESULTS_PATH,
                "--max-steps", profile.step_limit, "--max-time", profile.timeout,
                "--exec-timeout", profile.exec_timeout,
                "--max-output-tokens", profile.max_output_tokens ]
        argv += [ "--max-cost", profile.cost_limit ] if profile.cost_limit
        argv += [ "--workdir", task.environment.workdir ]
        argv << "--public-network" if profile.environment.network.public?
        argv += [ "--allow-hosts", allowed_hosts.join(",") ] if allowed_hosts.any?
        argv.map { Shellwords.escape(it.to_s) }.join(" ")
      end
    end
  end
end
