# Length-prefixed framing for the SSM rsync pipe's output half (see
# SsmPipeBridge and SsmTransport.pipe).
#
# The real agent's output path holds back the tail of a chunk when the tail
# starts with a high byte (>= 0x80) and is at most three bytes long, and
# prepends it to the next chunk; at end of stream those bytes are lost, and
# interactively they deadlock the protocol (rsync's handshake messages are
# exactly the vulnerable size). Verified against a real agent: the
# four-byte message `38 bf 09 6b` arrived as the single byte `38`, and a
# held `bf 42` reappeared prefixed to the next write two seconds later.
#
# Every chunk therefore goes out as one frame, written with a single
# write+flush and padded so that no high byte can sit in the last three
# bytes of the write:
#
#     4-byte big-endian payload length | payload | pad
#
# The pad is ASCII and the helper strips it. It is at least MIN_PAD bytes
# and grows for tiny payloads, so a vulnerable payload always sits behind
# further ASCII bytes and the write is never shorter than
# 4 + PAYLOAD_ZONE.
module SsmPipeFrame
  extend self

  MIN_PAD      =  4
  PAYLOAD_ZONE = 28
  MAX_PAYLOAD  = 64 * 1024
  PAD_BYTE     = 0x4b_u8 # 'K'

  def pad_size(payload_size : Int32) : Int32
    Math.max(MIN_PAD, PAYLOAD_ZONE - payload_size)
  end

  def frame_size(payload_size : Int32) : Int32
    4 + payload_size + pad_size(payload_size)
  end

  def encode(payload : Bytes) : Bytes
    check_payload_size(payload.size)
    encode_into(payload, Bytes.new(frame_size(payload.size)))
  end

  # Same frame, written into a caller-owned buffer so the output pump can
  # reuse one allocation across chunks. Returns the populated prefix of
  # *into*; bytes past the frame are left untouched.
  def encode(payload : Bytes, into : Bytes) : Bytes
    check_payload_size(payload.size)
    size = frame_size(payload.size)
    if into.size < size
      raise ArgumentError.new("rsync pipe frame of #{size} bytes does not fit in a #{into.size}-byte buffer")
    end
    encode_into(payload, into[0, size])
  end

  private def check_payload_size(size : Int32) : Nil
    if size > MAX_PAYLOAD
      raise ArgumentError.new("rsync pipe frame payload of #{size} bytes exceeds the maximum")
    end
  end

  private def encode_into(payload : Bytes, frame : Bytes) : Bytes
    frame.fill(PAD_BYTE)
    IO::ByteFormat::BigEndian.encode(payload.size.to_u32, frame)
    payload.copy_to(frame + 4)
    frame
  end

  # Incremental decoder: push the raw stream as it arrives, pull complete
  # payloads. Bytes of an incomplete frame stay buffered until the rest
  # arrives; a length beyond *max_payload* means the stream is not ours.
  #
  # A single push can carry many frames, so next_payload advances a consumed
  # offset instead of rewriting the buffer per frame: only the payload is
  # copied out, and the unconsumed remainder is moved to the front at most
  # once per push (move_from because source and destination overlap in the
  # same buffer). The payload still has to be copied, because callers hold
  # it across later pushes.
  class Decoder
    def initialize(@max_payload : Int32 = MAX_PAYLOAD)
      @buffer = Bytes.empty
      @size = 0
      @consumed = 0
    end

    def push(bytes : Bytes) : Nil
      compact
      return if bytes.empty?
      ensure_capacity(@size + bytes.size)
      bytes.copy_to(@buffer + @size)
      @size += bytes.size
    end

    def next_payload : Bytes?
      available = @size - @consumed
      return if available < 4
      length = IO::ByteFormat::BigEndian.decode(UInt32, @buffer[@consumed, 4])
      if length > @max_payload.to_u32
        raise IO::Error.new("rsync pipe frame of #{length} bytes exceeds the bridge's maximum")
      end
      length = length.to_i
      total = SsmPipeFrame.frame_size(length)
      return if available < total
      payload = @buffer[@consumed + 4, length].dup
      @consumed += total
      payload
    end

    private def compact : Nil
      return if @consumed == 0
      remaining = @size - @consumed
      if remaining > 0
        @buffer[0, remaining].move_from(@buffer[@consumed, remaining])
      end
      @size = remaining
      @consumed = 0
    end

    private def ensure_capacity(needed : Int32) : Nil
      return if needed <= @buffer.size
      capacity = Math.max(@buffer.size * 2, needed)
      grown = Bytes.new(capacity)
      @buffer[0, @size].copy_to(grown) if @size > 0
      @buffer = grown
    end
  end
end
