# frozen_string_literal: true

require "digest"
require "timeout"

module Lemans
  module Environments
    class Daytona
      class ImageStore
        LOCKS = Concurrent::Map.new

        def initialize(client, image, timeout:, logger: nil)
          @client = client
          @image = image
          @region = client.region
          @timeout = timeout
          @logger = logger
        end

        def prepare
          Timeout.timeout(@timeout, InfrastructureError, "daytona: image did not become ready within #{@timeout}s") do
            context = BuildContext.new(@image.dockerfile_path) if @image.built?
            digest = context ? context.digest : @image.digest
            name = "lemans-#{Digest::SHA256.hexdigest([ @region, digest ].join(":"))[0, 32]}"
            LOCKS.compute_if_absent(name) { Mutex.new }.synchronize do
              image = lookup(name)
              return image.fetch("id") if image && image["status"] == "ready"

              if !image || image["status"] == "failed"
                @logger&.call("lemans: preparing Daytona image #{name}\n")
                image = create(name, context)
              end
              @client.wait_for("images/#{image.fetch('id')}", status: "ready", pending: %w[pending building]).fetch("id")
            end
          end
        rescue SystemCallError => e
          raise InfrastructureError, "daytona: could not prepare #{@image}: #{e.message}"
        end

        private

        def lookup(name)
          @client.request(:get, "images/#{name}").body
        rescue Client::Error => e
          raise unless e.status == 404
        end

        def create(name, context)
          fields = { name:, region_id: @region }.compact
          unless context
            return @client.request(:post, "images", body: fields.merge(source: { type: "registry", ref: @image.reference }), replay: true).body
          end

          context.with_archive do |file|
            dockerfile = @image.dockerfile_path.basename.to_s
            if file.size <= 64 * 1024**2
              context_part = Faraday::Multipart::FilePart.new(file, "application/x-tar", "context.tar")
              @client.request(:post, "images", body: fields.merge(context: context_part, dockerfile:), timeout: @timeout, replay: true) { file.rewind }.body
            else
              upload = upload_context(file, dockerfile)
              @client.request(:post, "images", body: fields.merge(context_upload_id: upload.fetch("id"), region_id: upload.fetch("region_id")), replay: true).body
            end
          end
        rescue Client::Error => e
          # A concurrent builder can reserve our content-derived name before its
          # tar (with different checkout mtimes) matches the server's deduplication.
          other = lookup(name) if e.status == 409
          raise unless other && %w[pending building ready].include?(other["status"])

          other
        end

        def upload_context(file, dockerfile)
          fields = { bytes: file.size, sha256: Digest::SHA256.file(file.path).hexdigest, dockerfile:, region_id: @region }.compact
          upload = @client.request(:post, "build-contexts", body: fields).body
          unless upload["state"] == "ready"
            # Part URLs carry their own credentials. Never attach the project key.
            storage = Faraday.new(request: { timeout: @timeout })
            upload.fetch("parts").each do |part|
              file.seek((part.fetch("part_number") - 1) * upload.fetch("part_size"))
              response = storage.put(part.fetch("url"), file.read(part.fetch("bytes")), "Content-Type" => "application/octet-stream")
              raise InfrastructureError, "daytona: context upload returned HTTP #{response.status}" unless response.success?
            end
            @client.request(:post, "build-contexts/#{upload.fetch('id')}/complete", body: { region_id: upload.fetch("region_id") }, timeout: @timeout, replay: true)
          end
          upload
        rescue Faraday::Error => e
          raise InfrastructureError, "daytona: context upload failed (#{e.class})"
        end
      end
    end
  end
end
