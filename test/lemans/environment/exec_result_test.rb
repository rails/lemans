# frozen_string_literal: true

require "test_helper"

class EnvironmentExecResultTest < Minitest::Test
  ExecResult = Lemans::Environment::ExecResult

  def test_spill_boundary_and_repeated_reads
    prefix = "x" * (ExecResult::MEMORY_LIMIT - 1)
    small = ExecResult.capture("small") do |buffer|
      buffer.write(prefix)
      buffer.write("!")
      0
    end
    large = ExecResult.capture("large") do |buffer|
      buffer.write(prefix)
      buffer.write("\xC3".b)
      buffer.write("\xA9\xFF".b)
      2
    end

    assert small.success?
    assert_equal prefix + "!", small.output
    assert_equal StringIO, small.open_output(&:class)
    assert_equal prefix + "é�", large.output
    assert_equal 2, large.exit_code
    assert_equal "xxxx", large.output(limit: 4)
    large.open_output do |io|
      assert_equal prefix.b + "\xC3\xA9\xFF".b, io.read.b
      assert_equal 0, large.open_output(&:pos)
    end
  end
end
