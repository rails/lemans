# frozen_string_literal: true

require "test_helper"

require "miniswen"
require "miniswen/testing"

class MiniswenAgentTest < Minitest::Test
  include Miniswen::Testing

  def setup
    @fake_env = FakeEnv.new
    build_agent
  end

  def test_it_works_a_task_and_submits
    stub_llm("ls /app", SUBMIT)
    fake_env.on("ls /app", "hello.txt")

    result = agent.run("List the app directory.")

    assert_equal :submitted, result.status
    assert_equal 2, result.steps
    # The first exec is the uname that fills <system_information>.
    assert_equal [ "uname -srvm", "ls /app", "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT" ], fake_env.commands
    # The model saw what the command printed, as the mini JSON observation.
    # The last message observes the submit command itself; the ls came before.
    observation = result.messages[-3]

    assert_equal "tool", observation[:role]
    assert_includes observation[:content], '"returncode": 0'
    assert_includes observation[:content], "hello.txt"
    # And the instruction made it into the first user turn.
    assert_includes result.messages[1][:content], "List the app directory."
    assert_equal [ Miniswen::Agent::BashTool ], RubyLLM::Test.last_request.tool_classes
    assert_in_delta 0.02, result.estimated_cost_usd
    assert_equal 200, result.input_tokens
  end

  def test_each_tool_call_in_a_response_runs_and_gets_its_own_observation
    stub_llm({ cmd: [ "echo one", "echo two" ] }, SUBMIT)

    result = agent.run("task")

    assert_equal [ "uname -srvm", "echo one", "echo two",
                  "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT" ], fake_env.commands
    assistant = result.messages[2]
    ids = assistant[:tool_calls].map { it[:id] }

    observed_ids = result.messages[3..4].map { it[:tool_call_id] }

    assert_equal ids, observed_ids
    assert_includes result.messages[3][:content], "one"
    assert_includes result.messages[4][:content], "two"
  end

  def test_a_submission_stops_the_remaining_tool_calls
    stub_llm({ cmd: [ "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT", "echo after" ] })

    result = agent.run("task")

    assert_equal :submitted, result.status
    refute_includes result.messages.filter_map { it[:observation] }.join, "after"
  end

  def test_a_response_without_tool_calls_is_bounced_back_and_the_model_may_recover
    stub_llm({ content: "no command here" }, "true", SUBMIT)

    result = agent.run("task")

    assert_equal :submitted, result.status
    assert(result.messages.any? { it[:content].include?("No tool calls found in the response") })
  end

  def test_a_truncated_response_is_told_to_be_concise
    stub_llm({ content: "ramble", finish_reason: "max_tokens" }, "true", SUBMIT)

    result = agent.run("task")

    assert_equal :submitted, result.status
    assert(result.messages.any? { it[:content].include?("finish_reason=max_tokens") })
  end

  def test_three_malformed_answers_in_a_row_end_the_run
    stub_llm(
      { content: "nope" },
      { content: "wrong tool", tool_calls: [ { name: "python", arguments: {} } ] },
      { content: "no arg", tool_calls: [ { name: "bash", arguments: {} } ] }
    )

    result = agent.run("task")

    assert_equal :format_error, result.status
    assert_equal 3, result.steps
    assert(result.messages.any? { it[:content].include?("Unknown tool 'python'.") })
    assert(result.messages.any? { it[:content].include?("Missing 'command' argument") })
  end

  def test_a_command_with_a_null_byte_is_bounced_back_and_the_model_may_recover
    stub_llm({ cmd: "sed -i 's/a/b\0c/' file.rb" }, "true", SUBMIT)

    result = agent.run("task")

    assert_equal :submitted, result.status
    assert(result.messages.any? { it[:content].include?("contains a null byte") })
    refute(fake_env.commands.any? { it.include?("\0") })
  end

  def test_malformed_tool_arguments_are_bounced_back_and_the_model_may_recover
    broken = "{\"command\":\"cd /app && ruby -e '"
    raw = [ { "id" => "c1", "type" => "function", "function" => { "name" => "bash", "arguments" => broken } } ]
    stub_llm({ content: "", tool_calls: [ { name: "bash", arguments: broken } ] }, "true", SUBMIT)

    result = agent.run("task")

    parsed = openrouter_protocol.send(:parse_tool_calls, raw, finish_reason: :max_tokens)
    assert_equal broken, parsed.fetch("c1").malformed_arguments
    assert_equal [ { id: "c1", name: "bash", arguments: broken } ],
                 agent.send(:tool_calls_from, RubyLLM::Message.new(role: :assistant, content: "", tool_calls: parsed))
    assert_equal({ "command" => "ls" }, RubyLLM::Protocols::ChatCompletions::Tools.parse_tool_calls(
      [ { "id" => "c2", "function" => { "name" => "bash", "arguments" => "{\"command\":\"ls\"}" } } ]
    )["c2"].arguments)
    assert_equal :submitted, result.status
    assert(result.messages.any? { it[:content].to_s.include?("not valid JSON") })
    assert_equal [ broken ], result.messages.filter_map { it[:invalid_tool_calls]&.first&.dig(:arguments) }
  end

  def test_the_step_limit_stops_the_loop_before_the_next_paid_call
    build_agent(max_steps: 2)
    stub_llm("true", "true", "true")

    result = agent.run("task")

    assert_equal :step_limit, result.status
    assert_equal 2, result.steps
  end

  def test_the_cost_limit_stops_the_loop
    build_agent(max_cost: 0.015)
    stub_llm(*Array.new(5) { "true" })

    result = agent.run("task")

    assert_equal :cost_limit, result.status
    assert_equal 2, result.steps
    assert_in_delta 0.02, result.estimated_cost_usd
  end

  def test_the_time_limit_stops_the_loop
    ticks = [ 0, 1, 100 ].each
    build_agent(max_time: 60, clock: -> { ticks.next })
    stub_llm("true", "true")

    result = agent.run("task")

    assert_equal :time_limit, result.status
    assert_equal 1, result.steps
  end

  def test_a_turn_that_ends_past_the_deadline_runs_no_command
    ticks = [ 0, 1, 100 ].each
    build_agent(max_time: 60, clock: -> { ticks.next })
    stub_llm("bin/rails test")

    result = agent.run("task")

    assert_equal :time_limit, result.status
    assert_equal 1, result.steps
    refute_includes fake_env.commands, "bin/rails test"
  end

  def test_replayed_turn_provider
    build_agent
    entry = { role: "assistant", content: "Done.", thinking: "plan", thinking_signature: "sig" }
    message = agent.send(:as_ruby_llm, entry)

    assert_equal "test", message.model_info.provider
  end

  def test_a_flood_of_output_reaches_the_model_elided_head_and_tail
    stub_llm("make noise", SUBMIT)
    fake_env.on("make noise", "x" * 50_000)

    result = agent.run("task")

    observation = result.messages[-3][:content]

    assert_operator observation.length, :<, 12_000
    assert_includes observation, '"output_head"'
    assert_includes observation, '"elided_chars": 40000'
    assert_includes observation, "Output too long."
  end

  def test_an_empty_completion_is_an_infrastructure_failure_not_a_crash
    error = assert_raises(Miniswen::InfrastructureError) { agent.send(:payload, nil) }

    assert_match(/empty completion/, error.message)
  end

  def test_turn_without_usage
    build_agent(max_cost: 5.0)
    no_usage = { cmd: "true", input_tokens: nil, output_tokens: nil, cached_tokens: nil }
    stub_llm(no_usage)
    assert_raises(Miniswen::AccountingError) { agent.run("task") }

    stub_llm({ **no_usage, reported_cost: 0.004 }, SUBMIT)
    result = agent.run("task")

    assert_equal :submitted, result.status
    assert_nil result.billed_cost_usd
    assert_nil result.estimated_cost_usd
  end

  def test_input_stays_unknown_when_only_output_is_reported
    stub_llm(SUBMIT, input_tokens: nil, cached_tokens: nil, cache_write_tokens: 0)
    result = agent.run("task")

    assert_nil result.input_tokens
    assert_nil result.cached_tokens
    assert_nil result.estimated_cost_usd
    assert_equal 20, result.output_tokens
  end

  def test_cache_write_usage
    stub_llm({ cmd: "true", cache_write_tokens: 7 }, "true", { **SUBMIT, cache_write_tokens: 0 })
    result = agent.run("task")

    turns = result.messages.filter_map { it[:metrics] }
    assert_equal [ 7, nil, 0 ], turns.map { it[:cache_write_tokens] }
    assert_nil result.cache_write_tokens

    stub_llm(SUBMIT, cache_write_tokens: 0)
    assert_equal 0, agent.run("task").cache_write_tokens
  end

  def test_an_unpriced_completion_under_a_cost_ceiling_stops_the_spend_immediately
    build_agent(model: "test-unpriced", max_cost: 5.0)
    stub_llm("true")

    error = assert_raises(Miniswen::AccountingError) { agent.run("task") }

    assert_match(/cost_limit cannot be enforced/, error.message)
  end

  def test_an_unpriced_model_is_reported_as_unknown_cost_not_as_free
    build_agent(model: "test-unpriced")
    stub_llm("true", SUBMIT)

    result = agent.run("task")

    assert_equal :submitted, result.status
    assert_nil result.estimated_cost_usd
  end

  def test_a_free_openrouter_model_is_priced_at_zero_not_unknown
    with_api_key(:openrouter) { build_agent(model: "test-free", max_cost: 5.0) }
    stub_llm({ cmd: "true", reported_cost: 0 }, { **SUBMIT, reported_cost: 0 })

    result = agent.run("task")

    assert_equal :submitted, result.status
    assert_equal 0.0, result.billed_cost_usd
  end

  def test_openrouter_billed_cost
    with_api_key(:openrouter) { build_agent(model: "openrouter/anthropic/test") }
    stub_llm({ cmd: "true", reported_cost: 0.0123 }, { **SUBMIT, reported_cost: 0.001 })
    catalog_model = RubyLLM::Model.new(PRICED_MODEL.to_h.merge(provider: "openrouter", id: "anthropic/test"))
    result = RubyLLM.models.stub(:find, catalog_model) { agent.run("task") }

    assert_in_delta 0.02, result.estimated_cost_usd
    assert_equal "openrouter/anthropic/test", result.estimated_cost_source.priced_as
    assert_in_delta 0.0133, result.billed_cost_usd

    build_agent
    stub_llm({ cmd: "true", reported_cost: 0.0042 }, SUBMIT)
    result = agent.run("task")

    assert_nil result.billed_cost_usd
    assert_in_delta 0.02, result.estimated_cost_usd
  end

  def test_discounted_calls_count_at_the_billed_price
    build_agent(max_cost: 0.015)
    stub_llm("true", "true", SUBMIT, reported_cost: 0)
    result = agent.run("task")

    assert_equal :submitted, result.status
    assert_equal 3, result.steps
    raw = JSON.parse(JSON.generate(result.to_h))
    refute_includes raw, "cost_usd"
    assert_in_delta 0.03, raw.fetch("estimated_cost_usd")
    assert_equal 0.0, raw.fetch("billed_cost_usd")
  end

  def test_the_result_round_trips_through_json
    stub_llm("ls /app", SUBMIT, reported_cost: 0.002)
    fake_env.on("ls /app", "hello.txt")

    result = agent.run("task")
    restored = Miniswen::Agent::Result.from_h(JSON.parse(JSON.generate(result.to_h)))

    assert_equal result.status, restored.status
    assert_equal result.submission, restored.submission
    assert_equal result.steps, restored.steps
    assert_equal result.estimated_cost_usd, restored.estimated_cost_usd
    assert_equal result.billed_cost_usd, restored.billed_cost_usd
    assert_equal result.estimated_cost_source, restored.estimated_cost_source
    assert_equal result.input_tokens, restored.input_tokens
    # Message keys come back as the loop produced them: symbols everywhere,
    # except tool-call arguments, which keep their provider-style string keys.
    assert_equal result.messages, restored.messages
    assert_equal Miniswen::VERSION, result.to_h[:version]
  end

  def test_provider_env_maps_the_resolved_providers_credentials
    original = RubyLLM.config.ollama_api_base
    RubyLLM.configure { it.ollama_api_base = "http://localhost:11434/v1" }
    build_agent(model: "ollama/qwen3:8b")

    assert_equal({ "OLLAMA_API_BASE" => "http://localhost:11434/v1" }, agent.provider_env)
  ensure
    RubyLLM.configure { it.ollama_api_base = original }
  end

  def test_a_local_provider_completion_is_priced_at_zero_not_unknown
    build_agent(model: "ollama/qwen3:8b")

    stub_llm(SUBMIT)
    result = RubyLLM.config.stub(:ollama_api_base, "http://localhost:11434/v1") { agent.run("task") }

    assert_in_delta 0.0, result.estimated_cost_usd
    source = result.estimated_cost_source

    assert_equal :local_provider, source.name
    assert_equal "ollama/qwen3:8b ($0.00, local)", source.priced_as
  end

  # A refused turn arrives looking like a forgotten tool call — empty, and
  # billed nothing — so only the finish reason can tell the run what stopped it.
  def test_three_refused_turns_end_the_run_as_a_content_filter
    stub_llm({ content: "stopped", finish_reason: "content_filter" },
             { content: "stopped", finish_reason: "content_filter" },
             { content: "stopped", finish_reason: "content_filter" })

    result = agent.run("task")

    assert_equal :content_filter, result.status
    assert_equal 3, result.steps
  end

  def test_a_refusal_among_malformed_answers_names_the_run
    stub_llm({ content: "nope" },
             { content: "stopped", finish_reason: "content_filter" },
             { content: "nope" })

    result = agent.run("task")

    assert_equal :content_filter, result.status
  end

  def test_a_recovered_refusal_leaves_a_later_strike_out_a_format_error
    stub_llm({ content: "stopped", finish_reason: "content_filter" },
             "true",
             { content: "nope" }, { content: "nope" }, { content: "nope" })

    result = agent.run("task")

    assert_equal :format_error, result.status
  end

  def test_anthropic_over_openrouter_marks_cache_breakpoints
    with_api_key(:openrouter) { build_agent(model: "openrouter/anthropic/test") }
    stub_llm(SUBMIT)
    agent.run("task")

    assert_equal({}, RubyLLM::Test.last_request.caching)
  end

  def test_prompt_caching
    stub_llm(SUBMIT)
    agent.run("task")

    assert_equal({}, RubyLLM::Test.last_request.caching)
  end

  def test_provider_order_pins_openrouter_routing
    with_api_key(:openrouter) { build_agent(model: "openrouter/anthropic/test") }
    stub_llm(SUBMIT)
    ENV["OPENROUTER_PROVIDER_ORDER"] = "Chutes, Io Net"
    agent.run("task")

    assert_equal({ order: [ "Chutes", "Io Net" ], allow_fallbacks: false },
                 RubyLLM::Test.last_request.provider_options[:provider])
    assert_equal "Chutes, Io Net", agent.provider_env["OPENROUTER_PROVIDER_ORDER"]

    ENV["LEMANS_PROVIDER_ORDER"] = "DeepInfra"
    stub_llm(SUBMIT)
    agent.run("task")

    assert_equal [ "DeepInfra" ], RubyLLM::Test.last_request.provider_options.dig(:provider, :order)
  ensure
    ENV.delete("LEMANS_PROVIDER_ORDER")
    ENV.delete("OPENROUTER_PROVIDER_ORDER")
  end

  def test_openrouter_cache_key
    %w[openrouter/meta/muse-wonder#xhigh openrouter/meta/llama-3.3-70b-instruct].each do |model|
      with_api_key(:openrouter) { build_agent(model:) }
      stub_llm("true", SUBMIT)
      result = agent.run("task")
      requests = RubyLLM::Test.requests.last(2)

      refute_empty result.cache_id
      assert_equal [ result.cache_id ] * 2, requests.map { it.provider_options[:prompt_cache_key] }

      stub_llm(SUBMIT)
      fresh = agent.run("task")

      refute_equal result.cache_id, fresh.cache_id
      assert_equal fresh.cache_id, RubyLLM::Test.last_request.provider_options[:prompt_cache_key]
    end

    build_agent(model: "test/meta/muse-wonder")
    stub_llm(SUBMIT)
    agent.run("task")

    refute RubyLLM::Test.last_request.provider_options.key?(:prompt_cache_key)
  end

  def test_the_output_cap_is_sent_only_when_set_and_clamped_to_the_advertised_maximum
    stub_llm(SUBMIT)
    agent.run("task")

    assert_nil RubyLLM::Test.last_request.max_output_tokens

    build_agent(max_output_tokens: 2048)
    stub_llm(SUBMIT)
    agent.run("task")

    assert_equal 2048, RubyLLM::Test.last_request.max_output_tokens

    build_agent(max_output_tokens: 32_768)
    stub_llm(SUBMIT)
    agent.run("task")

    assert_equal 4096, RubyLLM::Test.last_request.max_output_tokens
  end

  def test_an_effort_suffix_sets_the_reasoning_effort_and_stays_out_of_the_model_id
    with_api_key(:openrouter) { build_agent(model: "openrouter/anthropic/test#xhigh") }
    stub_llm(SUBMIT)
    result = agent.run("task")

    assert_equal :xhigh, RubyLLM::Test.last_request.thinking.effort
    assert_equal "anthropic/test", agent.send(:resolved).first.id
    assert_equal :submitted, result.status

    build_agent(model: "ollama/qwen3:8b#high")
    source = agent.send(:estimated_cost_source)

    assert_equal "ollama/qwen3:8b#high", source.model
    assert_equal "ollama/qwen3:8b ($0.00, local)", source.priced_as
  end

  def test_a_model_without_an_effort_suffix_sends_no_thinking_config
    stub_llm(SUBMIT)
    agent.run("task")

    assert_nil RubyLLM::Test.last_request.thinking
  end

  def test_a_tool_call_thought_signature_is_replayed_on_the_next_turn
    stub_llm({ content: "Running.",
               tool_calls: [ { name: "bash", arguments: { "command" => "true" }, thought_signature: "tsig" } ] },
             SUBMIT)

    result = agent.run("task")

    assert_equal :submitted, result.status
    replayed = RubyLLM::Test.last_request.messages.find { it.role == :assistant }

    assert_equal "tsig", replayed.tool_calls.values.first.thought_signature
  end

  def test_reasoning_details_are_replayed_verbatim_not_collapsed
    details = [
      { "type" => "reasoning.text", "text" => "one", "signature" => "sig-1" },
      { "type" => "reasoning.text", "text" => "two", "signature" => "sig-2" }
    ]
    stub_llm({ cmd: "true", thinking: "onetwo", thinking_signature: "sig-1", reasoning_details: details },
             SUBMIT)

    result = agent.run("task")

    assert_equal :submitted, result.status
    replayed = RubyLLM::Test.last_request.messages.find { it.role == :assistant }

    assert_equal details, replayed.raw_reasoning
    assert_equal "onetwo", replayed.thinking.text
    assert_equal "sig-1", replayed.thinking.signature
    restored = Miniswen::Agent::Result.from_h(JSON.parse(JSON.generate(result.to_h)))

    assert_equal details, restored.messages[2][:reasoning_details]
  end

  def test_openrouter_sends_verbatim_details_instead_of_the_rebuilt_pair
    details = [
      { "type" => "reasoning.text", "text" => "one", "signature" => "sig-1" },
      { "type" => "reasoning.text", "text" => "two", "signature" => "sig-2" }
    ]
    verbatim = RubyLLM::Message.new(role: :assistant, content: "", raw_reasoning: details,
                                    thinking: RubyLLM::Thinking.new(text: "onetwo", signature: "sig-1"))

    assert_equal details, openrouter_protocol.send(:render_messages, [ verbatim ]).first.fetch(:reasoning_details)
  end

  def test_a_transport_failure_becomes_an_infrastructure_error
    stub_llm("true")
    agent.stub(:resolved, proc { raise Faraday::SSLError, "SSL_connect returned=1 errno=107" }) do
      error = assert_raises(Miniswen::InfrastructureError) { agent.run("task") }

      assert_includes error.message, "the model call failed"
      assert_includes error.message, "Faraday::SSLError"
    end
  end

  # A truncated 200 body surfaces as a parsing error after the retries, and
  # must be classified like any other transport failure rather than crash.
  def test_a_truncated_response_body_becomes_an_infrastructure_error
    stub_llm("true")
    agent.stub(:resolved, proc { raise Faraday::ParsingError.new("unexpected end of input", nil) }) do
      error = assert_raises(Miniswen::InfrastructureError) { agent.run("task") }

      assert_includes error.message, "Faraday::ParsingError"
    end
  end

  def test_ssl_and_parsing_errors_join_the_transport_retry_list
    exceptions = RubyLLM::Transport::Connection.send(:retry_exceptions)

    assert_includes exceptions, Faraday::SSLError
    assert_includes exceptions, Faraday::ParsingError
  end

  # The retry budget must outlast the outages seen in the field: several
  # minutes of provider rate limiting.
  def test_the_retry_budget_covers_about_ten_minutes
    config = RubyLLM.config
    cap = config.retry_max_interval
    total = (0...config.max_retries).sum { [ config.retry_interval * config.retry_backoff_factor**it, cap ].min }

    assert_operator total, :>=, 480
  end

  def test_partial_result_preserves_the_transcript_and_totals
    stub_llm("true")

    assert_raises(RubyLLM::Test::Errors::NoResponseProvidedError) { agent.run("task") }

    partial = agent.partial_result("the model went away")

    assert_equal :error, partial.status
    assert_equal "the model went away", partial.error
    assert_equal 1, partial.steps
    assert_equal 100, partial.input_tokens
    assert_equal "tool", partial.messages.last[:role]
    restored = Miniswen::Agent::Result.from_h(JSON.parse(JSON.generate(partial.to_h)))

    assert_equal partial, restored
  end

  def interrupted_history
    stub_llm("ls /app")
    fake_env.on("ls /app", "hello.txt")
    build_agent(max_steps: 1)
    first = agent.run("List the app directory.")
    Miniswen::Agent::Result.from_h(JSON.parse(JSON.generate(first.to_h)))
  end

  def test_a_history_continues_the_session
    history = interrupted_history
    fake_env.commands.clear
    stub_llm(SUBMIT)
    build_agent(max_steps: 5)

    result = agent.run(history:)

    assert_equal :submitted, result.status
    # No prompt was built: the uname belongs to a fresh session only.
    assert_equal [ "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT" ], fake_env.commands
    assert_equal history.messages, result.messages.first(history.messages.size)
    assert_includes RubyLLM::Test.last_request.messages.map(&:content).join, "hello.txt"
    # The earlier part's budget carries over.
    assert_equal 2, result.steps
    assert_equal 200, result.input_tokens
    assert_in_delta 0.02, result.estimated_cost_usd

    spent = Miniswen::Agent::Result.from_h(JSON.parse(JSON.generate(history.to_h)))
    build_agent(max_steps: 1)

    assert_equal :step_limit, agent.run(history: spent).status
  end

  def test_resume_uses_billed_total_or_estimated_total
    build_agent(max_steps: 2)
    stub_llm({ cmd: "true", reported_cost: 0.0042 }, "true")
    raw = JSON.parse(JSON.generate(agent.run("task").to_h))
    history = Miniswen::Agent::Result.from_h(raw)

    assert_equal %w[billed_cost_usd estimated_cost_usd], raw.keys.grep(/cost_usd$/).sort
    refute_includes raw, "pricing"
    assert_nil history.billed_cost_usd
    assert_in_delta 0.02, history.estimated_cost_usd
    build_agent(max_cost: 0.015)
    assert_equal :cost_limit, agent.run(history:).status

    build_agent(max_steps: 1)
    stub_llm("true", reported_cost: 0.0)
    history = Miniswen::Agent::Result.from_h(JSON.parse(JSON.generate(agent.run("task").to_h)))
    build_agent(max_cost: 0.005)
    stub_llm(SUBMIT)
    assert_equal :submitted, agent.run(history:).status
  end

  def test_a_history_drops_a_turn_with_unanswered_calls
    history = interrupted_history
    messages = history.messages.reject { it[:role] == "tool" }
    stub_llm(SUBMIT)
    build_agent(max_steps: 5)

    result = agent.run(history: history.with(messages:))

    assert_equal %w[system user], result.messages.first(2).map { it[:role] }
    assert_equal "assistant", result.messages[2][:role]
    assert_equal [ "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT" ], result.messages[2][:tool_calls].map { it[:arguments]["command"] }
    assert_equal 2, RubyLLM::Test.last_request.messages.size
  end

  private

  attr_reader :agent, :fake_env

  def openrouter_protocol
    original = RubyLLM.config.openrouter_api_key
    RubyLLM.config.openrouter_api_key = "test-key"
    RubyLLM::Providers::OpenRouter::ChatCompletions.new(RubyLLM::Providers::OpenRouter.new(RubyLLM.config))
  ensure
    RubyLLM.config.openrouter_api_key = original
  end

  def build_agent(model: "test", **)
    @agent = Miniswen::Agent.new(model: model, environment: fake_env, **)
  end

  # The provider must construct before the test harness wraps it, and
  # a hosted provider refuses to without a key.
  def with_api_key(provider)
    original = RubyLLM.config.public_send(:"#{provider}_api_key")
    RubyLLM.config.public_send(:"#{provider}_api_key=", "test-key")
    yield
    agent.send(:resolved)
  ensure
    RubyLLM.config.public_send(:"#{provider}_api_key=", original)
  end
end
