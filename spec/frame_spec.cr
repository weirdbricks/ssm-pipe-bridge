require "./spec_helper"

# The framing, on its own: what goes out must be decodable however the bytes
# arrive, and the pad must keep a vulnerable payload out of the write's tail.
class FrameTest < Minitest::Test
  # A four-byte protocol message that ends in high bytes, which is the shape the
  # agent's output path eats. `38 bf 09 6b` was really observed arriving as
  # `38` alone.
  VULNERABLE = Bytes[0x38_u8, 0xbf_u8, 0x09_u8, 0x6b_u8]

  def test_a_tiny_payload_is_padded_behind_ascii
    frame = SsmPipeFrame.encode(VULNERABLE)

    assert_equal 32, frame.size
    assert_equal Bytes[0_u8, 0_u8, 0_u8, 4_u8], frame[0, 4]
    assert_equal VULNERABLE, frame[4, 4]
    assert frame[8, 24].all? { |byte| byte < 0x80_u8 }
  end

  def test_a_large_payload_keeps_only_the_minimum_pad
    payload = Bytes.new(1024) { |index| (index % 256).to_u8 }
    frame = SsmPipeFrame.encode(payload)

    assert_equal 4 + 1024 + SsmPipeFrame::MIN_PAD, frame.size
    assert_equal payload, frame[4, 1024]
    assert frame[(frame.size - SsmPipeFrame::MIN_PAD)..].all? { |byte| byte < 0x80_u8 }
  end

  def test_payloads_split_at_arbitrary_boundaries_round_trip
    stream = IO::Memory.new
    stream.write(SsmPipeFrame.encode(VULNERABLE))
    stream.write(SsmPipeFrame.encode(Bytes[0x41_u8, 0x42_u8]))
    bytes = stream.to_slice

    decoder = SsmPipeFrame::Decoder.new
    collected = [] of Bytes
    position = 0
    while position < bytes.size
      count = Math.min(3, bytes.size - position)
      decoder.push(bytes[position, count])
      while payload = decoder.next_payload
        collected << payload
      end
      position += count
    end

    assert_equal 2, collected.size
    assert_equal VULNERABLE, collected[0]
    assert_equal Bytes[0x41_u8, 0x42_u8], collected[1]
  end

  def test_an_incomplete_frame_is_held_until_the_rest_arrives
    frame = SsmPipeFrame.encode(Bytes[0x01_u8])
    decoder = SsmPipeFrame::Decoder.new
    decoder.push(frame[0, frame.size - 1])

    assert_nil decoder.next_payload
    decoder.push(frame[(frame.size - 1)..])
    assert_equal Bytes[0x01_u8], decoder.next_payload
  end

  def test_a_length_beyond_the_maximum_is_refused
    decoder = SsmPipeFrame::Decoder.new
    decoder.push(Bytes[0xff_u8, 0xff_u8, 0xff_u8, 0xff_u8])

    assert_raises(IO::Error) { decoder.next_payload }
  end

  # The remainder after a decoded frame aliases the decoder's own buffer, so it
  # has to be copied out before the buffer is rewritten; a leftover larger than
  # the frame is what makes a mistake visible.
  def test_whole_frames_and_a_partial_one_in_one_push
    high = Bytes.new(100) { |index| (0x80_u8 + (index % 8).to_u8) }
    stream = IO::Memory.new
    stream.write(SsmPipeFrame.encode(VULNERABLE))
    stream.write(SsmPipeFrame.encode(high))
    stream.write(SsmPipeFrame.encode(Bytes[0x01_u8])[0, 7])

    decoder = SsmPipeFrame::Decoder.new
    decoder.push(stream.to_slice)
    collected = [] of Bytes
    while payload = decoder.next_payload
      collected << payload
    end

    assert_equal 2, collected.size
    assert_equal VULNERABLE, collected[0]
    assert_equal high, collected[1]
    assert_nil decoder.next_payload
  end

  def test_the_frame_size_is_the_length_prefix_plus_payload_plus_pad
    assert_equal 4 + 1 + SsmPipeFrame.pad_size(1), SsmPipeFrame.frame_size(1)
    assert_equal 4 + 40 + SsmPipeFrame.pad_size(40), SsmPipeFrame.frame_size(40)
  end

  def test_a_payload_at_the_maximum_is_accepted_and_one_past_it_refused
    assert_equal SsmPipeFrame.frame_size(SsmPipeFrame::MAX_PAYLOAD),
      SsmPipeFrame.encode(Bytes.new(SsmPipeFrame::MAX_PAYLOAD)).size

    assert_raises(ArgumentError) do
      SsmPipeFrame.encode(Bytes.new(SsmPipeFrame::MAX_PAYLOAD + 1))
    end
  end

  # A single push can carry many frames; the decoder has to drain them in
  # order without losing or reordering the buffered remainder.
  def test_many_frames_in_one_push_decode_in_order_and_round_trip
    payloads = Array.new(300) do |index|
      Bytes.new(index % 17 + 1) { |offset| ((index + offset) % 251).to_u8 }
    end
    stream = IO::Memory.new
    payloads.each { |payload| stream.write(SsmPipeFrame.encode(payload)) }

    decoder = SsmPipeFrame::Decoder.new
    decoder.push(stream.to_slice)
    collected = [] of Bytes
    while payload = decoder.next_payload
      collected << payload
    end

    assert_equal 300, collected.size
    assert_equal payloads, collected
    assert_nil decoder.next_payload
  end

  # A payload returned by next_payload must not alias the decoder's buffer:
  # pushing further bytes rewrites that buffer and would corrupt a payload the
  # caller still holds.
  def test_a_payload_stays_intact_after_more_bytes_are_pushed
    first = Bytes.new(64, 0x11_u8)
    second = Bytes.new(512, 0x22_u8)
    decoder = SsmPipeFrame::Decoder.new
    decoder.push(SsmPipeFrame.encode(first))
    payload = decoder.next_payload
    assert_equal first, payload

    decoder.push(SsmPipeFrame.encode(second))
    assert_equal first, payload
    assert_equal second, decoder.next_payload
    assert_equal first, payload
  end
end
