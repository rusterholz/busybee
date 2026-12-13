# frozen_string_literal: true

require "socket"

# A loopback TCP proxy that can stop forwarding in both directions while every
# connection stays open: the peer of a suspended host, where TCP is up and
# HTTP/2 PINGs go unanswered. Plain Ruby, like FaultInjectionGateway.
class FrozenPeerProxy
  attr_reader :address

  def initialize(upstream)
    @upstream_host, @upstream_port = upstream.split(":")
    @frozen = false
    @sockets = []
    @threads = []
    @mutex = Mutex.new
  end

  def start
    @server = TCPServer.new("127.0.0.1", 0)
    @address = "127.0.0.1:#{@server.addr[1]}"
    @threads << Thread.new { accept_loop }
    self
  end

  # Bytes already in flight may still land; nothing read after this is passed on.
  def freeze! = @frozen = true

  def stop
    @server&.close
    @mutex.synchronize { @sockets.each(&:close) }
    @threads.each { |thread| thread.join(5) }
    self
  end

  private

  def accept_loop
    loop do
      client = @server.accept
      upstream = TCPSocket.new(@upstream_host, @upstream_port.to_i)
      @mutex.synchronize do
        @sockets.push(client, upstream)
        @threads.push(Thread.new { pump(client, upstream) }, Thread.new { pump(upstream, client) })
      end
    end
  rescue IOError, SystemCallError
    nil # closed by #stop
  end

  # A frozen pump stops reading too, so the sender's kernel buffers fill as they would.
  def pump(from, to)
    until @frozen
      data = from.readpartial(16_384)
      to.write(data) unless @frozen
    end
  rescue IOError, SystemCallError
    nil # either side closed
  end
end
