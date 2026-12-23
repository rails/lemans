# frozen_string_literal: true

require "securerandom"
require "time"

module Lemans
  # A single trial result record
  class Result
    class IncompatibleError < StandardError
    end

    class Outcome # :nodoc:
      SCORED = %i[completed agent_timeout step_limit_reached cost_ceiling_reached].freeze
      INVALID = %i[environment_error agent_error accounting_error verifier_error cancelled pending harness_crash].freeze

      ALL = (SCORED + INVALID).freeze

      ALL.each do |outcome|
        define_method(:"#{outcome}?") { name == outcome }
      end

      attr_reader :status, :scored, :detail

      # backward-compat
      alias name status

      alias scored? scored

      def initialize(status, detail = nil)
        status = status.to_sym
        raise IncompatibleError, "Unrecognized outcome: #{status}" unless ALL.include?(status)

        @status = status
        @detail = detail
        @scored = SCORED.include?(status)
      end

      def invalid? = !scored

      def as_json(**)
        {
          name:,
          scored:,
          detail:
        }.compact
      end

      def self.from_json(data)
        status, detail = data.values_at(:name, :detail)
        new(status, detail)
      end
    end

    Usage = Data.define(:input_tokens, :output_tokens, :cached_tokens, :steps, :estimated_cost_usd, :billed_cost_usd) do
      def as_json(**) = to_h

      # A multistep trial's totals; an unknown count or cost in any step makes the sum unknown.
      def +(other) = self.class.new(**members.to_h { [ it, sum(public_send(it), other&.public_send(it)) ] })

      private def sum(left, right)
        left + right if left && right
      end

      def self.unknown = new(**members.to_h { [ it, nil ] })

      def self.zero = new(**members.to_h { [ it, 0 ] })

      def self.from_json(data)
        new(
          input_tokens: data[:input_tokens],
          output_tokens: data[:output_tokens],
          cached_tokens: data[:cached_tokens],
          steps: data[:steps],
          # Fallback for 1.x files (they had only cost_usd: as billed when the provider said, else the registry price)
          estimated_cost_usd: data.fetch(:estimated_cost_usd) { data[:cost_usd] },
          billed_cost_usd: data[:billed_cost_usd]
        )
      end
    end

    class Phase # :nodoc:
      attr_reader :name, :started_at, :finished_at

      alias finished? finished_at

      def initialize(name, started_at: nil, finished_at: nil)
        @name = name.to_sym
        @started_at = started_at || Time.now.utc
        @finished_at = finished_at
      end

      def finish!(time = nil)
        @finished_at = time || Time.now.utc
      end

      def duration = finished_at && (finished_at - started_at).round(1)

      def as_json(**)
        {
          name:,
          started_at: started_at.iso8601(6),
          finished_at: finished_at&.iso8601(6),
          duration:
        }
      end

      def self.from_json(data)
        name, started_at_str, finished_at_str = data.values_at(:name, :started_at, :finished_at)

        started_at = Time.parse(started_at_str) if started_at_str
        finished_at = Time.parse(finished_at_str) if finished_at_str

        new(name, started_at:, finished_at:)
      end
    end

    Revision = Data.define(:commit, :dirty) do
      def as_json(**) = to_h
    end

    Restart = Data.define(:trial, :step, :mode) do
      def initialize(trial:, step:, mode: nil) = super

      def as_json(**) = to_h.compact
    end

    Step = Data.define(:outcome, :usage, :duration) do
      def as_json(**) = { outcome: outcome.as_json, usage: usage.as_json, duration: }.compact

      def self.from_json(data)
        new(outcome: Outcome.from_json(data[:outcome]),
            usage: Usage.from_json(data[:usage] || {}),
            duration: data[:duration])
      end
    end

    # attributes that must be initialized/specified during construction
    attr_reader :id, :task, :agent, :model, :index, :bench,
                :profile_digest, :task_digest, :revision

    attr_accessor :tags, :metadata, :restarted_from, :total_steps
    attr_writer :started_at, :finished_at

    attr_reader :phases, :steps

    # outcome-related attributes (we use setter-like methods, not accessors)
    attr_reader :reward, :features, :outcome, :usage

    def initialize(task:, agent:, model:, id: nil, index: nil, bench: nil,
                   profile_digest: nil, task_digest: nil, revision: nil)
      @task = task
      @agent = agent
      @model = model
      @index = index
      @bench = bench
      @profile_digest = profile_digest
      @task_digest = task_digest
      @revision = revision

      @tags = []
      @metadata = {}
      @phases = []
      @steps = nil
      @total_steps = nil
      @restarted_from = nil

      @id = id || "#{task}__#{SecureRandom.alphanumeric(7)}"
      @outcome = Outcome.new(:pending)
      @usage = Usage.zero
    end

    def phase_started(name, started_at = nil)
      raise ArgumentError, "previous phase hasn't finished yet" if phases.last && !phases.last.finished?

      phases << Phase.new(name, started_at:)
    end

    def phase_finished(name, finished_at = nil)
      raise ArgumentError, "no current phase" if phases.empty?
      raise ArgumentError, "can not finish phase #{name}: current one is #{phases.last.name}" if phases.last.name != name

      phases.last.finish!(finished_at)
    end

    def started_at = @started_at || phases.first&.started_at

    def finished_at = @started_at ? @finished_at : phases.last&.finished_at

    def status = outcome.status

    def detail = outcome.detail

    def pending? = outcome.pending?

    def scored? = outcome.scored?

    def invalid? = outcome.invalid?

    def solved? = reward.to_f.positive?

    def duration
      @duration || (finished_at && started_at && (finished_at - started_at).round(1))
    end

    def completed!(outcome, usage = nil, duration: nil)
      @outcome = outcome.is_a?(Outcome) ? outcome : Outcome.new(outcome)
      @usage = Usage.zero + usage
      @duration = duration if duration
      self
    end

    def step_completed!(outcome, usage = nil, duration: nil)
      outcome = outcome.is_a?(Outcome) ? outcome : Outcome.new(outcome)
      @steps ||= []
      steps << Step.new(outcome:, usage: Usage.zero + usage, duration:)
      # aggregate right away (so we don't lose data on failure)
      completed!(outcome, aggregate_usage)
    end

    def graded!(reward, features: nil)
      @reward = reward
      @features = features
      self
    end

    def failed!(reason, detail, usage: nil)
      # do not override already stored error
      # (in case we have rescue cascades)
      return self if outcome.invalid? && !outcome.pending?

      @usage = aggregate_usage + usage if usage
      @outcome = Outcome.new(reason, detail)
      @reward = nil
      @features = nil
      self
    end

    # A step is settled once the next one started: it passed its gate and left a savepoint.
    def settled_steps
      names = phases.map(&:name)
      settled = (1..steps.to_a.size).count { names.include?(:"agent.#{it + 1}") }
      restarted_from ? [ settled, restarted_from.step - 1 ].max : settled
    end

    # The step whose verification ran last, nil when none did
    def verified_step
      name = phases.reverse.find { it.name.to_s.match?(/\Averifier(\.\d+)?\z/) }&.name
      verified = name.to_s[/\.(\d+)\z/, 1]&.to_i || steps&.size || 1 if name
      target = restarted_from.step if restarted_from&.mode == "reverify"
      [ verified, target ].compact.max
    end

    def restart_step(mode) = mode == :reverify ? verified_step : settled_steps + 1

    # Carries over the steps before `step`; a reverification carries `step` itself too.
    def restart!(source, step:, mode: nil)
      @restarted_from = Restart.new(trial: source.id, step:, mode: mode&.to_s)
      source.phases.each do |phase|
        target = phase.name == :agent || phase.name == :"agent.#{step}"
        break if target && !mode

        phases << phase.dup
        break if target
      end

      carried = mode == :reverify ? step : step - 1
      if source.steps
        source.steps.first(carried).each { step_completed!(it.outcome, it.usage, duration: it.duration) }
      elsif carried.positive?
        # A single-step run graded before keeps its agent outcome; a failed grading lost it.
        completed!(source.scored? ? source.outcome : Outcome.new(:completed), source.usage)
      end
      @usage = source.usage if mode == :recover
      self
    end

    private def aggregate_usage = steps.to_a.map(&:usage).reduce(Usage.zero, :+)

    def as_json(**)
      {
        trial: id, task:, agent:, model:, index:, bench:,
        profile_digest:, task_digest:, revision: revision&.as_json,
        restarted_from: restarted_from&.as_json,
        lemans_version: VERSION,
        tags:, metadata:, phases: phases.map(&:as_json),
        steps: steps&.map(&:as_json), total_steps:,
        reward:, features:, outcome: outcome.as_json, usage: usage.as_json, duration:,
        started_at: started_at&.iso8601(6),
        finished_at: finished_at&.iso8601(6)
      }.compact
    end

    class << self
      def from_json(data)
        result = new(
          **data.slice(:task, :agent, :model, :index, :profile_digest, :task_digest),
          # 0.2.x releases spell the id `run:`.
          id: data[:trial] || data[:run],
          bench: (data[:bench] if data[:bench].is_a?(String)),
          revision: revision_from(data)
        )
        result.tags = data[:tags] || []
        result.metadata = data[:metadata] || {}
        result.restarted_from = Restart.new(**data[:restarted_from]) if data[:restarted_from]
        result.total_steps = data[:total_steps]
        result.started_at = Time.parse(data[:started_at]) if data[:started_at]
        result.finished_at = Time.parse(data[:finished_at]) if data[:finished_at]
        phases_from(data).each { result.phases << it }

        # Steps first: the stored outcome/usage below override the aggregates.
        data[:steps]&.map { Step.from_json(it) }&.each do |step|
          result.step_completed!(step.outcome, step.usage, duration: step.duration)
        end

        if data[:outcome]
          result.completed!(
            Outcome.from_json(data[:outcome]),
            Usage.from_json(data[:usage] || {}),
            # The recorded duration wins over the one derived from phases:
            # older writers timed a slightly wider span.
            duration: data[:duration] || data[:duration_sec]
          )
        end

        unless data[:reward].nil?
          # 1.x releases kept the fractional grade apart, as `credit:`.
          result.graded!(data[:credit] || data[:reward], features: data[:features]&.transform_keys(&:to_s))
        end
        result
      end

      def from_task(definition, **)
        config = definition.config
        result = new(
          task: definition.name,
          bench: config.name,
          agent: config.agent_name,
          model: config.models.first,
          profile_digest: config.digest,
          task_digest: definition.digest,
          revision: config.revision,
          **
        )
        result.tags = definition.tags
        result.metadata = definition.metadata
        result.total_steps = definition.steps if definition.multistep?
        result
      end

      private

      # Legacy files spell revision `bench:`.
      def revision_from(data)
        raw = data[:revision] || data[:bench]
        Revision.new(commit: raw[:commit], dirty: raw[:dirty]) if raw.is_a?(Hash)
      end

      # Legacy files record phases as a name-keyed mapping.
      def phases_from(data)
        case (raw = data[:phases])
        when Hash then raw.map { |name, times| Phase.from_json({ name: }.merge(times)) }
        when Array then raw.map { Phase.from_json(it) }
        else []
        end
      end
    end
  end
end
