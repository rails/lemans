# frozen_string_literal: true

require "faraday"
require "faraday/multipart"
require "time"

module Lemans
  module Environments
    class Daytona
      class Client
        attr_reader :region

        class Error < InfrastructureError
          attr_reader :status

          def initialize(message, status: nil)
            super(message)
            @status = status
          end
        end

        def self.connect(env)
          url = env.fetch("DAYTONA_V2_API_URL", "https://api.daytona.com")
          region = env["DAYTONA_TARGET"]
          key = env["DAYTONA_API_KEY"] || env["DAYTONA_TOKEN"]
          return new(url, region:) { key } if key

          jwt = env["DAYTONA_JWT_TOKEN"]
          raise ConfigError, "no Daytona credentials: set DAYTONA_API_KEY or DAYTONA_TOKEN" unless jwt

          project = env["DAYTONA_PROJECT_ID"]
          organization = env["DAYTONA_ORGANIZATION_ID"]
          auth = new(url) { jwt }
          project ||= default_project(auth, organization) if organization
          raise ConfigError, "set DAYTONA_PROJECT_ID when using DAYTONA_JWT_TOKEN with Daytona v2" unless project

          with_expiring_token(url, region:) do
            response = auth.request(:post, "auth/token", body: {
              grant_type: "urn:ietf:params:oauth:grant-type:token-exchange",
              subject_token_type: "urn:ietf:params:oauth:token-type:access_token",
              subject_token: jwt, project_id: project
            }).body
            [ response.fetch("access_token"), Time.now + response.fetch("expires_in") ]
          end
        end

        def self.default_project(auth, organization)
          cursor = nil
          loop do
            page = auth.request(:get, "orgs/#{organization}/projects", params: { cursor: }.compact).body
            project = page.fetch("projects").find { it["default"] }
            return project.fetch("id") if project

            cursor = page["next_cursor"]
            return unless cursor
          end
        end
        private_class_method :default_project

        def self.with_expiring_token(url, region: nil, token: nil, expires: nil, &issue)
          lock = Mutex.new
          new(url, region:) do
            lock.synchronize do
              token, expires = issue.call if !token || (expires && expires <= Time.now + 30)
              token
            end
          end
        end

        def initialize(url, region: nil, &token)
          @region = region
          @token = token
          @connection = Faraday.new(url: url) do |f|
            f.request :multipart
            f.request :json
            f.response :json
            f.adapter :net_http
          end
        end

        def toolbox(operation)
          id = operation.fetch("id")
          base = operation.fetch("toolbox_proxy_url").delete_suffix("/")
          url = if base.match?(/\{sandbox(?:_id|Id)\}/)
            base.gsub(/\{sandbox(?:_id|Id)\}/, id)
          else
            "#{base}/#{id}"
          end
          expires = operation["access_token_expires_at"]
          self.class.with_expiring_token(url, token: operation["access_token"], expires: expires && Time.iso8601(expires)) do
            minted = request(:post, "sandboxes/#{id}/access-token", body: { operations: %w[toolbox:exec toolbox:fs] }).body
            [ minted.fetch("access_token"), Time.iso8601(minted.fetch("expires_at")) ]
          end
        end

        # A create carrying an idempotency key can be replayed after a lost response.
        # An exec may already have changed the workspace and must only be sent once.
        def request(method, path, body: nil, params: {}, headers: {}, timeout: 65, replay: method == :get)
          attempts = 0
          begin
            attempts += 1
            response = @connection.run_request(method, path, body, headers) do |req|
              req.headers["Authorization"] = "Bearer #{@token.call}"
              req.params.update(params)
              req.options.open_timeout = 10
              req.options.timeout = timeout
              yield req if block_given?
            end
            return response if response.success?

            data = response.body
            detail = data.is_a?(Hash) ? data["message"] || data["error"] : data.to_s.byteslice(0, 500)
            raise Error.new("daytona: #{method.to_s.upcase} #{path} returned #{response.status}: #{detail}", status: response.status)
          rescue Faraday::ConnectionFailed, Faraday::TimeoutError, Error => e
            status = e.is_a?(Error) ? e.status : nil
            if replay && attempts < 4 && (!status || [ 408, 429 ].include?(status) || status >= 500)
              sleep 2**(attempts - 1)
              retry
            end
            raise if e.is_a?(Error)

            raise Error, "daytona: #{method.to_s.upcase} #{path}: #{e.message}"
          rescue Faraday::Error => e
            raise Error, "daytona: #{method.to_s.upcase} #{path}: #{e.message}"
          end
        end

        def wait_for(path, status:, pending:)
          loop do
            resource = request(:get, path, params: { wait: status, timeout_ms: 20_000 }).body
            state = resource.fetch("status")
            return resource if state == status
            next if pending.include?(state)

            raise InfrastructureError, "daytona: #{path} is #{state}: #{resource['error']}"
          end
        end
      end
    end
  end
end
