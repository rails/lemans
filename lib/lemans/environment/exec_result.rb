# frozen_string_literal: true

require "stringio"
require "tempfile"

module Lemans
  class Environment
    # Backends interleave a command's streams before we ever see them, so one
    # output field is the honest shape.
    class ExecResult < Data.define(:command, :exit_code, :output, :duration)
      MEMORY_LIMIT = 200_000

      def self.capture(command)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        buffer = Buffer.new
        exit_code = yield buffer
        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        result = new(command:, exit_code:, output: buffer.finish, duration: duration.round(3))
      ensure
        buffer&.discard unless result
      end

      def success? = exit_code.zero?

      alias_method :source, :output
      private :source

      def output(limit: nil)
        return open_output { it.each_char.take(limit).join.scrub } if limit

        text = source.is_a?(Tempfile) ? open_output(&:read) : source
        text.is_a?(String) && !text.valid_encoding? ? text.scrub : text
      end

      def open_output(&)
        if source.is_a?(Tempfile)
          File.open(source.path, "rb:UTF-8:-", &)
        else
          StringIO.open(source.to_s, "r", &)
        end
      end

      def close
        source.close! if source.is_a?(Tempfile)
      end

      class Buffer
        def initialize
          @io = StringIO.new("".b)
        end

        def write(chunk)
          if @io.is_a?(StringIO) && size + chunk.bytesize > MEMORY_LIMIT
            memory = @io
            @io = Tempfile.new("lemans-exec", binmode: true)
            @io.write(memory.string)
          end
          @io.write(chunk)
        end

        def size = @io.size

        def finish
          return @io.string.force_encoding(Encoding::UTF_8) if @io.is_a?(StringIO)

          @io.close
          @io
        end

        def discard
          @io.close! if @io.is_a?(Tempfile)
        end
      end
      private_constant :Buffer
    end
  end
end
