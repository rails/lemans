# frozen_string_literal: true

require "json"
require "shellwords"
require "stringio"

class OpenCodeAgent < Lemans::Agent
  NAME = "opencode"
  VERSION = "1.19.6"
  STATE = "/run/lemans-opencode"
  # Creating ~/.opencode makes OpenCode wait for an npm install before loading plugins.
  PATH = 'export PATH="${HOME:-/root}/.opencode/bin:$PATH:${HOME:-/root}/.local/bin"'

  def initialize(...)
    super

    @key = ENV["OPENROUTER_API_KEY"]
    raise Lemans::ConfigError, "opencode: export OPENROUTER_API_KEY" if @key.to_s.strip.empty?
    @model_id, @effort = model.to_s.split("#", 2)
    unless @model_id&.match?(%r{\Aopenrouter/[^/]+/.+})
      raise Lemans::ConfigError, "opencode: expected openrouter/<author>/<model>"
    end
    if @effort && (@effort.strip.empty? || @effort.include?("#"))
      raise Lemans::ConfigError, "opencode: expected a single effort after #"
    end
    policy = profile.environment.network
    unless policy.public? || policy.domains.include?("openrouter.ai")
      raise Lemans::ConfigError, "opencode: the agent network must reach openrouter.ai"
    end
    if policy.public? || policy.domains.include?("mcp.exa.ai")
      @search_flag = "OPENCODE_ENABLE_EXA"
    elsif policy.domains.include?("search.parallel.ai")
      @search_flag = "OPENCODE_ENABLE_PARALLEL"
    else
      warn "opencode: web search needs mcp.exa.ai or search.parallel.ai on the agent network"
    end

    order = ENV["LEMANS_PROVIDER_ORDER"] || ENV["OPENROUTER_PROVIDER_ORDER"]
    @order = order.to_s.split(",").map(&:strip).reject(&:empty?)
    info = model_info
    requested = profile.max_output_tokens
    @output_limit = [
      requested&.positive? ? requested : 131_072,
      info&.max_output_tokens
    ].compact.min
    if info&.price(:input) && info.price(:output)
      @pricing = { input: info.price(:input), output: info.price(:output),
                   cache_read: info.price(:cache_read) || info.price(:input), cache_write: info.price(:cache_write) || info.price(:input),
                   registry: Miniswen.registry_revision, priced_as: @model_id }
    end

    @exec_timeout_ms = (profile.exec_timeout * 1000).ceil if profile.exec_timeout&.positive?
    limits = []
    limits << :step_limit if profile.step_limit&.positive?
    limits << :cost_limit if profile.cost_limit
    warn "#{name} plugin does not support #{limits.map { "agent.#{it}" }.join(", ")} during execution." unless limits.empty?
  end

  def install(_task, environment)
    installed = environment.exec!(<<~SH, timeout: 300)
      set -e -o pipefail
      #{PATH}
      if ! command -v opencode >/dev/null; then
        case "$(uname -m)" in
          x86_64) arch=x64 ;;
          aarch64|arm64) arch=arm64 ;;
          *) echo "Unsupported OpenCode architecture"; exit 1 ;;
        esac
        package="opencode-linux-$arch"
        dir="${HOME:-/root}/.local/bin"
        mkdir -p "$dir"
        curl -fsSL "https://registry.npmjs.org/$package/-/$package-#{VERSION}.tgz" | tar -xz -C "$dir" --strip-components=2 package/bin/opencode
      fi
      OPENCODE_DISABLE_MODELS_FETCH=1 opencode --version
    SH
    @version = installed.output.lines.last.to_s.strip
  end

  def run(task, environment, history: nil, &log_collector)
    argv = [ "opencode", "run", "--format", "json", "--agent", "build", "--auto", "--thinking", "--model", @model_id, "--", task.instruction ]
    command = "#{PATH}; cd #{Shellwords.escape(task.environment.workdir)} && exec #{argv.shelljoin} </dev/null"
    environment.exec!("mkdir -m 700 #{STATE}")
    begin
      install_hooks(environment)
      before = memory_stats(environment)
      finished = environment.exec(command, timeout:, env: run_env)
      output = finished.output.gsub(@key, "[REDACTED]")
      StringIO.open(output, &log_collector) if log_collector

      after = memory_stats(environment)
      events = Trajectory.parse_main_events(output)
      subagents = {}
      subagents = read_subagents(environment) if finished.exit_code == 124 || events.any? { it.dig("part", "tool") == "task" }
    ensure
      environment.exec!("rm -rf -- #{STATE}")
    end

    trajectory = Trajectory.new(task.instruction, model, @version, events, pricing: @pricing, subagents:)
    usage = trajectory.usage
    failure = events.find { it["type"] == "error" }
    if finished.exit_code == 124
      status = :agent_timeout
    elsif failure || !finished.success? || !trajectory.complete?
      status = :agent_error
      diagnostic = failure&.dig("error", "data", "message") || failure&.dig("error", "name")
      if finished.exit_code == 137
        diagnostic ||= "process killed (SIGKILL)"
        if before[:oom_kill] && after[:oom_kill] && after[:oom_kill] > before[:oom_kill]
          diagnostic = "#{diagnostic} (cgroup OOM kill count increased)"
        end
      end
      diagnostic ||= trajectory.diagnostic || output[-1000..] || output
      error = "opencode: incomplete run (exit #{finished.exit_code}): #{diagnostic}"
    else
      status = :completed
    end
    outcome = Lemans::Result::Outcome.new(status, error)
    raw = { model:, version: @version, provider_order: @order, events:, exit_code: finished.exit_code,
            outcome: status, error:, usage: usage.as_json, max_output_tokens: @output_limit,
            pricing: @pricing, pricing_unit: "USD per million tokens" }
    raw[:subagents] = subagents if subagents.any?
    raw[:exec_timeout_ms] = @exec_timeout_ms if @exec_timeout_ms
    raw[:memory] = { before:, after: } unless before.empty? && after.empty?
    Response.new(outcome:, usage:, error:, trajectory:, raw_result: JSON.generate(raw))
  end

  private

  # `opencode run --format json` only streams the parent session.
  def read_subagents(environment)
    query = <<~SQL
      SELECT session.parent_id AS parentID, part.session_id AS sessionID, part.message_id AS messageID,
             message.data ->> 'role' AS role, message.data ->> 'modelID' AS modelID, part.data
      FROM part JOIN session ON session.id = part.session_id JOIN message ON message.id = part.message_id
      WHERE session.parent_id IS NOT NULL AND part.data ->> 'type' IN ('text','reasoning','tool','step-start','step-finish')
      ORDER BY part.id
    SQL
    env = run_env.except("OPENROUTER_API_KEY", "OPENCODE_CONFIG_CONTENT")
    result = environment.exec("#{PATH}; exec opencode db --format json #{Shellwords.escape(query)}", env:)
    return {} unless result.success?

    JSON.parse(result.output.gsub(@key, "[REDACTED]")).map do |row|
      part = JSON.parse(row.delete("data"))
      part["messageID"] = row.delete("messageID")
      type = part.fetch("type").tr("-", "_")
      type = "tool_use" if type == "tool"
      type = "user" if row.delete("role") == "user"
      row.merge("type" => type, "part" => part)
    end.group_by { it.fetch("sessionID") }
  rescue JSON::ParserError, Lemans::InfrastructureError
    {}
  end

  def install_hooks(environment)
    # OpenCode waits for npm when loading plugins. This hook has no dependencies.
    environment.exec!(<<~SH)
      set -e
      mkdir -p #{STATE}/config/opencode
      echo offline=true > #{STATE}/config/opencode/.npmrc
      cat > #{STATE}/hooks.js <<'JS'
      export const Lemans = async () => {
        const parents = new Map()
        const userMessages = new Set()
        const timeout = #{@exec_timeout_ms.to_json}
        return {
          "tool.execute.before": async ({ tool }, { args }) => {
            if (tool === "bash" && timeout) args.timeout = Math.min(args.timeout ?? 120000, timeout)
          },
          event: async ({ event }) => {
            const { sessionID, info, part, error } = event.properties
            if (event.type === "session.created" && info.parentID) parents.set(info.id, info.parentID)
            const parentID = parents.get(sessionID)
            if (!parentID) return

            const emit = (type) => {
              process.stdout.write(JSON.stringify({ type, timestamp: Date.now(), sessionID, parentID, part, error }) + "\\n")
            }
            if (event.type === "session.error") emit("error")
            if (event.type === "message.updated" && info.role === "user") userMessages.add(info.id)
            if (event.type !== "message.part.updated") return

            if (part.type === "step-start" || part.type === "step-finish") emit(part.type.replace("-", "_"))
            if (part.type === "tool" && ["completed", "error"].includes(part.state.status)) emit("tool_use")
            if (part.type === "text" && userMessages.has(part.messageID)) emit("user")
            else if ((part.type === "text" || part.type === "reasoning") && part.time?.end) emit(part.type)
          },
        }
      }
      JS
    SH
  end

  def memory_stats(environment)
    result = environment.exec(<<~SH, timeout: 5)
      for field in peak current max; do
        file="/sys/fs/cgroup/memory.$field"
        if [ -r "$file" ]; then read -r value < "$file" && echo "$field $value"; fi
      done
      if [ -r /sys/fs/cgroup/memory.events ]; then grep '^oom' /sys/fs/cgroup/memory.events; fi
      awk '$1 == "oom_kill" { print "kernel_oom_kill", $2 }' /proc/vmstat
    SH
    result.output.scan(/^(peak|current|max|oom|oom_kill|kernel_oom_kill) (\d+)$/).to_h { |key, value| [ key.to_sym, value.to_i ] }
  rescue Lemans::InfrastructureError
    {}
  end

  def model_info
    RubyLLM.models.find(@model_id.delete_prefix("openrouter/"), provider: "openrouter")
  rescue RubyLLM::ModelNotFoundError
    nil
  end

  def run_env
    config = { enabled_providers: [ "openrouter" ], small_model: @model_id, share: "disabled",
               agent: { title: { disable: true } }, plugin: [ "file://#{STATE}/hooks.js" ] }
    options = {}
    options[:reasoning] = { effort: @effort } if @effort
    options[:provider] = { order: @order, allow_fallbacks: false } unless @order.empty?
    unless options.empty?
      config[:provider] = { openrouter: { models: { @model_id.delete_prefix("openrouter/") => { options: } } } }
    end
    env = { "OPENROUTER_API_KEY" => @key, "OPENCODE_CONFIG_CONTENT" => JSON.generate(config),
            "OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX" => @output_limit.to_s,
            "OPENCODE_DISABLE_AUTOUPDATE" => "1", "OPENCODE_DISABLE_MODELS_FETCH" => "1",
            "XDG_DATA_HOME" => "#{STATE}/data", "XDG_CACHE_HOME" => "#{STATE}/cache",
            "XDG_CONFIG_HOME" => "#{STATE}/config", "XDG_STATE_HOME" => "#{STATE}/state" }
    env[@search_flag] = "1" if @search_flag
    env
  end

  class Trajectory
    attr_accessor :session_id
    attr_reader :usage

    def self.parse_main_events(output)
      output.each_line.filter_map do |line|
        event = JSON.parse(line)
        next unless event.is_a?(Hash) && !event["parentID"]

        event if event["sessionID"] || event["type"]
      rescue JSON::ParserError
        next
      end
    end

    def initialize(instruction, model, version, events, pricing: nil, subagents: {})
      @model = model
      @pricing = pricing
      @version = version
      @session_id = events.find { it["sessionID"] }&.fetch("sessionID")

      @steps = []
      @steps << { step_id: 1, source: "user", message: instruction } if instruction
      @usage = Lemans::Result::Usage.unknown
      @children = subagents.select { |_, records| records.first["parentID"] == session_id }.transform_values do |records|
        id = records.find { it["modelID"] }&.fetch("modelID")
        if id && "openrouter/#{id}" != model.split("#", 2).first
          self.class.new(nil, "openrouter/#{id}", version, records, subagents:)
        else
          self.class.new(nil, model, version, records, pricing:, subagents:)
        end
      end

      events.each_with_index do |event, index|
        part = event["part"]
        next unless part
        if event["type"] == "user"
          @steps << { step_id: @steps.size + 1, source: "user", message: part["text"] }
          next
        end
        if event["type"] == "step_start"
          next if index.positive? && repeated_start?(events[index - 1], event)

          @steps << { step_id: @steps.size + 1, source: "agent", message: "", model_name: model }
          @reason = nil
        end
        step = @steps.last
        next unless step && step[:source] == "agent"
        case event["type"]
        when "text" then step[:message] += part["text"]
        when "reasoning" then step[:reasoning_content] = part["text"]
        when "tool_use"
          state = part.fetch("state")
          id = part["callID"]
          (step[:tool_calls] ||= []) << { tool_call_id: id, function_name: part["tool"], arguments: state["input"] }
          observation = step[:observation] ||= { results: [] }
          result = { source_call_id: id, content: state["output"] || state["error"] }
          if part["tool"] == "task" && (child = state.dig("metadata", "sessionId"))
            if @children.key?(child)
              result[:subagent_trajectory_ref] = [ { trajectory_id: child } ]
            else
              @missing_child = true
            end
          end
          observation[:results] << result
        when "step_finish"
          @reason = part["reason"]
          record_usage(step, part)
          @missing_metrics ||= step[:step_id] unless step[:metrics]
        end
      end
      @usage = @missing_child || @missing_metrics ? Lemans::Result::Usage.unknown : @children.values.sum(@usage, &:usage)
    end

    def complete? = @reason == "stop" && usage.steps && @steps.drop(1).all? { it[:metrics] }

    def diagnostic
      if (step = @steps.drop(1).find { !it[:metrics] })
        missing = step[:step_id] == @missing_metrics ? "usage metrics" : "step_finish"
        return "step #{step[:step_id]} missing #{missing}"
      end
      return "missing subagent usage" if @reason == "stop" && !usage.steps
      return unless @reason == "length"
      metrics = @steps.last[:metrics]
      return "output token limit reached" unless metrics

      "output token limit reached (#{metrics[:completion_tokens]} tokens, including #{metrics.dig(:extra, :reasoning_tokens)} reasoning)"
    end

    def to_atif
      { schema_version: "ATIF-v1.7", session_id:, agent: { name: NAME, version: @version, model_name: @model }, steps: @steps,
        subagent_trajectories: (@children.map { |id, child| child.to_atif.merge(trajectory_id: id) } if @children.any?),
        final_metrics: { total_steps: usage.steps, total_prompt_tokens: usage.input_tokens, total_completion_tokens: usage.output_tokens,
                         total_cached_tokens: usage.cached_tokens, total_cost_usd: usage.estimated_cost_usd }.compact }.compact
    end

    private

    def repeated_start?(previous, event)
      return false unless previous["type"] == "step_start"

      session = event["sessionID"]
      message = event.dig("part", "messageID")
      return false if session.to_s.empty? || message.to_s.empty?

      previous["sessionID"] == session && previous.dig("part", "messageID") == message &&
        previous.dig("part", "snapshot") == event.dig("part", "snapshot")
    end

    def record_usage(step, part)
      tokens = part["tokens"]
      return unless tokens && tokens["input"] && tokens["output"]

      cached = tokens.dig("cache", "read").to_i
      written = tokens.dig("cache", "write").to_i
      reasoning = tokens["reasoning"].to_i
      input = tokens["input"] + cached + written
      output = tokens["output"] + reasoning
      cost = if part["cost"]&.positive?
        part["cost"]
      elsif @pricing
        (tokens["input"] * @pricing[:input] + cached * @pricing[:cache_read] +
          written * @pricing[:cache_write] + output * @pricing[:output]) / 1_000_000.0
      end
      step[:metrics] = { prompt_tokens: input, completion_tokens: output, cached_tokens: cached,
                         extra: { reasoning_tokens: reasoning, cache_write_tokens: written, estimated_cost_usd: cost } }
      call = Lemans::Result::Usage.new(input_tokens: input, output_tokens: output, cached_tokens: cached, steps: 1,
                                      estimated_cost_usd: cost, billed_cost_usd: nil)
      @usage = usage.steps ? usage + call : call
    end
  end
end

Lemans::Agents.register(OpenCodeAgent::NAME, OpenCodeAgent)
