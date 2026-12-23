# frozen_string_literal: true

require "test_helper"
require "json"

class ResultTest < Minitest::Test
  def build_result(**) = Lemans::Result.new(task: "hello-world", agent: "oracle", model: "m/model-a", index: 1, **)

  def test_lifecycle
    result = build_result

    assert_predicate result.outcome, :pending?
    assert_predicate result, :invalid?

    result.phase_started(:agent)
    result.phase_finished(:agent)
    result.completed!(:completed, Lemans::Result::Usage.zero)
    result.graded!(0.5)

    assert_predicate result, :scored?
    assert_equal :completed, result.status
    assert_in_delta 0.5, result.reward
    assert_predicate result, :solved?
    assert_kind_of Float, result.duration

    result.graded!(0.0)

    refute_predicate result, :solved?
  end

  def test_failures_do_not_cascade
    result = build_result
    result.failed!(:agent_error, "first")
    result.failed!(:environment_error, "second")

    assert_equal :agent_error, result.status
    assert_equal "first", result.detail
    assert_nil result.reward
    refute_predicate result, :solved?
  end

  def test_phases_enforce_order
    result = build_result
    result.phase_started(:one)

    assert_raises(ArgumentError) { result.phase_started(:two) }
    assert_raises(ArgumentError) { result.phase_finished(:two) }

    result.phase_finished(:one)

    assert_raises(ArgumentError) { build_result.phase_finished(:one) }
  end

  def test_trial_and_phase_durations
    result = build_result
    start = Time.utc(2026, 12, 1, 0, 0, 0, 125_000)
    result.phase_started(:environment_setup, start)
    assert_nil result.duration
    assert_nil result.as_json.fetch(:phases).first.fetch(:duration)

    result.phase_finished(:environment_setup, start + 1.25)
    result.phase_started(:agent, start + 2)
    result.phase_finished(:agent, start + 5.75)
    result.phase_started(:verifier, start + 6)
    result.phase_finished(:verifier, start + 8.25)

    data = JSON.parse(JSON.generate(result.as_json), symbolize_names: true)
    assert_equal 8.3, data.fetch(:duration)
    assert_equal [ 1.3, 3.8, 2.3 ], data.fetch(:phases).map { it.fetch(:duration) }
    assert_equal data[:duration], (Time.iso8601(data[:finished_at]) - Time.iso8601(data[:started_at])).round(1)

    data[:phases].each { it.delete(:duration) }
    restored = Lemans::Result.from_json(data)
    assert_equal [ 1.3, 3.8, 2.3 ], restored.as_json.fetch(:phases).map { it.fetch(:duration) }
  end

  def test_usage_plus
    first = Lemans::Result::Usage.new(input_tokens: 100, output_tokens: 10, cached_tokens: 50, steps: 3,
                                      estimated_cost_usd: 0.5, billed_cost_usd: 0.01)
    second = Lemans::Result::Usage.new(input_tokens: 200, output_tokens: 20, cached_tokens: 60, steps: 4,
                                       estimated_cost_usd: 0.25, billed_cost_usd: 0.0)
    total = first + second

    assert_raises(ArgumentError) { Lemans::Result::Usage.new(**first.to_h.except(:billed_cost_usd)) }
    legacy = first.to_h.except(:estimated_cost_usd).merge(cost_usd: 0.5, cost_source: { name: "provider_reported" }, reasoning_tokens: 2, cache_write_tokens: 4)
    assert_equal first, Lemans::Result::Usage.from_json(legacy)
    assert_nil Lemans::Result::Usage.from_json(legacy.merge(estimated_cost_usd: nil)).estimated_cost_usd
    assert_nil Lemans::Result::Usage.from_json(legacy.except(:billed_cost_usd)).billed_cost_usd
    assert_equal %i[input_tokens output_tokens cached_tokens steps estimated_cost_usd billed_cost_usd], first.as_json.keys
    assert_equal 300, total.input_tokens
    assert_equal 30, total.output_tokens
    assert_equal 110, total.cached_tokens
    assert_equal 7, total.steps
    assert_in_delta 0.75, total.estimated_cost_usd
    assert_in_delta 0.01, total.billed_cost_usd
    assert_equal total, total + Lemans::Result::Usage.zero
    assert_equal total, Lemans::Result::Usage.zero + total

    assert_equal total.with(estimated_cost_usd: nil), first + second.with(estimated_cost_usd: nil)
    assert_equal first.with(billed_cost_usd: nil), first + Lemans::Result::Usage.zero.with(billed_cost_usd: nil)
  end

  def test_step_completed
    result = build_result
    usage = Lemans::Result::Usage.new(input_tokens: 10, output_tokens: 5, cached_tokens: 0, steps: 2,
                                      estimated_cost_usd: 0.1, billed_cost_usd: 0.02)
    result.step_completed!(:completed, usage, duration: 3.0)

    assert_equal :completed, result.status
    assert_predicate result, :scored?
    assert_equal usage, result.usage

    result.step_completed!(:step_limit_reached, usage, duration: 4.0)

    assert_equal 2, result.steps.size
    assert_equal %i[completed step_limit_reached], result.steps.map { it.outcome.status }
    assert_equal [ 3.0, 4.0 ], result.steps.map(&:duration)

    assert_equal :step_limit_reached, result.status
    assert_equal 4, result.usage.steps
    assert_in_delta 0.2, result.usage.estimated_cost_usd
    stored = Lemans::Result.from_json(JSON.parse(JSON.generate(result.as_json), symbolize_names: true))
    assert_in_delta 0.04, stored.usage.billed_cost_usd
    assert_in_delta 0.02, stored.steps.last.usage.billed_cost_usd
    result.step_completed!(:completed, usage.with(billed_cost_usd: nil))
    assert_in_delta 0.3, result.usage.estimated_cost_usd
    assert_nil result.as_json.fetch(:usage).fetch(:billed_cost_usd)
  end

  def test_missing_session_usage_stays_unknown
    result = build_result
    unknown = { input_tokens: nil, output_tokens: nil, cached_tokens: nil, steps: nil, estimated_cost_usd: nil, billed_cost_usd: nil }
    assert_equal({ input_tokens: 0, output_tokens: 0, cached_tokens: 0, steps: 0, estimated_cost_usd: 0.0, billed_cost_usd: 0.0 },
                 result.as_json.fetch(:usage))
    assert_equal unknown, build_result.completed!(:completed).as_json.fetch(:usage)

    [ Lemans::Result::Usage.zero, nil, Lemans::Result::Usage.zero ].each do |usage|
      result.step_completed!(:completed, usage)
    end
    data = JSON.parse(JSON.generate(result.as_json), symbolize_names: true)
    assert_equal unknown, data.fetch(:usage)
    assert_equal unknown, data.fetch(:steps)[1].fetch(:usage)

    data.delete(:usage)
    data.fetch(:steps)[1].delete(:usage)
    stored = Lemans::Result.from_json(data)

    assert_equal unknown, stored.usage.as_json
    assert_equal [ 0, nil, 0 ], stored.steps.map { it.usage.steps }
  end

  def test_incomplete_usage
    usage = Lemans::Result::Usage.new(input_tokens: 10, output_tokens: 3, cached_tokens: 0, steps: 1,
                                      estimated_cost_usd: 0.25, billed_cost_usd: 0.125)
    usage.members.each do |field|
      incomplete = usage.with(field => nil)
      single = build_result.completed!(:completed, incomplete).graded!(1.0)
      multistep = build_result.step_completed!(:completed, usage)
      multistep.step_completed!(:completed, incomplete)
      multistep.step_completed!(:completed, usage)

      assert_equal 1.0, single.reward
      assert_equal incomplete.to_h, single.as_json.fetch(:usage)
      assert_equal [ usage, incomplete, usage ], multistep.steps.map(&:usage)
      assert_equal (usage + usage + usage).with(field => nil), multistep.usage
      stored = Lemans::Result.from_json(JSON.parse(JSON.generate(multistep.as_json), symbolize_names: true))
      assert_equal multistep.usage, stored.usage
    end
  end

  def test_json_round_trip
    result = build_result
    result.phase_started(:agent)
    result.phase_finished(:agent)
    result.completed!(:completed, Lemans::Result::Usage.zero)
    result.graded!(0.8)

    data = JSON.parse(JSON.generate(result.as_json), symbolize_names: true)
    restored = Lemans::Result.from_json(data)

    assert_equal Lemans::VERSION, data[:lemans_version]
    assert_equal result.id, restored.id
    assert_equal 1, restored.index
    assert_equal :completed, restored.status
    assert_predicate restored, :scored?
    assert_in_delta 0.8, restored.reward
    assert_equal %i[agent], restored.phases.map(&:name)
    assert_equal 0, restored.usage.steps
  end

  def test_reads_legacy_result_json
    data = {
      trial: "t__abc1234", task: "t", agent: "oracle", model: "m",
      reward: 1.0, outcome: { name: "completed", scored: true },
      duration_sec: 12.3, bench: { commit: "abc", dirty: false },
      profile_digest: "0" * 16, task_digest: "1" * 16,
      phases: { environment_setup: { started_at: "2026-08-19T00:00:00Z", finished_at: "2026-08-19T00:01:00Z" } }
    }
    result = Lemans::Result.from_json(data)

    assert_equal :completed, result.status
    assert_predicate result, :scored?
    assert_in_delta 1.0, result.reward
    assert_in_delta 0.7, Lemans::Result.from_json({ **data, credit: 0.7 }).reward
    assert_in_delta 12.3, result.duration
    assert_equal "abc", result.revision.commit
    assert_nil result.bench
    named = Lemans::Result.from_json(data.merge(bench: "toolbox"))
    assert_equal "toolbox", named.as_json[:bench]
    assert_nil named.revision
    assert_equal %i[environment_setup], result.phases.map(&:name)
  end

  def failed_multistep_result
    usage = Lemans::Result::Usage.new(input_tokens: 10, output_tokens: 5, cached_tokens: 0, steps: 2,
                                      estimated_cost_usd: 0.1, billed_cost_usd: nil)
    source = build_result
    t0 = Time.utc(2026, 10, 5, 7, 0, 0)
    [ [ :environment_setup, 0, 10 ], [ :"agent.1", 10, 100 ], [ :"verifier.1", 105, 120 ],
      [ :"agent.2", 122, 200 ], [ :"verifier.2", 205, 220 ], [ :"agent.3", 222, 230 ] ].each do |name, from, to|
      source.phase_started(name, t0 + from)
      source.phase_finished(name, t0 + to)
    end
    3.times { source.step_completed!(:completed, usage, duration: 1.0) }
    source.failed!(:agent_error, "the provider went away")
  end

  def test_restart
    source = failed_multistep_result
    result = build_result.restart!(source, step: 3)

    assert_equal 2, source.settled_steps
    assert_equal 0, build_result.settled_steps
    assert_equal 2, source.verified_step
    assert_nil build_result.verified_step

    assert_equal Lemans::Result::Restart.new(trial: source.id, step: 3), result.restarted_from
    assert_equal source.steps.first(2), result.steps
    assert_in_delta 0.2, result.usage.estimated_cost_usd

    restored = Lemans::Result.from_json(JSON.parse(JSON.generate(result.as_json), symbolize_names: true))

    assert_equal result.restarted_from, restored.restarted_from
    assert_nil Lemans::Result.from_json(JSON.parse(JSON.generate(source.as_json), symbolize_names: true)).restarted_from
  end

  def test_restart_preserves_phase_timestamps
    source = failed_multistep_result
    original = source.phases.map(&:as_json)
    now = Time.utc(2026, 10, 6, 12)
    result = build_result.restart!(source, step: 2, mode: :reverify)

    result.started_at = now - 32.5
    result.phase_started(:"verifier.2", now - 4.75)
    result.phase_finished(:"verifier.2", now)
    result.finished_at = now + 1
    restored = Lemans::Result.from_json(JSON.parse(JSON.generate(result.as_json), symbolize_names: true))

    assert_equal %i[environment_setup agent.1 verifier.1 agent.2 verifier.2], restored.phases.map(&:name)
    assert_equal original.first(4), restored.phases.first(4).map(&:as_json)
    assert_equal now - 4.75, restored.phases.last.started_at
    assert_equal now - 32.5, restored.started_at
    assert_equal now + 1, restored.finished_at
    assert_in_delta 33.5, restored.duration
    assert_equal original, source.phases.map(&:as_json)
  end

  def test_restart_boundaries_after_failed_replay
    source = failed_multistep_result

    [ nil, :recover, :reverify ].each do |mode|
      result = build_result.restart!(source, step: 3, mode:)
      result.failed!(:verifier_error, "gate scored zero")
      restored = Lemans::Result.from_json(JSON.parse(JSON.generate(result.as_json), symbolize_names: true))

      assert_equal 2, restored.settled_steps
      assert_equal(mode == :reverify ? 3 : 2, restored.verified_step)
      assert_equal source.phases.first(mode ? 6 : 5).map(&:as_json), restored.phases.map(&:as_json)
      assert_equal source.steps.first(mode == :reverify ? 3 : 2).map(&:as_json), restored.steps.map(&:as_json)
      assert_in_delta(mode ? 0.3 : 0.2, restored.usage.estimated_cost_usd)
    end
  end

  def test_total_steps
    halted = failed_multistep_result

    assert_nil build_result.total_steps
    assert_nil halted.total_steps

    halted.total_steps = 5
    restored = Lemans::Result.from_json(JSON.parse(JSON.generate(halted.as_json), symbolize_names: true))

    assert_equal 5, restored.total_steps
  end

  def test_features
    result = build_result.completed!(:completed, Lemans::Result::Usage.zero)
    result.graded!(1.0, features: { "migrations" => true, "archspec" => false })
    restored = Lemans::Result.from_json(JSON.parse(JSON.generate(result.as_json), symbolize_names: true))

    assert_equal({ "migrations" => true, "archspec" => false }, restored.features)

    restored.failed!(:verifier_error, "the tests crashed")

    assert_nil restored.features
    assert_nil Lemans::Result.from_json(JSON.parse(JSON.generate(build_result.as_json), symbolize_names: true)).features
  end

  def test_restart_modes
    source = failed_multistep_result

    recovered = build_result.restart!(source, step: 3, mode: :recover)

    assert_equal "recover", recovered.restarted_from.mode
    assert_equal source.steps.first(2), recovered.steps

    # A reverification carries the graded step along with its agent phase.
    reverified = build_result.restart!(source, step: 2, mode: :reverify)

    assert_equal source.steps.first(2), reverified.steps
    assert_in_delta 0.2, reverified.usage.estimated_cost_usd

    # A single-step run graded before keeps its agent outcome and usage.
    single = build_result
    single.phase_started(:agent)
    single.phase_finished(:agent)
    single.phase_started(:verifier)
    single.phase_finished(:verifier)
    single.completed!(:step_limit_reached, Lemans::Result::Usage.zero).graded!(0.0)

    assert_equal 1, single.verified_step

    regraded = build_result.restart!(single, step: 1, mode: :reverify)

    assert_equal :step_limit_reached, regraded.status
    assert_nil regraded.reward
    assert_equal({ trial: single.id, step: 1, mode: "reverify" }, regraded.restarted_from.as_json)
  end

  def test_an_unknown_outcome_is_incompatible
    assert_raises(Lemans::Result::IncompatibleError) { Lemans::Result::Outcome.new(:gone_fishing) }
  end
end
