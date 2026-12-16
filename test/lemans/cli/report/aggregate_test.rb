# frozen_string_literal: true

require "test_helper"
require "csv"

class ReportAggregateTest < Minitest::Test
  def build_report(rows, **)
    Lemans::CLI::Report.new(rows.map { row(**it) }, **)
  end

  def row(task: "hello-world", agent: "miniswen", model: "openrouter/openai/gpt-5.6-luna",
          reward: 1.0, credit: reward, scored: true, estimated_cost_usd: 0.01, billed_cost_usd: nil,
          steps: 4, tokens: 1000, duration: 60.0, features: nil)
    {
      task:, agent:, model:, reward:, credit:, features:, outcome: scored ? :completed : :environment_error,
      scored:, cost_usd: billed_cost_usd || estimated_cost_usd, estimated_cost_usd:, billed_cost_usd:, steps:, tokens:, duration:,
      started_at: "2026-08-11T10:00:00Z", trial: "#{task}__#{rand(1000)}"
    }
  end

  def test_the_keys_spec_reads_dash_joined_columns_and_rejects_anything_else
    assert_equal %i[task model], Lemans::CLI::Report::Aggregate.keys("task-model")
    assert_equal %i[task agent model], Lemans::CLI::Report::Aggregate.keys("task-agent-model")
    assert_equal %i[model], Lemans::CLI::Report::Aggregate.keys("model")

    [ "task-reward", "", "task-task", "task-agent-model-task" ].each do |spec|
      assert_raises(Lemans::ConfigError) { Lemans::CLI::Report::Aggregate.keys(spec) }
    end
  end

  def test_hide_columns_drops_keys_and_metrics
    report = build_report([ { reward: 1.0 } ], show_columns: "estimated_cost-billed_cost", hide_columns: "time-cost-estimated_cost-billed_cost-model-reward")
    rows = Lemans::CLI::Report::Aggregate.new(report, keys: %i[task model]).to_rows

    assert_equal %w[task score tokens steps], rows.first
    assert_equal %w[hello-world 1/1 1.0K 4], rows.last
  end

  def test_feature_columns_quote_passed_over_graded
    report = build_report([
                            { features: { "migrations" => true } },
                            { features: { "migrations" => false } },
                            { features: { "migrations" => true } },
                            { features: nil, reward: 0.0 },
                            { model: "x/other", features: nil }
                          ], show_features: true)
    aggregate = Lemans::CLI::Report::Aggregate.new(report, keys: %i[model]).order_by!("feat:migrations")
    rows = aggregate.to_rows

    assert_equal "feat:migrations", rows.first.last
    assert_equal [ "2/3", "-" ], rows.drop(1).map { it[rows.first.index("features")] }
    assert_equal [ [ "gpt-5.6-luna", "2/3" ], [ "other", "-" ] ], rows.drop(1).map { [ it.first, it.last ] }
    assert_equal "2/3", CSV.parse(aggregate.to_csv, headers: true).first["feat:migrations"]
  end

  def test_show_columns_takes_only_aggregate_columns
    aggregate = ->(show_columns) { Lemans::CLI::Report::Aggregate.new(build_report([ {} ], show_columns:), keys: %i[model]) }
    known = aggregate.("score-estimated_cost")

    assert_equal %w[model score time cost estimated_cost tokens steps], known.to_rows.first
    assert_includes known.summary_lines.last, "$0.0100 · estimated $0.0100"
    assert_raises(Lemans::ConfigError) { aggregate.("progress").to_rows }
  end

  def test_task_groups_quote_solved_over_attempts_and_mean_metrics
    report = build_report([
                            { reward: 1.0, estimated_cost_usd: 0.01, billed_cost_usd: 0.0, steps: 2, tokens: 1000, duration: 10.0 },
                            { reward: 0.0, credit: 0.5, estimated_cost_usd: 0.03, billed_cost_usd: 0.02, steps: 4, tokens: 3000, duration: 100.0 },
                            { reward: 1.0, credit: nil, estimated_cost_usd: nil, steps: nil, tokens: nil, duration: 130.0, scored: false }
                          ], show_columns: "estimated_cost-billed_cost")
    aggregate = Lemans::CLI::Report::Aggregate.new(report, keys: %i[task model])
    rows = aggregate.to_rows

    assert_equal %w[task model score credit time cost estimated_cost billed_cost tokens steps], rows.first
    assert_equal [ "hello-world", "gpt-5.6-luna", "2/3", "0.75", "1m 20s", "$0.01", "$0.02", "$0.01", "2.0K", "3" ], rows.last
  end

  def test_the_aggregate_csv_keeps_raw_values_and_full_model_names
    report = build_report([
                            { reward: 1.0, duration: 10.0 },
                            { reward: 0.0, credit: 0.4, duration: 20.0, billed_cost_usd: 0.012345 }
                          ])
    parsed = CSV.parse(Lemans::CLI::Report::Aggregate.new(report, keys: %i[model]).to_csv, headers: true)

    assert_equal %w[model solved attempts credit features_passed features_total duration environment_setup_duration agent_duration
                    verifier_duration cost_usd estimated_cost_usd billed_cost_usd tokens input_tokens cached_tokens output_tokens steps cache_ratio],
                 parsed.headers
    assert_equal "openrouter/openai/gpt-5.6-luna", parsed.first["model"]
    assert_equal "1", parsed.first["solved"]
    assert_equal "2", parsed.first["attempts"]
    assert_equal "0.7", parsed.first["credit"]
    assert_equal "15.0", parsed.first["duration"]
    assert_in_delta 0.0111725, Float(parsed.first["cost_usd"])
    assert_equal "0.012345", parsed.first["billed_cost_usd"]
  end

  def test_metrics_weight_tasks_equally_despite_unequal_attempts
    trials = [
      { task: "a", reward: 0.0, credit: 0.2, estimated_cost_usd: 2, billed_cost_usd: 0, steps: 20, tokens: 200, duration: 10 },
      { task: "a", reward: 0.0, credit: 0.4, estimated_cost_usd: 4, steps: 40, tokens: 400, duration: 20 },
      { task: "a", reward: 0.0, credit: 0.6, estimated_cost_usd: 6, billed_cost_usd: 2, steps: 60, tokens: 600, duration: 30 },
      { task: "b", reward: 1.0, credit: 0.9, estimated_cost_usd: 10, billed_cost_usd: 5, steps: 100, tokens: 1000, duration: 100 }
    ]
    aggregate = Lemans::CLI::Report::Aggregate.new(build_report(trials), keys: %i[model])
    repeated = Lemans::CLI::Report::Aggregate.new(build_report(trials + trials.first(3)), keys: %i[model])
    metrics = %w[credit cost_usd estimated_cost_usd billed_cost_usd steps tokens duration]
    original = CSV.parse(aggregate.to_csv, headers: true).first
    duplicated = CSV.parse(repeated.to_csv, headers: true).first
    tasks = CSV.parse(Lemans::CLI::Report::Aggregate.new(build_report(trials), keys: %i[model task]).to_csv,
                      headers: true)
    mixed_models = build_report(trials.map { it.merge(model: "x/#{it[:task]}") })
    agent = CSV.parse(Lemans::CLI::Report::Aggregate.new(mixed_models, keys: %i[agent]).to_csv, headers: true).first

    assert_equal %w[model score credit time cost tokens steps], aggregate.to_rows.first
    assert_equal [ "gpt-5.6-luna", "1/4", "0.65", "1m 0s", "$3.5", "700", "70" ], aggregate.to_rows.last
    [ 0.65, 3.5, 7, 3, 70, 700, 60 ].zip(metrics).each { |value, metric| assert_in_delta value, original[metric].to_f }
    metrics.each { |metric| assert_in_delta original[metric].to_f, duplicated[metric].to_f }
    assert_equal original.values_at(*metrics), agent.values_at(*metrics)
    assert_equal [ "1", "4" ], original.values_at("solved", "attempts")
    assert_equal [ "1", "7" ], duplicated.values_at("solved", "attempts")
    assert_equal %w[a b], tasks.map { it["task"] }
    assert_equal [ 0.4, 0.9 ], tasks.map { it["credit"].to_f.round(2) }
    assert_equal [ 4.0, 10.0 ], tasks.map { it["estimated_cost_usd"].to_f }
    assert_equal [ 40.0, 100.0 ], tasks.map { it["steps"].to_f }
    assert_equal [ 400.0, 1000.0 ], tasks.map { it["tokens"].to_f }
    assert_equal [ 20.0, 100.0 ], tasks.map { it["duration"].to_f }
  end

  def test_missing_metrics_skip_unmeasured_runs_and_tasks
    missing = { reward: nil, credit: nil, scored: false, estimated_cost_usd: nil, steps: nil, tokens: nil, duration: nil }
    report = build_report([
                            { task: "a", credit: 0.4, estimated_cost_usd: 2, steps: 2, tokens: 20, duration: 10 },
                            { task: "a", **missing },
                            { task: "b", credit: 0.8, estimated_cost_usd: 6, steps: 6, tokens: 60, duration: 90 },
                            { task: "b", **missing },
                            { task: "c", **missing }
                          ])
    combined = CSV.parse(Lemans::CLI::Report::Aggregate.new(report, keys: %i[model]).to_csv, headers: true).first
    aggregate = Lemans::CLI::Report::Aggregate.new(report, keys: %i[task])
    unmeasured = CSV.parse(aggregate.to_csv, headers: true).find { it["task"] == "c" }

    [ 0.6, 4, 4, 40, 50 ].zip(%w[credit estimated_cost_usd steps tokens duration]).each do |value, metric|
      assert_in_delta value, combined[metric].to_f
      assert_nil unmeasured[metric]
    end
    assert_nil unmeasured["billed_cost_usd"]
    assert_equal [ "2", "5" ], combined.values_at("solved", "attempts")
    assert_equal [ "c", "0/1", "-", "-", "-", "-", "-" ], aggregate.to_rows.last
  end

  def test_duration_is_the_median_of_task_means
    trials = [
      [ "x/single", "a", [ 10, 20, 90 ] ],
      [ "x/even", "a", [ 10, 20 ] ], [ "x/even", "b", [ 30, 90 ] ],
      [ "x/odd", "a", [ 1, 2, 297 ] ], [ "x/odd", "b", [ 3, 4, 143 ] ],
      [ "x/odd", "c", [ 5, 6, 169 ] ],
      [ "x/unequal", "a", [ 10, 20, 30 ] ], [ "x/unequal", "b", [ 100 ] ],
      [ "x/odd-unequal", "a", [ 10, 20 ] ], [ "x/odd-unequal", "b", [ 30, 40, 50 ] ],
      [ "x/odd-unequal", "c", [ 60 ] ]
    ].flat_map { |model, task, durations| durations.map { { model:, task:, duration: it } } }
    parsed = CSV.parse(Lemans::CLI::Report::Aggregate.new(build_report(trials), keys: %i[model]).to_csv, headers: true)
    durations = parsed.to_h { [ it["model"], it["duration"].to_f ] }

    assert_equal({ "x/single" => 40.0, "x/even" => 37.5, "x/odd" => 60.0,
                   "x/unequal" => 60.0, "x/odd-unequal" => 40.0 }, durations)
  end

  def test_grouped_token_and_duration_details
    rows = [
      row(task: "a").merge(input_tokens: 0, cached_tokens: 0, agent_duration: 0),
      row(task: "a").merge(input_tokens: 600, agent_duration: 20),
      row(task: "b").merge(input_tokens: 900, agent_duration: 30),
      row(task: "c").merge(agent_duration: 80)
    ]
    tokens = %w[input_tokens cached_tokens output_tokens]
    columns = tokens + %w[env_setup_time agent_time verifier_time]
    report = Lemans::CLI::Report.new(rows, show_columns: columns.join("-"))
    aggregate = Lemans::CLI::Report::Aggregate.new(report, keys: %i[model])
    headers, cells = aggregate.to_rows

    assert_equal %w[600 0 - - 30s -], cells.values_at(*columns.map { headers.index(it) })
    assert_equal [ "600.0", "0.0", nil, nil, "30.0", nil ], CSV.parse(aggregate.to_csv, headers: true).first.values_at(*tokens, "environment_setup_duration", "agent_duration", "verifier_duration")
  end

  def test_cache_ratio_averages_trial_percentages
    counts = [ [ "a", 100, 100 ], [ "a", 900, 0 ], [ "a", 500, nil ], [ "b", 50, 50 ], [ "c", 0, 0 ] ]
    rows = counts.map do |task, input, cached|
      result = Lemans::Result.new(task:, agent: "miniswen", model: "test")
      result.completed!(:completed, Lemans::Result::Usage.zero.with(input_tokens: input, cached_tokens: cached))
      Lemans::CLI::Report.row_from(result)
    end
    report = Lemans::CLI::Report.new(rows, show_columns: "cache_ratio")
    by_task = Lemans::CLI::Report::Aggregate.new(report, keys: %i[task]).order_by!("cache_ratio")
    headers, *cells = by_task.to_rows
    by_model = Lemans::CLI::Report::Aggregate.new(report, keys: %i[model])

    assert_equal %w[100.0% 50.0% -], cells.map { it[headers.index("cache_ratio")] }
    assert_equal "0.75", CSV.parse(by_model.to_csv, headers: true).first["cache_ratio"]
  end

  def test_credit_sort_uses_unrounded_task_means_and_explicit_precedence
    trials = [
      { model: "x/pooled", task: "a", reward: 1.0 },
      { model: "x/pooled", task: "a", reward: 1.0 },
      { model: "x/pooled", task: "a", reward: 1.0 },
      { model: "x/pooled", task: "b", reward: 0.0 },
      { model: "x/balanced", task: "a", reward: 0.0, credit: 0.7 },
      { model: "x/balanced", task: "b", reward: 0.0, credit: 0.7 },
      { model: "x/raw-high", task: "a", reward: 0.0, credit: 0.700001 },
      { model: "x/raw-high", task: "b", reward: 0.0, credit: 0.700001 },
      { model: "x/missing", task: "a", reward: 0.0, credit: nil },
      { model: "x/missing", task: "b", reward: 0.0, credit: nil }
    ]
    aggregate = Lemans::CLI::Report::Aggregate.new(build_report(trials), keys: %i[model])
    credit_first = aggregate.order_by!("credit-score").to_rows
    score_first = aggregate.order_by!("score-credit").to_rows
    ascending = aggregate.order_by!("^credit-score").to_rows

    assert_equal %w[raw-high balanced pooled missing], credit_first.drop(1).map(&:first)
    assert_equal %w[0.7 0.7 0.5 -], credit_first.drop(1).map { it[credit_first.first.index("credit")] }
    assert_equal %w[pooled raw-high balanced missing], score_first.drop(1).map(&:first)
    assert_equal %w[pooled balanced raw-high missing], ascending.drop(1).map(&:first)
  end

  def test_sorting_ranks_scores_best_first_and_key_columns_alphabetically
    report = build_report([
                            { task: "b-task", reward: 0.0, credit: 0.9 },
                            { task: "b-task", reward: 0.0, credit: 0.9 },
                            { task: "a-task", reward: 1.0 },
                            { task: "c-task", reward: 1.0 },
                            { task: "c-task", reward: 0.0 }
                          ])
    aggregate = Lemans::CLI::Report::Aggregate.new(report, keys: %i[task])

    by_score = aggregate.order_by!(:score).to_rows.drop(1).map(&:first)

    assert_equal %w[a-task c-task b-task], by_score

    by_credit = aggregate.order_by!(:credit).to_rows.drop(1).map(&:first)

    assert_equal %w[a-task b-task c-task], by_credit

    by_task = aggregate.order_by!("task").to_rows.drop(1).map(&:first)

    assert_equal %w[a-task b-task c-task], by_task
    assert_raises(Lemans::ConfigError) { aggregate.order_by!("reward") }

    by_model_then_score = Lemans::CLI::Report::Aggregate.new(
      build_report([ { model: "x/b", task: "t1", reward: 1.0 }, { model: "y/a", task: "t2", reward: 0.0 },
                     { model: "y/a", task: "t1", reward: 1.0 }, { model: "x/b", task: "t2", reward: 0.0, credit: 0.5 } ]),
      keys: %i[model task]
    ).order_by!("^model-score-credit").to_rows.drop(1).map { it.first(2) }

    assert_equal [ %w[b t1], %w[b t2], %w[a t1], %w[a t2] ], by_model_then_score
  end
end
