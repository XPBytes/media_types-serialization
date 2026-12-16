# frozen_string_literal: true

require 'time'

module MediaTypes
  module Serialization
    # A Rack response body that runs a block with an io while the server reads the body, so the output is sent as it
    # is written instead of being built in memory first.
    #
    #   body = StreamingBody.new { |io| CSV(io) { |csv| rows.each { |row| csv << row } } }
    #
    # The block only starts when the server calls #each, and it runs in lockstep with the server: every chunk is
    # handed to the server before the block continues. When the client disconnects, the server raises from its write;
    # the body then stops the block (also through a +rescue+ inside it) and re-raises that error to the server.
    class StreamingBody
      # Bigger chunks mean fewer writes for the server; see https://github.com/WeTransfer/zip_tricks/issues/78
      DEFAULT_BUFFER_SIZE = 64 * 1024

      # How much of a streaming body the API viewer shows.
      PREVIEW_LIMIT = 64 * 1024

      # @param buffer_size [Integer] how many bytes to collect before handing them to the server. 0 hands over every
      #   write as it comes.
      # @param writer [Proc] the block that writes the output to the io it is given.
      def initialize(buffer_size: DEFAULT_BUFFER_SIZE, &writer)
        raise ArgumentError, 'StreamingBody needs a block that writes the output' if writer.nil?

        @buffer_size = Integer(buffer_size)
        @writer = writer
      end

      ##
      # Runs the block and yields the chunks it writes, in binary encoding.
      # Without a block it returns an Enumerator and runs nothing: Rails and Puma call #to_ary on the body, which
      # calls #each without a block, and that must not start the output.
      #
      def each(&block)
        return enum_for(:each) unless block

        abort_tag = ::Object.new
        io = Writer.new(@buffer_size, abort_tag, &block)

        catch(abort_tag) do
          @writer.call(io)

          # Only flush what is left after a normal finish: after an error the response is cut short anyway.
          io.flush
        end

        raise io.failure if io.failure

        self
      end

      ##
      # Streams another body (such as an Enumerator) through a StreamingBody, so it stops when the client disconnects
      # in the same way. Its parts are handed over as they come: they keep their own size.
      #
      def self.wrap(body)
        return body if body.is_a?(StreamingBody)

        new(buffer_size: 0) { |io| body.each { |part| io << part } }
      end

      ##
      # The start of a body that responds to #each, as valid UTF-8 text, to show in place of the body. Stops reading
      # (and so generating) the body once +limit+ bytes have been read.
      #
      def self.preview(body, limit: PREVIEW_LIMIT)
        text = ::String.new(encoding: Encoding::BINARY)
        truncated = false

        begin
          body.each do |part|
            text << part.to_s.b

            if text.bytesize > limit
              truncated = true
              break
            end
          end
        ensure
          body.close if body.respond_to?(:close)
        end

        text = text.byteslice(0, limit) if truncated
        text = text.force_encoding(Encoding::UTF_8).scrub
        text << "\n… (streaming body, truncated after #{limit / 1024} KiB)" if truncated
        text
      end

      # The io the block writes to. Collects small writes into chunks of about +buffer_size+ bytes.
      class Writer
        def initialize(buffer_size, abort_tag, &emit)
          @buffer_size = buffer_size
          @abort_tag = abort_tag
          @emit = emit
          @buffer = nil
          @started = false
          @failure = nil
        end

        # The error the server raised when it was handed a chunk (such as a client that disconnected), if any.
        attr_reader :failure

        def <<(string)
          append(string)
          self
        end

        def write(*strings)
          strings.sum do |string|
            string = string.to_s
            append(string)
            string.bytesize
          end
        end

        def print(*strings)
          strings.each { |string| append(string.to_s) }
          nil
        end

        def flush
          return self if @buffer.nil? || @buffer.empty?

          # Hand over the filled buffer and start a new one, instead of clearing and reusing it. String#clear frees
          # the memory anyway, and a reused String would turn into an empty one for anyone who keeps a chunk.
          chunk = @buffer
          @buffer = nil
          emit(chunk)
          self
        end

        private

        def append(string)
          # An empty chunk would end a chunked response.
          return if string.nil? || string.empty?

          # The first write goes out at once, so the response starts without waiting for a full buffer.
          if !@started || string.bytesize >= @buffer_size
            @started = true
            flush
            emit(string.b)
            return
          end

          flush if @buffer && @buffer.bytesize + string.bytesize > @buffer_size

          @buffer ||= ::String.new(capacity: @buffer_size, encoding: Encoding::BINARY)
          @buffer << string.b

          flush if @buffer.bytesize >= @buffer_size
        end

        # Hands a chunk to the server. When that raises (the client disconnected), the block is stopped with throw:
        # a rescue in the block cannot catch a throw, so it cannot keep generating output nobody receives.
        def emit(chunk)
          throw @abort_tag if @failure

          begin
            @emit.call(chunk)
          rescue Exception => e # rubocop:disable Lint/RescueException
            @failure = e
            throw @abort_tag
          end
        end
      end
      private_constant :Writer
    end
  end
end
