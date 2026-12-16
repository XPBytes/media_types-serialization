require 'test_helper'

require 'media_types/serialization/streaming_body'

class MediaTypes::StreamingBodyTest < Minitest::Test
  StreamingBody = ::MediaTypes::Serialization::StreamingBody

  def test_runs_nothing_until_each_is_called_with_a_block
    trail = []
    body = StreamingBody.new { |io| trail << :ran; io << 'data' }

    enumerator = body.each

    assert_kind_of Enumerator, enumerator
    assert_empty trail
    assert_equal ['data'], enumerator.to_a
    assert_equal [:ran], trail
  end

  def test_sends_the_first_write_at_once_then_chunks_of_the_buffer_size
    body = StreamingBody.new(buffer_size: 16) do |io|
      io << 'first'
      io << 'abcdefgh' << 'ijklmnop'
      io.write('q')
      io << ('x' * 20)
      io << 'end'
    end

    assert_equal ['first', 'abcdefghijklmnop', 'q', 'x' * 20, 'end'], body.each.to_a
  end

  def test_chunks_can_be_kept
    # Rows smaller than the buffer, so they go through it: each one is flushed when the next would not fit.
    body = StreamingBody.new(buffer_size: 8) { |io| 6.times { |i| io << "row#{i}\n" } }

    # A buffer that is cleared and reused would make these all the same (empty) String.
    chunks = body.each.to_a

    assert_equal 6.times.map { |i| "row#{i}\n" }, chunks
    assert_equal chunks.size, chunks.map(&:object_id).uniq.size
  end

  def test_chunks_are_binary_and_empty_writes_are_skipped
    body = StreamingBody.new(buffer_size: 0) { |io| io << 'é' << '' << nil.to_s << 'ü' }

    chunks = body.each.to_a

    assert_equal ['é'.b, 'ü'.b], chunks
    assert_equal [Encoding::BINARY], chunks.map(&:encoding).uniq
  end

  def test_write_returns_the_number_of_bytes
    returned = nil
    StreamingBody.new { |io| returned = io.write('ab', 'é') }.each { |_chunk| }

    assert_equal 4, returned
  end

  def test_works_as_csv_output
    require 'csv'
    body = StreamingBody.new(buffer_size: 0) { |io| CSV(io) { |csv| csv << %w[a b]; csv << %w[c d] } }

    assert_equal "a,b\nc,d\n", body.each.to_a.join
  end

  def test_a_failed_write_stops_the_writer_even_when_it_rescues
    trail = []
    body = StreamingBody.new(buffer_size: 0) do |io|
      %w[a b c].each do |row|
        trail << row
        io << row
      rescue StandardError
        trail << :rescued
      end
    ensure
      trail << :ensure
    end

    received = []
    error = assert_raises(IOError) do
      body.each do |chunk|
        raise IOError, 'closed stream' unless received.empty?

        received << chunk
      end
    end

    assert_equal 'closed stream', error.message
    assert_equal ['a'], received
    assert_equal ['a', 'b', :ensure], trail
  end

  def test_a_wrapped_enumerator_stops_when_a_write_fails_even_when_it_rescues
    trail = []
    enumerator = Enumerator.new do |parts|
      %w[a b c].each do |row|
        trail << row
        parts << row
      rescue StandardError
        trail << :rescued
      end
    ensure
      trail << :ensure
    end

    received = []
    assert_raises(IOError) do
      StreamingBody.wrap(enumerator).each do |chunk|
        raise IOError, 'closed stream' unless received.empty?

        received << chunk
      end
    end

    assert_equal ['a'], received
    assert_equal ['a', 'b', :ensure], trail
  end

  def test_wrap_keeps_the_parts_as_they_are
    body = StreamingBody.wrap(%w[a bb ccc].each)

    assert_equal %w[a bb ccc], body.each.to_a
  end

  def test_wrap_leaves_a_streaming_body_alone
    body = StreamingBody.new { |io| io << 'a' }

    assert_same body, StreamingBody.wrap(body)
  end

  def test_break_in_each_stops_the_writer
    trail = []
    body = StreamingBody.new(buffer_size: 0) do |io|
      %w[a b c].each do |row|
        trail << row
        io << row
      end
    ensure
      trail << :ensure
    end

    received = []
    body.each do |chunk|
      received << chunk
      break
    end

    assert_equal ['a'], received
    assert_equal ['a', :ensure], trail
  end

  def test_an_error_in_the_writer_is_raised_and_nothing_more_is_sent
    body = StreamingBody.new(buffer_size: 1024) do |io|
      io << 'first'
      io << 'buffered'
      raise ArgumentError, 'broken export'
    end

    received = []
    assert_raises(ArgumentError) { body.each { |chunk| received << chunk } }

    assert_equal ['first'], received
  end

  def test_preview_shows_a_short_body_completely
    assert_equal "a,b\nc,d\n", StreamingBody.preview(["a,b\n", "c,d\n"].each)
  end

  def test_preview_stops_reading_at_the_limit
    trail = []
    body = StreamingBody.new(buffer_size: 0) do |io|
      10.times do |i|
        trail << i
        io << "#{i}234"
      end
    ensure
      trail << :ensure
    end

    preview = StreamingBody.preview(body, limit: 8)

    assert preview.start_with?('02341234'), preview
    assert_includes preview, 'truncated'
    assert_equal [0, 1, 2, :ensure], trail
  end

  def test_preview_of_binary_output_is_valid_text
    preview = StreamingBody.preview(["\xFF\xFEbinary\x00".b, 'é'.b].each)

    assert_equal Encoding::UTF_8, preview.encoding
    assert preview.valid_encoding?
    assert_includes preview, 'binary'
    assert_includes preview, 'é'
  end

  def test_preview_closes_the_body
    closed = false
    body = ['a']
    body.define_singleton_method(:close) { closed = true }

    StreamingBody.preview(body)

    assert closed
  end
end
