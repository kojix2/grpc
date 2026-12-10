require "./http2_connection"
require "./flow_controlled_buffer"
require "./grpc_status_interpreter"
require "./interface"
require "./stream_state"
require "./send_budget"
require "../endpoint"

module GRPC
  module Transport
    # PendingStream holds state for an in-flight client server-streaming RPC.
    class PendingStream
      property deadline : Time::Instant? = nil
      property messages : ::Channel(Bytes?)
      property send_buf : SendBuffer?          # GC anchor for request body (batch bidi)
      property live_send_buf : LiveSendBuffer? # GC anchor for live bidi
      property send_resume_proc : (-> Nil)?    # wakes up deferred DATA for live bidi
      property cancel_proc : (-> Nil)?
      property? outbound_compression : Bool
      @status_override : Status?
      @header_state : StreamHeaderState
      @terminal_state : StreamTerminalState
      @final_status : Status? = nil
      @completion_mutex = Mutex.new
      getter inbound : FlowControlledBuffer

      def initialize(limits : ReceiveLimits = ReceiveLimits.new)
        @inbound = FlowControlledBuffer.new(limits: limits)
        @messages = @inbound.messages
        @send_buf = nil
        @live_send_buf = nil
        @send_resume_proc = nil
        @cancel_proc = nil
        @status_override = nil
        @header_state = StreamHeaderState.new
        @terminal_state = StreamTerminalState.new
        @outbound_compression = false
      end

      def headers : Metadata
        @header_state.headers
      end

      def trailers : Metadata
        @header_state.trailers
      end

      def begin_header_block : Nil
        @header_state.begin_header_block
      end

      def add_header(key : String, value : String) : Nil
        @header_state.add_header(key, value)
        if key.downcase == "grpc-encoding"
          Codec.validate_encoding!(value)
          @inbound.deframer.encoding = value
        end
      rescue ex : ArgumentError
        fail_stream(Status.internal(ex.message || "invalid response metadata"))
      rescue ex : StatusError
        fail_stream(ex.status)
      end

      def receive_data(chunk : Bytes) : Int32
        return 0 if @terminal_state.finished? || @terminal_state.cancelled?
        @inbound.append(chunk)
      rescue ex : StatusError
        fail_stream(ex.status)
        0
      end

      private def fail_stream(status : Status) : Nil
        return if @terminal_state.finished? || @terminal_state.cancelled?
        self.transport_error = status
        finish
        # Header/DATA callbacks hold the connection mutex. Reset only the
        # offending RPC after returning, without leaking a malformed stream.
        spawn { @cancel_proc.try &.call }
      end

      def finish : Nil
        @completion_mutex.synchronize do
          return unless @terminal_state.mark_finished
          if @inbound.deframer.remainder_size > 0 && @status_override.nil?
            @status_override = Status.internal("incomplete gRPC response frame")
          end
          # Publish the terminal status before waking a blocked sender.
          @final_status = grpc_status
          @live_send_buf.try &.abort
        end
        @inbound.finish
      end

      def final_status : Status?
        @completion_mutex.synchronize { @final_status }
      end

      def transport_error=(status : Status) : Nil
        @completion_mutex.synchronize do
          return if @terminal_state.finished?
          @status_override ||= status
        end
      end

      # send_outgoing enqueues a pre-framed gRPC message for live bidi streaming
      # and signals nghttp2 to resume data transmission.
      def send_outgoing(framed_bytes : Bytes) : Nil
        begin
          @live_send_buf.try &.push(framed_bytes)
        rescue SendClosedError
          raise SendClosedError.new(final_status)
        end
        @send_resume_proc.try &.call
      end

      # close_send signals the end of the client request stream for live bidi.
      def close_send : Nil
        @live_send_buf.try &.close
        @send_resume_proc.try &.call
      end

      # cancel sends an HTTP/2 RST_STREAM with error code CANCEL and closes the
      # message channel so waiting iterators unblock.
      def cancel : Nil
        @completion_mutex.synchronize do
          return unless @terminal_state.mark_cancelled
          unless @terminal_state.finished?
            @status_override ||= Status.cancelled("call cancelled")
            @terminal_state.mark_finished
            @final_status = grpc_status
          end
          @live_send_buf.try &.abort
        end
        @cancel_proc.try &.call
        @inbound.close
      end

      def cancelled? : Bool
        @terminal_state.cancelled?
      end

      def validate_single_response(count : Int32) : Nil
        @completion_mutex.synchronize do
          if count != 1 && grpc_status.ok?
            @status_override = Status.internal("client-streaming RPC must receive exactly one response message")
            @final_status = grpc_status
          end
        end
      end

      def grpc_headers : Metadata
        GrpcStatusInterpreter.application_headers(@header_state.headers)
      end

      # grpc_trailers returns the raw trailer hash received from the server.
      def grpc_trailers : Metadata
        GrpcStatusInterpreter.application_trailers(@header_state.trailers)
      end

      def grpc_status : Status
        GrpcStatusInterpreter.grpc_status(@header_state.headers, @header_state.trailers, @status_override || @inbound.error_status)
      end
    end

    # PendingCall holds state for an in-flight client RPC.
    class PendingCall
      property deadline : Time::Instant? = nil
      property response_body : IO::Memory
      property done : ::Channel(Nil)
      property send_buf : SendBuffer? # GC anchor
      property cancel_proc : (-> Nil)?
      @status_override : Status?
      @header_state : StreamHeaderState
      @terminal_state : StreamTerminalState
      @reset_started = Atomic(Bool).new(false)

      def initialize(limits : ReceiveLimits = ReceiveLimits.new)
        @message_buffer = UnaryMessageBuffer.new(limits)
        @response_body = @message_buffer.io
        @cancel_proc = nil
        @done = ::Channel(Nil).new(1)
        @send_buf = nil
        @status_override = nil
        @header_state = StreamHeaderState.new
        @terminal_state = StreamTerminalState.new
      end

      def response_headers : Metadata
        @header_state.headers
      end

      def receive_data(chunk : Bytes) : Int32
        return 0 if @terminal_state.finished?
        @message_buffer.append(chunk)
        chunk.size
      rescue ex : StatusError
        self.transport_error = ex.status
        complete
        spawn cancel
        0
      end

      def cancel : Nil
        return unless @reset_started.compare_and_set(false, true)[1]
        @cancel_proc.try &.call
      end

      def trailers : Metadata
        @header_state.trailers
      end

      def begin_header_block : Nil
        @header_state.begin_header_block
      end

      def add_header(key : String, value : String) : Nil
        @header_state.add_header(key, value)
      rescue ex : ArgumentError
        self.transport_error = Status.internal(ex.message || "invalid response metadata")
      end

      def wait : Nil
        @done.receive
      end

      def complete : Nil
        return unless @terminal_state.mark_finished
        @done.send(nil) rescue nil
      end

      def transport_error=(status : Status) : Nil
        return if @terminal_state.finished?
        @status_override ||= status
      end

      def grpc_status : Status
        GrpcStatusInterpreter.grpc_status(@header_state.headers, @header_state.trailers, @status_override)
      end

      def response_bytes : Bytes
        @response_body.to_slice
      end

      def grpc_headers : Metadata
        GrpcStatusInterpreter.application_headers(@header_state.headers)
      end

      def grpc_trailers : Metadata
        GrpcStatusInterpreter.application_trailers(@header_state.trailers)
      end
    end

    # LiveSendBuffer is an on-demand queue for full-duplex bidi streaming.
    # DATA_READ_CB_LIVE returns NGHTTP2_ERR_DEFERRED when the queue is empty,
    # and the caller must call session_resume_data after pushing new data.
    #
    # When *capacity* > 0 the buffer is bounded: push blocks the calling fiber
    # until a slot is available, providing backpressure to the sender.
    # capacity == 0 (default) means unbounded.
    #
    # Lock ordering: callers must NOT hold @lsb_mutex while acquiring the
    # connection @mutex.  read_into is called from inside the connection @mutex,
    # so it acquires @lsb_mutex as an inner lock — which is safe because push/close
    # always release @lsb_mutex before the caller acquires the connection @mutex
    # (via send_resume_proc).
    class LiveSendBuffer
      @deque : Deque(Bytes)
      @current : IO::Memory?
      @closed : Bool
      @deferred : Bool
      @resume_requested : Bool
      @lsb_mutex : Mutex
      @stream_budget : SendBudget
      @connection_budget : SendBudget
      @close_signal : ::Channel(Nil)
      @context : ClientContext?
      @limits : SendLimits
      # Counting semaphore for bounded mode.  Pre-filled with *capacity* permits;
      # push consumes one permit (blocks when 0), read_into returns one on shift.
      @permits : ::Channel(Bool)?

      def initialize(capacity : Int32 = 0, @limits : SendLimits = SendLimits.new,
                     connection_budget : SendBudget? = nil, @context : ClientContext? = nil)
        @deque = Deque(Bytes).new
        @current = nil
        @closed = false
        @deferred = false
        @resume_requested = false
        @lsb_mutex = Mutex.new
        @stream_budget = SendBudget.new(@limits.max_buffered_bytes.to_i64)
        @connection_budget = connection_budget || SendBudget.new(@limits.max_connection_buffered_bytes)
        @close_signal = ::Channel(Nil).new
        if capacity > 0
          permits = ::Channel(Bool).new(capacity)
          capacity.times { permits.send(true) }
          @permits = permits
        else
          @permits = nil
        end
      end

      def push(bytes : Bytes) : Nil
        validate_message_size!(bytes.size - 5) if bytes.size >= 5
        @stream_budget.acquire(bytes.size, @close_signal, @context)
        connection_reserved = false
        accepted = false
        begin
          @connection_budget.acquire(bytes.size, @close_signal, @context)
          connection_reserved = true
          @lsb_mutex.synchronize do
            raise SendClosedError.new if @closed
          end
          if permits = @permits
            unless permits.receive?
              raise SendClosedError.new
            end
          end
          @lsb_mutex.synchronize do
            raise SendClosedError.new if @closed
            @deque.push(bytes)
            @resume_requested = true
            accepted = true
          end
        ensure
          unless accepted
            @stream_budget.release(bytes.size)
            @connection_budget.release(bytes.size) if connection_reserved
          end
        end
      end

      def validate_message_size!(size : Int32) : Nil
        if size > @limits.max_message_size
          raise StatusError.new(StatusCode::RESOURCE_EXHAUSTED, "message exceeds send limit: #{size} > #{@limits.max_message_size}")
        end
      end

      def close : Nil
        permits = nil.as(::Channel(Bool)?)
        @lsb_mutex.synchronize do
          return if @closed
          @closed = true
          @resume_requested = true
          permits = @permits
          @close_signal.close
        end
        permits.try &.close
      end

      def closed? : Bool
        @lsb_mutex.synchronize { @closed }
      end

      # Terminal responses discard unsent data; close_send still drains it.
      def abort : Nil
        close
        @lsb_mutex.synchronize do
          retained = @deque.sum(0_i64) { |bytes| bytes.size.to_i64 }
          retained += @current.try(&.size) || 0
          @deque.clear
          @current = nil
          release_bytes(retained.to_i32)
        end
      end

      def take_resume_request : Bool
        @lsb_mutex.synchronize do
          should_resume = @resume_requested && @deferred
          @resume_requested = false if should_resume
          should_resume
        end
      end

      # read_into fills *buf* with up to *length* bytes from the queue.
      # Returns the number of bytes written, sets DATA_FLAG_EOF when done,
      # or returns NGHTTP2_ERR_DEFERRED when no data is available yet.
      # Called from DATA_READ_CB_LIVE while the connection @mutex is held.
      def read_into(buf : UInt8*, length : LibC::SizeT,
                    data_flags : UInt32*) : LibNghttp2::SSizeT
        @lsb_mutex.synchronize do
          advance_current_if_exhausted
          if @current.nil?
            if early = load_next_chunk(data_flags)
              next early
            end
          end
          if cur = @current
            copy_from_current(cur, buf, length, data_flags)
          else
            @deferred = true
            LibNghttp2::ERR_DEFERRED.to_i64
          end
        end
      end

      # Returns nil when the next chunk was loaded into @current (caller should copy).
      # Returns an early-exit value (0 for EOF, ERR_DEFERRED) when no data is available.
      private def load_next_chunk(data_flags : UInt32*) : LibNghttp2::SSizeT?
        if @deque.empty?
          if @closed
            @deferred = false
            data_flags.value |= LibNghttp2::DATA_FLAG_EOF
            return 0_i64
          end
          @deferred = true
          return LibNghttp2::ERR_DEFERRED.to_i64
        end
        @deferred = false
        @current = IO::Memory.new(@deque.shift)
        # Return one permit now that a slot has been freed.
        @permits.try { |permits_ch| permits_ch.send(true) rescue nil }
        nil
      end

      private def advance_current_if_exhausted : Nil
        if (cur = @current) && cur.pos == cur.size
          @current = nil
          release_bytes(cur.size.to_i32)
        end
      end

      private def copy_from_current(cur : IO::Memory, buf : UInt8*, length : LibC::SizeT,
                                    data_flags : UInt32*) : LibNghttp2::SSizeT
        to_copy = Math.min(length.to_i, (cur.size - cur.pos).to_i).to_i
        # nghttp2 data callbacks must not return 0 unless signaling EOF.
        # Returning 0 with no EOF can trigger PROTOCOL_ERROR on the peer.
        return LibNghttp2::ERR_DEFERRED.to_i64 if to_copy == 0
        buf.copy_from(cur.to_slice.to_unsafe + cur.pos, to_copy)
        cur.pos += to_copy
        if cur.pos == cur.size
          data_flags.value |= LibNghttp2::DATA_FLAG_EOF if @deque.empty? && @closed
          @current = nil
          release_bytes(cur.size.to_i32)
        end
        to_copy.to_i64
      end

      private def release_bytes(bytes : Int32) : Nil
        @stream_budget.release(bytes)
        @connection_budget.release(bytes)
      end
    end

    # Http2ClientConnection manages one HTTP/2 connection from a gRPC client.
    class Http2ClientConnection < Http2Connection
      include ClientTransport
      DEFAULT_CONNECT_TIMEOUT = 10.seconds
      DATA_READ_CB            = LibNghttp2::DataSourceReadCallback.new do |_session, _stream_id, buf, length, data_flags, source, _user_data|
        sb = Box(SendBuffer).unbox(source.value.ptr)
        to_copy = Math.min(length.to_i, sb.remaining).to_i
        if to_copy == 0
          data_flags.value |= LibNghttp2::DATA_FLAG_EOF
          next 0_i64
        end
        buf.copy_from(sb.data.to_unsafe + sb.offset, to_copy)
        sb.offset += to_copy
        data_flags.value |= LibNghttp2::DATA_FLAG_EOF if sb.remaining == 0
        to_copy.to_i64
      rescue
        LibNghttp2::ERR_CALLBACK_FAILURE.to_i64
      end

      DATA_READ_CB_LIVE = LibNghttp2::DataSourceReadCallback.new do |_session, stream_id, buf, length, data_flags, _source, user_data|
        conn = Box(Http2ClientConnection).unbox(user_data)
        conn.read_live_send_data(stream_id, buf, length, data_flags)
      rescue
        LibNghttp2::ERR_CALLBACK_FAILURE.to_i64
      end

      # stream_id => PendingCall (unary)
      @pending : Hash(Int32, PendingCall)
      # stream_id => PendingStream (server-streaming)
      @pending_streams : Hash(Int32, PendingStream)
      # stream_id => Void* (GC anchor for stream user data)
      @stream_boxes : Hash(Int32, Void*)
      # stream_id => Void* (GC anchor for nghttp2 DataSource.ptr boxes)
      @data_source_boxes : Hash(Int32, Void*)
      @deadline_watch_stops : Hash(Int32, ::Channel(Nil))
      # GC anchor for the TLS context and socket (prevents premature collection)
      @tls_context_anchor : OpenSSL::SSL::Context::Client?
      @tls_socket_anchor : OpenSSL::SSL::Socket::Client?
      @use_tls : Bool
      @endpoint_config : EndpointConfig
      @send_budget : SendBudget
      @keepalive_stop : ::Channel(Nil)
      @keepalive_ack : ::Channel(Nil)
      @pending_ping : Bytes?
      @ping_sequence : UInt64
      @target_authority : String
      @draining = false

      private def connect_tcp(host : String, port : Int32, timeout : Time::Span) : TCPSocket
        {% if flag?(:win32) %}
          if host.downcase == "localhost"
            # Windows can wait for the entire connect timeout on a refused
            # IPv6 loopback connection. Give IPv4 and IPv6 separate attempts
            # within the same budget and keep localhost as the TLS identity.
            deadline = Time.instant + timeout
            begin
              return TCPSocket.new("127.0.0.1", port, connect_timeout: Math.min(timeout / 2, 100.milliseconds))
            rescue IO::Error
              remaining = deadline - Time.instant
              raise ConnectionError.new("loopback connection timed out") if remaining <= Time::Span.zero
              return TCPSocket.new("::1", port, connect_timeout: remaining)
            end
          end
        {% end %}
        TCPSocket.new(host, port, dns_timeout: timeout, connect_timeout: timeout)
      end

      def accepting_new_calls? : Bool
        !closed? && !@draining
      end

      def initialize(host : String, port : Int32, use_tls : Bool = false,
                     tls_context : OpenSSL::SSL::Context::Client? = nil,
                     endpoint_config : EndpointConfig = EndpointConfig.new)
        connect_timeout = endpoint_config.connect_timeout || DEFAULT_CONNECT_TIMEOUT
        started = Time.instant
        socket_host = Endpoint.socket_host(host)
        tcp = connect_tcp(socket_host, port, connect_timeout)
        tcp.tcp_nodelay = true
        apply_keepalive_options(tcp, endpoint_config)
        peer = tcp.remote_address.to_s rescue "#{host}:#{port}"

        @tls_context_anchor = nil
        @tls_socket_anchor = nil
        @use_tls = use_tls
        @endpoint_config = endpoint_config
        @send_budget = SendBudget.new(endpoint_config.send_limits.max_connection_buffered_bytes)
        @keepalive_stop = ::Channel(Nil).new
        @keepalive_ack = ::Channel(Nil).new(1)
        @pending_ping = nil
        @ping_sequence = 0_u64
        @target_authority = Endpoint.authority(host, port)

        io : IO
        if use_tls
          begin
            remaining = connect_timeout - (Time.instant - started)
            raise ConnectionError.new("connection timed out before TLS handshake") if remaining <= Time::Span.zero
            tcp.read_timeout = remaining
            tcp.write_timeout = remaining
            ctx = tls_context || OpenSSL::SSL::Context::Client.new
            ctx.alpn_protocol = "h2"
            handshake_stop = ::Channel(Nil).new
            handshake_mutex = Mutex.new
            handshake_finished = false
            handshake_expired = false
            spawn do
              select
              when handshake_stop.receive?
              when timeout(remaining)
                handshake_mutex.synchronize do
                  unless handshake_finished
                    handshake_expired = true
                    tcp.close rescue nil
                  end
                end
              end
            end
            begin
              ssl_socket = OpenSSL::SSL::Socket::Client.new(tcp, ctx, sync_close: true, hostname: socket_host)
              handshake_mutex.synchronize do
                raise ConnectionError.new("TLS handshake timed out") if handshake_expired
                handshake_finished = true
              end
            ensure
              handshake_mutex.synchronize { handshake_finished = true }
              handshake_stop.close
            end
            unless ssl_socket.alpn_protocol == "h2"
              ssl_socket.close
              raise ConnectionError.new("TLS peer did not negotiate h2 ALPN")
            end
            @tls_context_anchor = ctx
            @tls_socket_anchor = ssl_socket
            io = ssl_socket
          rescue ex
            tcp.close rescue nil
            raise ex
          ensure
            tcp.read_timeout = nil
            tcp.write_timeout = nil
          end
        else
          io = tcp
        end

        super(io, peer)
        @pending = {} of Int32 => PendingCall
        @pending_streams = {} of Int32 => PendingStream
        @stream_boxes = {} of Int32 => Void*
        @data_source_boxes = {} of Int32 => Void*
        @deadline_watch_stops = {} of Int32 => ::Channel(Nil)

        # nghttp2 client session automatically prepends the HTTP/2 connection preface
        # to the first session_mem_send output, so we must NOT write it manually.
        setup_session(server_side: false)

        # Start recv loop in background fiber
        spawn run_recv_loop
        if keepalive = endpoint_config.keepalive
          spawn run_keepalive(keepalive)
        end
      end

      private def run_keepalive(config : KeepaliveParams) : Nil
        loop do
          select
          when @keepalive_stop.receive?
            break
          when timeout(config.interval)
          end
          sent = @mutex.synchronize do
            break if @closed || @session.null?
            next false if !config.permit_without_calls? && @pending.empty? && @pending_streams.empty?
            @ping_sequence &+= 1_u64
            token_io = IO::Memory.new
            token_io.write_bytes(@ping_sequence, IO::ByteFormat::BigEndian)
            @pending_ping = token_io.to_slice.dup
            check LibNghttp2.submit_ping(@session, LibNghttp2::FLAG_NONE, @pending_ping.not_nil!.to_unsafe)
            flush_send
            true
          end
          next unless sent
          acknowledged = select
          when @keepalive_stop.receive?
            break
          when @keepalive_ack.receive
            true
          when timeout(config.timeout)
            false
          end
          unless acknowledged
            close
            break
          end
        end
      rescue
        close
      end

      private def apply_keepalive_options(tcp : TCPSocket, endpoint_config : EndpointConfig) : Nil
        # Enable TCP keepalive when any keepalive-related option is set.
        has_keepalive = !endpoint_config.tcp_keepalive.nil? || !endpoint_config.keepalive.nil?
        return unless has_keepalive

        tcp.keepalive = true
        if idle = endpoint_config.tcp_keepalive
          if tcp.responds_to?(:tcp_keepalive_idle=)
            seconds = idle.total_seconds.ceil.clamp(1.0, 32_767.0).to_i
            tcp.tcp_keepalive_idle = seconds
          end
        end
      rescue
        # Keepalive tuning is best-effort and platform-dependent.
      end

      # unary_call sends one gRPC request and blocks until the response arrives.
      def unary_call(service : String, method : String, request_body : Bytes,
                     metadata : Metadata = Metadata.new) : ResponseEnvelope
        submit_unary_request(service, method,
          Codec.encode(request_body, compress: request_compression?(metadata)), metadata)
      end

      def unary_call(service : String, method : String, request_body : Bytes,
                     ctx : ClientContext) : ResponseEnvelope
        metadata = ctx.effective_metadata
        submit_unary_request(service, method,
          Codec.encode(request_body, compress: request_compression?(metadata)), metadata, ctx)
      end

      # open_server_stream sends one gRPC request and returns a RawServerStream that
      # delivers server-pushed messages as they arrive.
      def open_server_stream(service : String, method : String, request_bytes : Bytes,
                             metadata : Metadata = Metadata.new) : RawServerStream
        pending_to_raw_stream(submit_streaming_request(service, method,
          Codec.encode(request_bytes, compress: request_compression?(metadata)), metadata))
      end

      def open_server_stream(service : String, method : String, request_bytes : Bytes,
                             ctx : ClientContext) : RawServerStream
        metadata = ctx.effective_metadata
        pending_to_raw_stream(submit_streaming_request(service, method,
          Codec.encode(request_bytes, compress: request_compression?(metadata)), metadata, ctx))
      end

      # open_bidi_stream_live opens a true full-duplex bidi stream.
      # Returns a RawBidiCall whose send_raw / close_send / each methods let the
      # caller interleave sends and receives freely.
      # *send_queue_size* limits how many outgoing frames may be buffered before
      # send_raw blocks the calling fiber (0 = unbounded).
      def open_bidi_stream_live(service : String, method : String,
                                metadata : Metadata = Metadata.new,
                                send_queue_size : Int32 = 0) : RawBidiCall
        pending_to_raw_bidi_call(submit_bidi_stream_live(service, method, metadata, send_queue_size))
      end

      def open_bidi_stream_live(service : String, method : String,
                                ctx : ClientContext, send_queue_size : Int32) : RawBidiCall
        pending_to_raw_bidi_call(submit_bidi_stream_live(service, method, ctx.effective_metadata, send_queue_size, ctx))
      end

      # open_client_stream_live opens a live client-streaming RPC.
      # Returns a RawClientCall whose send_raw / close_and_recv methods let the
      # caller send messages incrementally; the server's single response arrives
      # after close_and_recv returns.
      # *send_queue_size* limits how many outgoing frames may be buffered before
      # send_raw blocks the calling fiber (0 = unbounded).
      def open_client_stream_live(service : String, method : String,
                                  metadata : Metadata = Metadata.new,
                                  send_queue_size : Int32 = 0) : RawClientCall
        pending_to_raw_client_call(submit_bidi_stream_live(service, method, metadata, send_queue_size))
      end

      def open_client_stream_live(service : String, method : String,
                                  ctx : ClientContext, send_queue_size : Int32) : RawClientCall
        pending_to_raw_client_call(submit_bidi_stream_live(service, method, ctx.effective_metadata, send_queue_size, ctx))
      end

      # ---- Private submission helpers ----
      private def pending_to_raw_stream(ps : PendingStream) : RawServerStream
        RawServerStream.build(
          ps.messages,
          headers_proc: stream_headers_proc(ps),
          status_proc: stream_status_proc(ps),
          trailers_proc: stream_trailers_proc(ps),
          cancel_proc: stream_cancel_proc(ps)
        )
      end

      private def pending_to_raw_client_call(ps : PendingStream) : RawClientCall
        RawClientCall.new(
          ->(b : Bytes) { encode_live_message(ps, b) },
          -> {
            ps.close_send
            # Drain the channel until it is closed (nil sentinel).
            # Client-streaming servers send exactly one response message, but we
            # must consume through the sentinel so the channel is fully drained.
            result = Bytes.empty
            count = 0
            loop do
              msg = ps.messages.receive?
              break if msg.nil?
              count += 1
              result = msg
            end
            ps.validate_single_response(count)
            result
          },
          stream_headers_proc(ps),
          stream_status_proc(ps),
          stream_trailers_proc(ps),
          stream_cancel_proc(ps)
        )
      end

      private def pending_to_raw_bidi_call(ps : PendingStream) : RawBidiCall
        RawBidiCall.new(
          ->(b : Bytes) { encode_live_message(ps, b) },
          stream_close_proc(ps),
          ps.messages,
          stream_headers_proc(ps),
          stream_status_proc(ps),
          stream_trailers_proc(ps),
          stream_cancel_proc(ps),
          final_status_proc: -> { ps.final_status }
        )
      end

      private def stream_headers_proc(ps : PendingStream) : -> Metadata
        -> { ps.grpc_headers }
      end

      private def encode_live_message(ps : PendingStream, bytes : Bytes) : Nil
        ps.live_send_buf.try &.validate_message_size!(bytes.size)
        ps.send_outgoing(Codec.encode(bytes, compress: ps.outbound_compression?))
      end

      private def stream_status_proc(ps : PendingStream) : -> Status
        -> { ps.grpc_status }
      end

      private def stream_trailers_proc(ps : PendingStream) : -> Metadata
        -> { ps.grpc_trailers }
      end

      private def stream_cancel_proc(ps : PendingStream) : -> Nil
        -> { ps.cancel }
      end

      private def stream_close_proc(ps : PendingStream) : -> Nil
        -> { ps.close_send }
      end

      # Submits an HTTP/2 request with *framed_body* and blocks until the single
      # unary response arrives.  Shared by unary_call and client_stream_call.
      private def submit_unary_request(service : String, method : String,
                                       framed_body : Bytes,
                                       metadata : Metadata, ctx : ClientContext? = nil) : ResponseEnvelope
        call = PendingCall.new(@endpoint_config.receive_limits)

        @mutex.synchronize do
          ctx.try &.check_active!
          metadata = ctx.effective_metadata if ctx
          ensure_accepting_calls!
          sb = SendBuffer.new(framed_body)
          call.send_buf = sb

          nva_list = build_request_headers(service, method, metadata)
          nva = nva_list.to_unsafe
          nvlen = nva_list.size

          src = LibNghttp2::DataSource.new
          boxed_src = Box.box(sb)
          src.ptr = boxed_src
          dp = LibNghttp2::DataProvider.new(source: src, read_callback: DATA_READ_CB)

          boxed_call = Box.box(call)
          stream_id = LibNghttp2.submit_request(@session, nil, nva, nvlen, pointerof(dp), boxed_call)
          raise ConnectionError.new("submit_request failed: #{stream_id}") if stream_id < 0

          @pending[stream_id] = call
          @stream_boxes[stream_id] = boxed_call
          @data_source_boxes[stream_id] = boxed_src
          call.cancel_proc = build_cancel_proc(stream_id)
          start_deadline_watcher(stream_id, metadata, call, ctx)
          flush_send
        end

        call.wait
        status = call.grpc_status
        # A server may reject the request before its outbound body is complete.
        # Release that half-open request without replacing the received status.
        call.cancel unless status.ok?
        return ResponseEnvelope.new(
          CallInfo.new("/#{service}/#{method}", RPCKind::Unary),
          Bytes.empty,
          status,
          call.grpc_headers,
          call.grpc_trailers
        ) unless status.ok?
        begin
          body, consumed = Codec.decode(call.response_bytes,
            call.response_headers.get("grpc-encoding"), validate_encoding: true,
            limits: @endpoint_config.receive_limits)
          if consumed != call.response_bytes.size
            raise StatusError.new(StatusCode::INTERNAL, "unary response must contain exactly one complete gRPC frame")
          end
          ResponseEnvelope.new(
            CallInfo.new("/#{service}/#{method}", RPCKind::Unary),
            body,
            status,
            call.grpc_headers,
            call.grpc_trailers
          )
        rescue ex : StatusError
          ResponseEnvelope.new(
            CallInfo.new("/#{service}/#{method}", RPCKind::Unary),
            Bytes.empty,
            Status.new(ex.code, "failed to decode unary response: #{ex.message}"),
            call.grpc_headers,
            call.grpc_trailers
          )
        rescue
          ResponseEnvelope.new(
            CallInfo.new("/#{service}/#{method}", RPCKind::Unary),
            Bytes.empty,
            Status.internal("failed to decode unary response"),
            call.grpc_headers,
            call.grpc_trailers
          )
        end
      end

      # Submits an HTTP/2 request with *framed_body* and returns a PendingStream for
      # the server-streamed response.  Shared by open_server_stream and open_bidi_stream.
      private def submit_streaming_request(service : String, method : String,
                                           framed_body : Bytes,
                                           metadata : Metadata, ctx : ClientContext? = nil) : PendingStream
        ps = PendingStream.new(@endpoint_config.receive_limits)

        @mutex.synchronize do
          ctx.try &.check_active!
          metadata = ctx.effective_metadata if ctx
          ensure_accepting_calls!
          sb = SendBuffer.new(framed_body)
          ps.send_buf = sb

          nva_list = build_request_headers(service, method, metadata)
          nva = nva_list.to_unsafe
          nvlen = nva_list.size

          src = LibNghttp2::DataSource.new
          boxed_src = Box.box(sb)
          src.ptr = boxed_src
          dp = LibNghttp2::DataProvider.new(source: src, read_callback: DATA_READ_CB)

          boxed_ps = Box.box(ps)
          stream_id = LibNghttp2.submit_request(@session, nil, nva, nvlen, pointerof(dp), boxed_ps)
          raise ConnectionError.new("submit_request failed: #{stream_id}") if stream_id < 0

          ps.inbound.consumed = ->(bytes : Int32) { consume_stream_bytes(stream_id, bytes) }
          @pending_streams[stream_id] = ps
          @stream_boxes[stream_id] = boxed_ps
          @data_source_boxes[stream_id] = boxed_src
          start_deadline_watcher(stream_id, metadata, ps, ctx)

          # Wire up the cancel proc so PendingStream.cancel can send RST_STREAM.
          ps.cancel_proc = -> {
            @mutex.synchronize do
              next if @closed || @session.null?
              rc = LibNghttp2.submit_rst_stream(@session, LibNghttp2::FLAG_NONE, stream_id,
                LibNghttp2::NGHTTP2_CANCEL)
              next if rc == LibNghttp2::ERR_INVALID_ARGUMENT
              raise ConnectionError.new("submit_rst_stream failed: #{String.new(LibNghttp2.strerror(rc))} (#{rc})") if rc < 0
              flush_send rescue nil
            end
          }

          flush_send
        end

        ps
      end

      # Submits an HTTP/2 request for a full-duplex bidi stream.
      # The DATA provider starts in DEFERRED state (no data yet); callers enqueue
      # messages via PendingStream#send_outgoing, which calls session_resume_data.
      private def submit_bidi_stream_live(service : String, method : String,
                                          metadata : Metadata,
                                          send_queue_size : Int32 = 0,
                                          ctx : ClientContext? = nil) : PendingStream
        ps = PendingStream.new(@endpoint_config.receive_limits)

        @mutex.synchronize do
          ctx.try &.check_active!
          metadata = ctx.effective_metadata if ctx
          ensure_accepting_calls!
          limits = ctx.try(&.send_limits) || @endpoint_config.send_limits
          lsb = LiveSendBuffer.new(send_queue_size, limits, @send_budget, ctx)
          ps.live_send_buf = lsb
          ps.outbound_compression = request_compression?(metadata)

          nva_list = build_request_headers(service, method, metadata)
          nva = nva_list.to_unsafe
          nvlen = nva_list.size

          src = LibNghttp2::DataSource.new
          src.ptr = Pointer(Void).null
          dp = LibNghttp2::DataProvider.new(source: src, read_callback: DATA_READ_CB_LIVE)

          boxed_ps = Box.box(ps)
          stream_id = LibNghttp2.submit_request(@session, nil, nva, nvlen, pointerof(dp), boxed_ps)
          raise ConnectionError.new("submit_request failed: #{stream_id}") if stream_id < 0

          ps.inbound.consumed = ->(bytes : Int32) { consume_stream_bytes(stream_id, bytes) }
          @pending_streams[stream_id] = ps
          @stream_boxes[stream_id] = boxed_ps
          start_deadline_watcher(stream_id, metadata, ps, ctx)

          ps.send_resume_proc = build_live_resume_proc(ps, stream_id)
          ps.cancel_proc = build_cancel_proc(stream_id)

          # Send HTTP/2 HEADERS frame immediately; DATA will follow on-demand.
          flush_send
        end

        ps
      end

      private def build_live_resume_proc(ps : PendingStream, stream_id : Int32) : Proc(Nil)
        -> {
          @mutex.synchronize do
            next if @closed || @session.null?
            resume_live_stream_if_requested(ps, stream_id)
            flush_send
          end
        }
      end

      private def resume_live_stream_if_requested(ps : PendingStream, stream_id : Int32) : Nil
        ps.live_send_buf.try do |live_send_buf|
          return unless live_send_buf.take_resume_request

          rc = LibNghttp2.session_resume_data(@session, stream_id)
          if rc < 0 && rc != LibNghttp2::ERR_INVALID_ARGUMENT
            raise ConnectionError.new("session_resume_data failed: #{String.new(LibNghttp2.strerror(rc))} (#{rc})")
          end
        end
      end

      private def build_cancel_proc(stream_id : Int32) : Proc(Nil)
        -> {
          @mutex.synchronize do
            next if @closed || @session.null?
            rc = LibNghttp2.submit_rst_stream(@session, LibNghttp2::FLAG_NONE, stream_id,
              LibNghttp2::NGHTTP2_CANCEL)
            next if rc == LibNghttp2::ERR_INVALID_ARGUMENT
            raise ConnectionError.new("submit_rst_stream failed: #{String.new(LibNghttp2.strerror(rc))} (#{rc})") if rc < 0
            flush_send rescue nil
          end
        }
      end

      private def build_request_headers(service : String, method : String,
                                        metadata : Metadata) : Array(LibNghttp2::Nv)
        nva_list = [
          make_nv(":method", "POST"),
          make_nv(":scheme", @use_tls ? "https" : "http"),
          make_nv(":path", "/#{service}/#{method}"),
          make_nv(":authority", @target_authority),
          make_nv("content-type", "application/grpc"),
          make_nv("te", "trailers"),
          make_nv("user-agent", "grpc-crystal/#{GRPC::VERSION}"),
          make_nv("grpc-accept-encoding", "gzip"),
        ] of LibNghttp2::Nv
        metadata.each_wire { |k, v| nva_list << make_nv(k, v) }
        nva_list
      end

      private def request_compression?(metadata : Metadata) : Bool
        case encoding = metadata.get("grpc-encoding")
        when nil, "identity" then false
        when "gzip"          then true
        else
          raise StatusError.new(StatusCode::UNIMPLEMENTED,
            "unsupported grpc-encoding: #{encoding}")
        end
      end

      # ---- Callbacks ----

      private def ensure_accepting_calls! : Nil
        unless accepting_new_calls?
          raise StatusError.new(StatusCode::UNAVAILABLE, "connection is closed or draining")
        end
      end

      def on_begin_headers_cb(frame : Void*) : Nil
        return unless frame_type(frame) == LibNghttp2::FRAME_HEADERS
        stream_id = frame_stream_id(frame)

        if call = @pending[stream_id]?
          call.begin_header_block
        elsif ps = @pending_streams[stream_id]?
          ps.begin_header_block
        end
      end

      def on_header_cb(frame : Void*, name : UInt8*, nlen : LibC::SizeT,
                       value : UInt8*, vlen : LibC::SizeT) : Nil
        stream_id = frame_stream_id(frame)
        key = String.new(name, nlen)
        val = String.new(value, vlen)

        if call = @pending[stream_id]?
          call.add_header(key, val)
        elsif ps = @pending_streams[stream_id]?
          ps.add_header(key, val)
        end
      end

      def on_data_chunk_cb(stream_id : Int32, data : UInt8*, len : LibC::SizeT) : Nil
        check LibNghttp2.session_consume_connection(@session, len)
        if call = @pending[stream_id]?
          consume_stream_bytes(stream_id, call.receive_data(Slice.new(data, len)), flush: false)
        elsif ps = @pending_streams[stream_id]?
          consume_stream_bytes(stream_id, ps.receive_data(Slice.new(data, len)), flush: false)
        end
      end

      def on_frame_recv_cb(frame : Void*) : Nil
        if frame_type(frame) == LibNghttp2::FRAME_PING && (frame_flags(frame) & LibNghttp2::FLAG_ACK) != 0
          ping = frame.as(LibNghttp2::Ping*).value
          if (expected = @pending_ping) && ping.opaque_data.to_slice == expected
            @pending_ping = nil
            select
            when @keepalive_ack.send(nil)
            else
            end
          end
          return
        end
        if frame_type(frame) == LibNghttp2::FRAME_GOAWAY
          @draining = true
          close_if_drained
          return
        end
        return unless frame_end_stream?(frame)
        return unless frame_type(frame).in?(LibNghttp2::FRAME_HEADERS, LibNghttp2::FRAME_DATA)
        stream_id = frame_stream_id(frame)
        stop_deadline_watcher(stream_id)
        if call = @pending[stream_id]?
          call.complete
        elsif ps = @pending_streams[stream_id]?
          ps.finish
        end
        # A remote END_STREAM may leave our deferred request DATA provider open.
        # Reset after publishing the final status; nghttp2 releases the stream
        # and its concurrency slot without converting successful RPCs to CANCELLED.
        if LibNghttp2.session_get_stream_local_close(@session, stream_id) == 0
          LibNghttp2.submit_rst_stream(@session, LibNghttp2::FLAG_NONE, stream_id, LibNghttp2::NO_ERROR)
        end
      end

      def on_stream_close_cb(stream_id : Int32, error_code : UInt32) : Nil
        stop_deadline_watcher(stream_id)
        call = @pending.delete(stream_id)
        if call
          call.transport_error = stream_close_status(error_code, call.deadline)
        end
        call.complete if call # wake up waiter on error close
        ps = @pending_streams.delete(stream_id)
        if ps
          ps.transport_error = stream_close_status(error_code, ps.deadline)
        end
        ps.finish if ps # wake up blocked reader on unexpected close
        @stream_boxes.delete(stream_id)
        @data_source_boxes.delete(stream_id)
        close_if_drained
      end

      private def close_if_drained : Nil
        return unless @draining && @pending.empty? && @pending_streams.empty?
        # Never destroy a session from one of its callbacks.
        spawn { close }
      end

      private def stream_close_status(error_code : UInt32, deadline : Time::Instant?) : Status
        case error_code
        when LibNghttp2::NGHTTP2_CANCEL
          # Like grpc-go's handleRSTStream, distinguish a peer's deadline
          # cancellation from cancellation before our own deadline expires.
          if deadline && Time.instant >= deadline
            Status.new(StatusCode::DEADLINE_EXCEEDED, "deadline exceeded")
          else
            Status.cancelled("stream reset by peer")
          end
        when 7_u32
          Status.unavailable("stream refused by peer")
        when 11_u32
          Status.new(StatusCode::RESOURCE_EXHAUSTED, "peer exhausted HTTP/2 resources")
        when 12_u32
          Status.new(StatusCode::PERMISSION_DENIED, "inadequate HTTP/2 security")
        when 0_u32, 1_u32, 2_u32, 3_u32, 4_u32, 5_u32, 6_u32, 9_u32, 10_u32
          Status.internal("stream closed without valid grpc-status (http2 error code #{error_code})")
        else
          Status.unknown("stream closed without valid grpc-status (http2 error code #{error_code})")
        end
      end

      protected def read_live_send_data(stream_id : Int32, buf : UInt8*,
                                        length : LibC::SizeT,
                                        data_flags : UInt32*) : LibNghttp2::SSizeT
        ps = @pending_streams[stream_id]?
        lsb = ps.try &.live_send_buf
        return LibNghttp2::ERR_CALLBACK_FAILURE.to_i64 unless lsb

        lsb.read_into(buf, length, data_flags)
      end

      protected def shutdown_local_state : Nil
        status = Status.unavailable("connection closed")
        @keepalive_stop.close unless @keepalive_stop.closed?

        calls = @pending.values
        streams = @pending_streams.values
        deadline_stops = @deadline_watch_stops.values

        @pending = {} of Int32 => PendingCall
        @pending_streams = {} of Int32 => PendingStream
        @stream_boxes.clear
        @data_source_boxes.clear
        @deadline_watch_stops = {} of Int32 => ::Channel(Nil)

        calls.each do |call|
          call.transport_error = status
          call.complete
        end

        streams.each do |stream|
          stream.transport_error = status
          stream.finish
        end

        deadline_stops.each { |stop| stop.send(nil) rescue nil }
      end

      # ameba:disable Metrics/CyclomaticComplexity
      private def start_deadline_watcher(stream_id : Int32, metadata : Metadata,
                                         terminal : PendingCall | PendingStream,
                                         ctx : ClientContext? = nil) : Nil
        timeout_value = metadata.get("grpc-timeout")
        duration = timeout_value.try { |value| parse_timeout(value) }
        return unless duration || ctx

        deadline = duration.try { |value| Time.instant + value }
        terminal.deadline = deadline
        stop = ::Channel(Nil).new(1)
        @deadline_watch_stops[stream_id] = stop
        spawn do
          event = if expiry = deadline
                    remaining = expiry - Time.instant
                    if remaining <= Time::Span.zero
                      :deadline
                    elsif context = ctx
                      select
                      when stop.receive
                        :stopped
                      when context.cancellation_signal.receive?
                        :cancelled
                      when timeout(remaining)
                        :deadline
                      end
                    else
                      select
                      when stop.receive
                        :stopped
                      when timeout(remaining)
                        :deadline
                      end
                    end
                  elsif context = ctx
                    select
                    when stop.receive
                      :stopped
                    when context.cancellation_signal.receive?
                      :cancelled
                    end
                  else
                    :stopped
                  end
          next if event == :stopped

          @mutex.synchronize do
            next unless @deadline_watch_stops.delete(stream_id)
            status = if event == :deadline || (deadline && Time.instant >= deadline)
                       Status.new(StatusCode::DEADLINE_EXCEEDED, "deadline exceeded")
                     else
                       Status.cancelled("call cancelled")
                     end
            case terminal
            when PendingCall
              terminal.transport_error = status
              terminal.complete
            when PendingStream
              terminal.transport_error = status
              terminal.finish
            end
            unless @closed || @session.null?
              rc = LibNghttp2.submit_rst_stream(@session, LibNghttp2::FLAG_NONE, stream_id,
                LibNghttp2::NGHTTP2_CANCEL)
              flush_send rescue nil if rc >= 0
            end
          end
        end
      end

      # ameba:enable Metrics/CyclomaticComplexity

      private def stop_deadline_watcher(stream_id : Int32) : Nil
        if stop = @deadline_watch_stops.delete(stream_id)
          stop.send(nil) rescue nil
        end
      end

      private def parse_timeout(value : String) : Time::Span?
        return unless value.matches?(/\A[0-9]{1,8}[HMSmun]\z/)
        number = value[0..-2].to_i64
        case value[-1]
        when 'H' then number.hours
        when 'M' then number.minutes
        when 'S' then number.seconds
        when 'm' then number.milliseconds
        when 'u' then number.microseconds
        when 'n' then number.nanoseconds
        end
      end
    end
  end
end
