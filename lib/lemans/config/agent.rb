# frozen_string_literal: true

module Lemans
  class Config
    class Agent # :nodoc:
      class << self
        include Conversion

        def from_config(data)
          return if data.nil?

          conf = new(data["name"], data["model"])

          unless (placement = data["placement"]).nil?
            raise ConfigError, "agent.placement must be host or executor (got #{placement.inspect})" unless %w[host executor].include?(placement)

            conf.placement = placement
          end
          conf.step_limit = integer!(data["step_limit"]) if data["step_limit"]
          conf.cost_limit = float!(data["cost_limit"]) if data["cost_limit"]
          conf.timeout = seconds!(data["timeout"]) if data["timeout"]
          conf.exec_timeout = seconds!(data["exec_timeout"]) if data["exec_timeout"]
          conf.max_output_tokens = integer!(data["max_output_tokens"]) if data.key?("max_output_tokens")

          if (network_data = data.dig("environment", "network"))
            conf.environment = Environment.new(network: NetworkPolicy.from_config(network_data))
          end

          conf
        end
      end

      attr_accessor :name, :placement, :models, :timeout,
                    :step_limit, :cost_limit, :exec_timeout, :max_output_tokens,
                    :environment

      def model = models.first

      def to_h
        {
          "name" => name,
          "placement" => placement,
          "model" => models,
          "timeout" => timeout,
          "step_limit" => step_limit,
          "cost_limit" => cost_limit,
          "exec_timeout" => exec_timeout,
          "max_output_tokens" => max_output_tokens,
          "environment" => { "network" => environment.network.to_h }
        }.compact
      end

      Environment = Struct.new(:network, keyword_init: true)

      def initialize(name = nil, model = nil)
        @name = name
        @models = Array(model)
        @step_limit = 100
        @cost_limit = nil
        @exec_timeout = 300
        @max_output_tokens = 0
        @timeout = 30 * 60
        @environment = Environment.new(network: NetworkPolicy.new)
      end
    end
  end
end
