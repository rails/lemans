# frozen_string_literal: true

module Lemans
  module Environments
    class Daytona
      class Shell
        WAIT_MS = 15_000

        def initialize(toolbox)
          @toolbox = toolbox
        end

        def exec(command, timeout:, env: {})
          env.each_key do |key|
            raise ConfigError, "environment variable #{key.inspect} is not a shell identifier" unless key.to_s.match?(/\A[A-Za-z_]\w*\z/)
          end

          Environment::ExecResult.capture(command) do |output|
            started = now
            budget = (timeout * 1000).ceil if timeout.positive?
            process = @toolbox.request(:post, "processes", params: { waitMs: [ budget || WAIT_MS, WAIT_MS ].min, logs: "text" },
              body: { kind: "exec", argv: [ "bash", "-c", command ], env: env, stdin: "closed", timeoutMs: budget }.compact).body
            path = "processes/#{process.fetch('id')}"
            terminal = process["state"] == "terminal"
            result = terminal ? process : await_exit(path, budget && started + timeout)
            read_output(path, terminal ? process["logs"] : nil, output)
            case result["reason"]
            when "timed_out"
              output.write("<command timed out after #{timeout} seconds>") if output.size.zero?
              124
            when "signaled"
              result["exitCode"] || 128 + Signal.list.fetch(result.fetch("signal").delete_prefix("SIG"))
            when "exited"
              result.fetch("exitCode")
            else
              raise InfrastructureError, "daytona: #{path} ended with #{result['reason'].inspect}"
            end
          end
        end

        private

        def await_exit(path, deadline)
          loop do
            result = @toolbox.request(:get, "#{path}/wait", params: { timeoutMs: WAIT_MS }).body
            return result unless result["reason"] == "timed_out"

            # Both expiry of the HTTP wait and expiry of the command report timed_out.
            process = @toolbox.request(:get, path).body
            return process if process["state"] == "terminal"
            next unless deadline && now >= deadline

            @toolbox.request(:post, "#{path}/signals", body: { signal: "SIGKILL" })
            return result
          end
        end

        def read_output(path, page, output)
          cursor = nil
          loop do
            page ||= @toolbox.request(:get, "#{path}/logs", params: { cursor: }.compact).body
            page.fetch("frames").each do |frame|
              output.write(frame.fetch("data")) if %w[stdout stderr pty].include?(frame["channel"])
            end
            next_cursor = page["nextCursor"]
            break if page["eof"] || !next_cursor || next_cursor == cursor

            cursor = next_cursor
            page = nil
          end
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
