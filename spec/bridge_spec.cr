require "./spec_helper"
require "file_utils"

# The bridge end to end, with `/bin/sh -c` standing in for the real worker:
# framed input goes in, the child's output comes back framed, and the exit
# status is the child's. No network, no agent.
class BridgeTest < Minitest::Test
  private def with_stderr_file(&)
    path = File.join(Dir.tempdir, "ssm-pipe-bridge-#{Random::Secure.hex(6)}")
    previous = ENV["SSM_PIPE_STDERR"]?
    legacy = ENV["KRIKRI_SSM_PIPE_STDERR"]?
    ENV["SSM_PIPE_STDERR"] = path
    ENV.delete("KRIKRI_SSM_PIPE_STDERR")
    begin
      yield path
    ensure
      ENV.delete("SSM_PIPE_STDERR")
      ENV["SSM_PIPE_STDERR"] = previous if previous
      ENV["KRIKRI_SSM_PIPE_STDERR"] = legacy if legacy
      File.delete(path) if File.exists?(path)
    end
  end

  # Framed input for a run: the client's direction carries no pad, because only
  # the agent's output path truncates. Each payload is a 4-byte big-endian
  # length and that many bytes, and a zero length closes the child's stdin.
  private def framed(payloads : Array(String)) : IO::Memory
    io = IO::Memory.new
    payloads.each do |text|
      header = Bytes.new(4)
      IO::ByteFormat::BigEndian.encode(text.bytesize.to_u32, header)
      io.write(header)
      io.write(text.to_slice)
    end
    io.write(Bytes[0_u8, 0_u8, 0_u8, 0_u8])
    io.rewind
    io
  end

  private def decode(io : IO::Memory) : Array(String)
    io.rewind
    decoder = SsmPipeFrame::Decoder.new
    decoder.push(io.to_slice)
    payloads = [] of String
    while payload = decoder.next_payload
      payloads << String.new(payload)
    end
    payloads
  end

  # `--probe` is the runner script's exec check: it must answer without
  # spawning anything, so a loader failure is caught before the start marker.
  def test_the_probe_answers_zero_and_spawns_nothing
    assert_equal 0, SsmPipeBridge.run(["--probe"], IO::Memory.new, IO::Memory.new)
  end

  def test_a_missing_command_is_refused_with_the_usage_status
    with_stderr_file do |path|
      output = IO::Memory.new
      status = SsmPipeBridge.run([] of String, IO::Memory.new, output)

      assert_equal 64, status
      assert_empty output.to_slice
      assert_includes File.read(path), "no command given"
    end
  end

  # A target without the program is a pre-protocol failure: the status and the
  # reason have to reach the caller, not a silent empty stream.
  def test_a_program_that_does_not_exist_is_named
    with_stderr_file do |path|
      status = SsmPipeBridge.run(["/nonexistent/rsync"], IO::Memory.new, IO::Memory.new)

      assert_equal 127, status
      assert_includes File.read(path), "cannot run /nonexistent/rsync"
    end
  end

  # The whole point of the bridge: the child's bytes come back through the
  # framing, and its stdin is closed by the zero-length frame so a worker that
  # waits for end of input exits.
  def test_output_comes_back_framed_and_input_is_pumped
    with_stderr_file do |_|
      output = IO::Memory.new
      status = SsmPipeBridge.run(["/bin/sh", "-c", "cat"], framed(["hello", "world"]), output)

      assert_equal 0, status
      # A frame boundary is the child's write, not the client's: `cat` may echo
      # both payloads in one read, so the stream is compared whole.
      assert_equal "helloworld", decode(output).join
    end
  end

  def test_the_child_status_is_the_bridge_status
    with_stderr_file do |_|
      status = SsmPipeBridge.run(["/bin/sh", "-c", "exit 7"], framed([] of String), IO::Memory.new)

      assert_equal 7, status
    end
  end

  # ssh semantics: a signaled child reports 128 plus the signal, so a caller
  # that reads exit codes sees something conventional.
  def test_a_signaled_child_reports_128_plus_the_signal
    with_stderr_file do |_|
      status = SsmPipeBridge.run(["/bin/sh", "-c", "kill -TERM $$"], framed([] of String), IO::Memory.new)

      assert_equal 128 + 15, status
    end
  end

  # The child's stderr never shares the protocol stream: it lands in the file
  # the caller named, and the framed output carries only stdout.
  def test_the_child_stderr_goes_to_the_named_file
    with_stderr_file do |path|
      output = IO::Memory.new
      status = SsmPipeBridge.run(
        ["/bin/sh", "-c", "echo oops >&2; echo data"],
        framed([] of String), output)

      assert_equal 0, status
      assert_equal ["data\n"], decode(output)
      assert_includes File.read(path), "oops"
    end
  end

  # Without the file the bridge still runs, and the diagnostics go nowhere
  # rather than onto the protocol.
  def test_a_run_without_a_named_stderr_file_is_still_a_run
    previous = ENV["SSM_PIPE_STDERR"]?
    legacy = ENV["KRIKRI_SSM_PIPE_STDERR"]?
    ENV.delete("SSM_PIPE_STDERR")
    ENV.delete("KRIKRI_SSM_PIPE_STDERR")
    begin
      output = IO::Memory.new
      status = SsmPipeBridge.run(["/bin/sh", "-c", "echo hi"], framed([] of String), output)

      assert_equal 0, status
      assert_equal ["hi\n"], decode(output)
    ensure
      ENV["SSM_PIPE_STDERR"] = previous if previous
      ENV["KRIKRI_SSM_PIPE_STDERR"] = legacy if legacy
    end
  end

  # krikri's runner script still exports the old name, so the legacy variable
  # has to work until that script switches.
  def test_the_legacy_stderr_variable_is_still_honoured
    path = File.join(Dir.tempdir, "ssm-pipe-bridge-legacy-#{Random::Secure.hex(6)}")
    previous = ENV["SSM_PIPE_STDERR"]?
    ENV.delete("SSM_PIPE_STDERR")
    ENV["KRIKRI_SSM_PIPE_STDERR"] = path
    begin
      status = SsmPipeBridge.run(
        ["/bin/sh", "-c", "echo legacy >&2"], framed([] of String), IO::Memory.new)

      assert_equal 0, status
      assert_includes File.read(path), "legacy"
    ensure
      ENV.delete("KRIKRI_SSM_PIPE_STDERR")
      ENV["SSM_PIPE_STDERR"] = previous if previous
      File.delete(path) if File.exists?(path)
    end
  end

  # A payload larger than the pump's chunk size is not one frame, and the
  # decoder still reassembles the stream the child wrote.
  def test_a_child_that_writes_more_than_one_chunk_round_trips
    with_stderr_file do |_|
      output = IO::Memory.new
      status = SsmPipeBridge.run(
        ["/bin/sh", "-c", "head -c 200000 /dev/zero | tr '\\0' 'a'"],
        framed([] of String), output)

      assert_equal 0, status
      decoded = decode(output)
      assert_equal 200_000, decoded.sum(&.bytesize)
      assert decoded.all? { |text| text.each_char.all? { |char| char == 'a' } }
    end
  end

  # A wire length is bounded before it allocates: a corrupt header must not
  # make the bridge reserve a full UInt32 of payload, and closing the child's
  # stdin lets a worker that waits for end of input exit promptly.
  def test_an_input_length_beyond_the_maximum_is_refused_without_allocating
    with_stderr_file do |_|
      input = IO::Memory.new
      input.write(Bytes[0xff_u8, 0xff_u8, 0xff_u8, 0xff_u8])
      input.rewind
      output = IO::Memory.new
      status = SsmPipeBridge.run(["/bin/sh", "-c", "cat"], input, output)

      assert_equal 0, status
      assert_empty decode(output)
    end
  end

  # A partial input frame at end of stream is still an end of input: the
  # child's stdin closes and the run returns its status instead of blocking on
  # a payload that will never arrive.
  def test_a_partial_input_frame_at_end_of_stream_closes_stdin
    with_stderr_file do |_|
      input = IO::Memory.new
      header = Bytes.new(4)
      IO::ByteFormat::BigEndian.encode(8_u32, header)
      input.write(header)
      input.write(Bytes[0x61_u8, 0x62_u8, 0x63_u8])
      input.rewind
      output = IO::Memory.new
      status = SsmPipeBridge.run(["/bin/sh", "-c", "cat"], input, output)

      assert_equal 0, status
      assert_empty decode(output)
    end
  end

  # An unexecutable file is a different failure from a missing program: ssh
  # reports 126, and the stderr file names the file that could not be run.
  def test_a_program_that_is_not_executable_reports_126_and_is_named
    path = File.join(Dir.tempdir, "ssm-pipe-bridge-not-executable-#{Random::Secure.hex(6)}")
    File.write(path, "#!/bin/sh\nexit 0\n")
    File.chmod(path, 0o644)
    begin
      with_stderr_file do |stderr_path|
        status = SsmPipeBridge.run([path], IO::Memory.new, IO::Memory.new)

        assert_equal 126, status
        assert_includes File.read(stderr_path), path
      end
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  # The stderr file can hold remote errors with file names in them, so it is
  # created owner read/write only, with no group or other bits.
  def test_the_stderr_file_is_created_0600
    with_stderr_file do |path|
      status = SsmPipeBridge.run(
        ["/bin/sh", "-c", "true"], framed([] of String), IO::Memory.new)

      assert_equal 0, status
      mode = File.info(path).permissions
      assert_equal 0o600, mode.value.to_i
    end
  end

  # Losing stderr diagnostics is the price of not corrupting the stream, so an
  # unopenable stderr file must not take the run down with it.
  def test_a_run_still_works_when_the_stderr_file_cannot_be_opened
    missing_dir = File.join(Dir.tempdir, "ssm-pipe-bridge-missing-#{Random::Secure.hex(6)}")
    path = File.join(missing_dir, "stderr")
    previous = ENV["SSM_PIPE_STDERR"]?
    legacy = ENV["KRIKRI_SSM_PIPE_STDERR"]?
    ENV["SSM_PIPE_STDERR"] = path
    ENV.delete("KRIKRI_SSM_PIPE_STDERR")
    begin
      output = IO::Memory.new
      status = SsmPipeBridge.run(
        ["/bin/sh", "-c", "echo data"], framed([] of String), output)

      assert_equal 0, status
      assert_equal ["data\n"], decode(output)
    ensure
      ENV.delete("SSM_PIPE_STDERR")
      ENV["SSM_PIPE_STDERR"] = previous if previous
      ENV["KRIKRI_SSM_PIPE_STDERR"] = legacy if legacy
    end
  end

  # A session that goes away surfaces as IO::Error in the output pump: the
  # child must be SIGKILLed and reaped, so the run returns 128 + 9 promptly
  # instead of hanging on a child that outlives the session.
  def test_an_io_error_on_the_output_pump_kills_the_child_and_returns_137
    with_stderr_file do |_|
      status = SsmPipeBridge.run(
        ["/bin/sh", "-c", "echo data; exec sleep 30"],
        framed([] of String), SessionGoneOutput.new)

      assert_equal 128 + 9, status
    end
  end
end

# An output stream whose write always fails, standing in for a session that
# has gone away while the child is still running.
class SessionGoneOutput < IO
  def read(slice : Bytes) : Int32
    raise IO::Error.new("session gone")
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("session gone")
  end
end
