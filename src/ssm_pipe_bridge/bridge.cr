require "./frame"

# The target-side half of the pipe: the command a session runs, which
# spawns the real worker and pumps bytes both ways.
#
# It runs as the session's command, so its own stdin/stdout are the pty.
# rsync's server cannot talk its binary protocol through a terminal (a
# raw-mode pty still stalls it after the startup exchange), but it can
# through pipes: this bridge spawns the command with real pipes and pumps
# both directions unchanged. The exit status is the child's; the runner's
# EXIT trap records it in the status file, because the agent delivers no
# ExitCode payload for every session (verified against a real agent).
#
# Output goes out as padded length-prefixed frames (SsmPipeFrame): the
# agent's output path holds back a small chunk tail that starts with a
# high byte and loses it at end of stream, which would eat rsync's
# handshake messages. The helper strips the frame and pad again.
#
# The child's stderr goes to the file the caller names in the environment
# (SSM_PIPE_STDERR; the legacy KRIKRI_SSM_PIPE_STDERR is still read, because
# krikri's runner script exports that name), not the pty: sharing the pty
# would corrupt the protocol, but discarding it entirely loses the only
# diagnostic a pre-protocol failure has. The protocol's own errors reach the
# client either way.
module SsmPipeBridge
  extend self

  PUMP_CHUNK_BYTES = 64 * 1024

  def run(argv : Array(String), input : IO = STDIN, output : IO = STDOUT) : Int32
    # Runner-script probe: catches exec-format/loader failures BEFORE the
    # start marker, while a diagnostic can still be shown to the client.
    return 0 if argv == ["--probe"]

    error_io = open_error_io

    # A spawn failure (no rsync on the target, exec-format error, ...) must
    # reach the stderr file too: the runner sends this bridge's own stderr
    # to /dev/null, so without this rescue the caller sees only an empty
    # file and an unexplained error. The ensure closes the file on every
    # early exit and right after a successful spawn, when the child has
    # inherited the descriptor and the parent no longer needs it.
    process = begin
      if argv.empty?
        error_io.puts "ssm-pipe-bridge: no command given"
        return 64
      end

      Process.new(argv[0], argv[1..],
        input: Process::Redirect::Pipe,
        output: Process::Redirect::Pipe,
        error: error_io)
    rescue ex : File::NotFoundError
      error_io.puts "ssm-pipe-bridge: cannot run #{argv[0]}: #{ex.message}"
      return 127
    rescue ex : IO::Error
      error_io.puts "ssm-pipe-bridge: cannot run #{argv[0]}: #{ex.message}"
      return 126
    ensure
      error_io.close
    end

    # Input arrives framed: a 4-byte big-endian length followed by that many
    # bytes, and a zero length means end of input. A pty has no EOF to send
    # (raw mode has no VEOF), and rsync's server waits for its stdin to
    # close before it exits - without this frame the pull stalls. The child
    # gets its stdin closed on the zero-length frame.
    spawn { pump_framed_input(input, process) }

    # One padded frame per chunk, written and flushed together (see
    # SsmPipeFrame for why the pad matters). The frame buffer is allocated
    # once and reused so a large transfer does not churn 64KB per read.
    buffer = Bytes.new(PUMP_CHUNK_BYTES)
    frame = Bytes.new(SsmPipeFrame.frame_size(PUMP_CHUNK_BYTES))
    pump_failed = false
    begin
      while (count = process.output.read(buffer)) > 0
        output.write(SsmPipeFrame.encode(buffer[0, count], frame))
        output.flush
      end
    rescue IO::Error
      pump_failed = true
    end

    if pump_failed
      # The session is gone, so its status cannot be delivered anyway, and
      # waiting on a child still blocked writing to the dead pipe can hang.
      # Signal before closing the pipes: closing first can wake a blocked
      # write with SIGPIPE and race the status to 128 + 13.
      begin
        process.signal(Signal::KILL)
      rescue
        # The child is already gone; wait below still reaps it.
      end
      status = process.wait
      process.input.close
      process.output.close
    else
      status = process.wait
    end
    # ssh semantics: 128 + signal number for a signaled child, so rsync and
    # the task see a conventional status instead of a flat 128.
    if code = status.exit_code?
      code
    elsif signal = status.exit_signal?
      128 + signal.value
    else
      128
    end
  end

  private def open_error_io : IO
    # The runner may hand us a file for the command's stderr: sharing the
    # pty would corrupt the protocol, but discarding it entirely loses the
    # only diagnostic a pre-protocol failure has. The file is 0600: it can
    # hold remote command errors with file names in them. If the named file
    # cannot be opened (missing directory, unwritable), the null device is
    # still better than dying with a stack trace the runner discards.
    if path = ENV["SSM_PIPE_STDERR"]? || ENV["KRIKRI_SSM_PIPE_STDERR"]?
      begin
        File.open(path, "w", perm: 0o600)
      rescue File::Error
        File.open(File::NULL, "w")
      end
    else
      File.open(File::NULL, "w")
    end
  end

  private def pump_framed_input(input : IO, process : Process) : Nil
    header = Bytes.new(4)
    begin
      loop do
        input.read_fully(header)
        length = IO::ByteFormat::BigEndian.decode(UInt32, header)
        if length == 0
          process.input.close
          break
        end
        if length > SsmPipeFrame::MAX_PAYLOAD
          # Corrupt or foreign framing: refuse the allocation (the
          # length is a full UInt32) and end the input so the child
          # fails fast instead of blocking on a payload that never
          # arrives.
          process.input.close
          break
        end
        payload = Bytes.new(length)
        input.read_fully(payload)
        process.input.write(payload)
        process.input.flush
      end
    rescue IO::Error | IO::EOFError
      # The session ended mid-frame or the child went away: close its stdin
      # so it sees end of input, and its status is the result.
      process.input.close
    end
  end
end
