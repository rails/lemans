# frozen_string_literal: true

require "test_helper"

class ConfigAgentTest < Minitest::Test
  def full_config
    {
      "name" => "miniswen",
      "placement" => "executor",
      "model" => "openrouter/z-ai/glm-5.2",
      "timeout" => "30m",
      "step_limit" => 200,
      "cost_limit" => 5.0,
      "exec_timeout" => "5m",
      "max_output_tokens" => 65_536,
      "environment" => {
        "network" => { "mode" => "allowlist", "hosts" => [ "openrouter.ai" ] }
      }
    }
  end

  def test_full_section
    agent = Lemans::Config::Agent.from_config(full_config)

    assert_equal "miniswen", agent.name
    assert_equal "executor", agent.placement
    assert_equal agent.placement, agent.to_h["placement"]
    assert_equal [ "openrouter/z-ai/glm-5.2" ], agent.models
    assert_equal 1800.0, agent.timeout
    assert_equal 200, agent.step_limit
    assert_in_delta 5.0, agent.cost_limit
    assert_in_delta 300.0, agent.exec_timeout
    assert_equal 65_536, agent.max_output_tokens
    assert_equal "allowlist", agent.environment.network.mode
    assert_equal [ "openrouter.ai" ], agent.environment.network.hosts
  end

  def test_minimal_section_with_defaults
    agent = Lemans::Config::Agent.from_config({ "name" => "nop", "model" => "test-model" })

    assert_nil agent.placement
    refute agent.to_h.key?("placement")
    assert_equal 100, agent.step_limit
    assert_nil agent.cost_limit
    assert_equal 30 * 60, agent.timeout
    assert_equal 300, agent.exec_timeout
    assert_equal 0, agent.max_output_tokens
    assert_equal "public", agent.environment.network.mode
    assert_nil agent.environment.network.hosts
  end

  def test_placement
    section = { "placement" => "host" }
    assert_equal "host", Lemans::Config::Agent.from_config(section).placement

    error = assert_raises(Lemans::ConfigError) { Lemans::Config::Agent.from_config({ "placement" => "local" }) }
    assert_includes error.message, "agent.placement"
  end

  def test_settings_without_a_selection
    agent = Lemans::Config::Agent.from_config(full_config.except("name", "model"))

    assert_nil agent.name
    assert_empty agent.models
    assert_equal 200, agent.step_limit
  end
end
