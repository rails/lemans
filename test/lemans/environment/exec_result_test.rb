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
    path = large.open_output do |io|
      assert_equal prefix.b + "\xC3\xA9\xFF".b, io.read.b
      assert_equal 0, large.open_output(&:pos)
      io.path
    end
    large.close
    refute_path_exists path
  end

  def test_interrupted_capture_discards_the_tempfile
    Dir.mktmpdir do |dir|
      Dir.stub(:tmpdir, dir) do
        assert_raises(IOError) do
          ExecResult.capture("interrupted") do |buffer|
            buffer.write("x" * (ExecResult::MEMORY_LIMIT + 1))
            raise IOError, "read failed"
          end
        end

        assert_empty Dir.children(dir)
      end
    end
  end
end
