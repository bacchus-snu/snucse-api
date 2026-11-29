require "json"
require "net/http"
require "stringio"

# Stands in for Net::HTTP as the connection factory of SnucseId::Transport.
#
# An answer is arranged as the bytes a server would put on the wire and is read
# back through Net::HTTPResponse, so the status line, the headers, the framing
# and the piecewise delivery of the body behave as they do on a socket.
class FakeProviderHTTP
  # Not a StandardError: a request nobody arranged an answer for must not pass
  # for a transport failure the code under test handles.
  class Unexpected < Exception; end

  Request = Struct.new(:method, :url, :headers, :body, :connection, :wire, keyword_init: true)

  # The server's side of the socket; counts the bytes handed to the reader.
  class Wire
    attr_reader :served, :size

    def initialize(bytes)
      @io = StringIO.new(bytes.b)
      @size = bytes.bytesize
      @served = 0
    end

    def read_nonblock(length, buffer = nil, exception: true)
      data = @io.read(length)
      if data.nil?
        raise EOFError, "end of file reached" if exception

        return nil
      end
      @served += data.bytesize
      buffer ? buffer.replace(data) : data
    end

    def closed?
      @io.closed?
    end

    def close
      @io.close
    end
  end

  class Connection
    attr_accessor :use_ssl, :verify_mode, :verify_hostname, :open_timeout, :read_timeout, :write_timeout, :max_retries
    attr_reader :address, :port

    def initialize(owner, address, port)
      @owner = owner
      @address = address
      @port = port
      @use_ssl = false
    end

    def set_debug_output(output)
      @owner.debug_outputs << output
    end

    def request(request, _body = nil)
      entry = Request.new(method: request.method, url: "#{origin}#{request.path}",
                          headers: request.each_header.to_h, body: request.body, connection: self)
      answer = @owner.answer(entry)
      raise answer if answer.is_a?(Exception)

      entry.wire = Wire.new(answer)
      socket = Net::BufferedIO.new(entry.wire)
      response = Net::HTTPResponse.read_new(socket)
      response.decode_content = request.decode_content
      response.reading_body(socket, request.response_body_permitted?) { yield response if block_given? }
      response
    end

    private

    def origin
      default = use_ssl ? 443 : 80
      "#{use_ssl ? 'https' : 'http'}://#{address}#{":#{port}" unless port == default}"
    end
  end

  # framing: how the body's end is marked. :length states it up front,
  # :chunked sends it in pieces, :eof ends it by closing the connection.
  def self.wire(body = "", status: 200, headers: {}, framing: :length)
    body = body.b
    headers = { "Content-Type" => "application/json" }.merge(headers)
    payload =
      case framing
      when :length
        headers = { "Content-Length" => body.bytesize.to_s }.merge(headers)
        body
      when :chunked
        headers["Transfer-Encoding"] = "chunked"
        pieces = body.scan(/.{1,1000}/mn).map { |piece| "#{piece.bytesize.to_s(16)}\r\n#{piece}\r\n" }
        "#{pieces.join}0\r\n\r\n"
      when :eof
        body
      end
    head = ["HTTP/1.1 #{status} Reason"]
    head.concat(headers.map { |name, value| "#{name}: #{value}" })
    "#{head.join("\r\n")}\r\n\r\n".b + payload
  end

  def self.json(object, **options)
    wire(JSON.generate(object), **options)
  end

  attr_reader :requests, :unexpected, :debug_outputs

  def initialize
    @lock = Mutex.new
    @answers = {}
    @requests = []
    @unexpected = []
    @debug_outputs = []
  end

  # What Net::HTTP.new takes; the proxy arguments are not used by the code
  # under test.
  def new(address, port = nil)
    Connection.new(self, address, port)
  end

  # answer: wire bytes, an exception to raise in place of an answer, or a
  # block returning either for the request it is given.
  def on(method, url, answer = nil, &block)
    @lock.synchronize { @answers[[method, url]] = block || answer }
    self
  end

  def answer(entry)
    arranged = @lock.synchronize do
      @requests << entry
      @answers.fetch([entry.method, entry.url]) do
        @unexpected << entry
        raise Unexpected, "no answer arranged for #{entry.method} #{entry.url}"
      end
    end
    arranged.respond_to?(:call) ? arranged.call(entry) : arranged
  end

  def sent(method, url)
    @lock.synchronize { @requests.select { |entry| entry.method == method && entry.url == url } }
  end
end
