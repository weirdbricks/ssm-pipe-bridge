require "./spec_helper"

# The binary a session runs, end to end: one build per suite run, then a
# handful of subprocess runs over pipes, with no agent and no network.
CLI_SOURCE = File.expand_path("../src/cli.cr", __DIR__)
CLI_BINARY = File.join(Dir.tempdir, "ssm-pipe-bridge-cli-#{Random::Secure.hex(6)}")

build_output = IO::Memory.new
build_status = Process.run("crystal", ["build", CLI_SOURCE, "-o", CLI_BINARY],
  output: build_output, error: build_output)
unless build_status.success?
  raise "failed to build #{CLI_SOURCE}: #{build_output}"
end

Minitest.after_run do
  File.delete(CLI_BINARY) if File.exists?(CLI_BINARY)
end

class CliTest < Minitest::Test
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

  # Run the built binary as a session would, with framed input on stdin and
  # stdout captured for decoding. The stderr file is disabled so the test does
  # not leave a diagnostic file behind.
  private def run_cli(args : Array(String), input : IO) : {Process::Status, IO::Memory}
    output = IO::Memory.new
    status = Process.run(CLI_BINARY, args,
      input: input,
      output: output,
      error: Process::Redirect::Close,
      env: {"SSM_PIPE_STDERR" => nil, "KRIKRI_SSM_PIPE_STDERR" => nil})
    {status, output}
  end

  # `--probe` is the runner script's exec check: the shipped binary must load
  # and answer zero without a session.
  def test_the_binary_probe_exits_zero
    status, output = run_cli(["--probe"], IO::Memory.new)

    assert_equal 0, status.exit_code
    assert_empty decode(output)
  end

  # The status the session sees is the child's, and the zero-length input frame
  # is what lets a worker that waits for end of input finish at all.
  def test_the_binary_reports_the_child_status
    status, output = run_cli(["/bin/sh", "-c", "exit 7"], framed([] of String))

    assert_equal 7, status.exit_code
    assert_empty decode(output)
  end

  # A target without the program is a pre-protocol failure: the binary exits
  # 127 so the runner records a conventional ssh status.
  def test_the_binary_reports_a_missing_program_as_127
    status, output = run_cli(["/nonexistent/rsync"], framed([] of String))

    assert_equal 127, status.exit_code
    assert_empty decode(output)
  end
end
