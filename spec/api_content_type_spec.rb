# frozen_string_literal: true

# Content-Type precedence for post/put/patch (and send_request):
#   1. an explicit per-call content_type: wins,
#   2. else a Content-Type configured in the client's headers applies,
#   3. else application/json.
# Every example drives a REAL loopback TCP listener that records the
# Content-Type it actually received. No mocks.
require "spec_helper"
require "socket"

RSpec.describe "API Content-Type precedence" do
  class ContentTypeRecorder
    attr_reader :content_type

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @thread = Thread.new { serve_loop }
    end

    def base_url = "http://127.0.0.1:#{@server.addr[1]}"

    def stop
      @server.close unless @server.closed?
      @thread.kill if @thread&.alive?
    rescue StandardError
      nil
    end

    private

    def serve_loop
      loop do
        client = @server.accept
        headers = {}
        client.gets
        while (line = client.gets) && line != "\r\n"
          key, _, value = line.partition(":")
          headers[key.strip.downcase] = value.strip
        end
        client.read(headers.fetch("content-length", "0").to_i)
        @content_type = headers["content-type"]
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        client.close
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  let(:server) { ContentTypeRecorder.new }
  after { server.stop }

  FORM = "application/x-www-form-urlencoded"

  %i[post put patch].each do |verb|
    describe "##{verb}" do
      it "sends the explicit content_type, not the configured default" do
        Tina4::API.new(server.base_url).public_send(verb, "/x", body: "a=b", content_type: FORM)
        expect(server.content_type).to eq(FORM)
      end

      it "sends the explicit content_type over a configured Content-Type" do
        api = Tina4::API.new(server.base_url, headers: { "Content-Type" => "text/plain" })
        api.public_send(verb, "/x", body: "a=b", content_type: FORM)
        expect(server.content_type).to eq(FORM)
      end

      it "applies a configured Content-Type when no content_type is given" do
        api = Tina4::API.new(server.base_url, headers: { "Content-Type" => "application/vnd.api+json" })
        api.public_send(verb, "/x", body: { a: 1 })
        expect(server.content_type).to eq("application/vnd.api+json")
      end

      it "defaults to application/json when neither is set" do
        Tina4::API.new(server.base_url).public_send(verb, "/x", body: { a: 1 })
        expect(server.content_type).to eq("application/json")
      end
    end
  end

  describe "#send_request" do
    it "passes an explicit content_type through" do
      Tina4::API.new(server.base_url).send_request("POST", "/x", body: "a=b", content_type: FORM)
      expect(server.content_type).to eq(FORM)
    end

    it "lets a configured Content-Type apply when none is passed" do
      api = Tina4::API.new(server.base_url, headers: { "Content-Type" => "text/plain" })
      api.send_request("PUT", "/x", body: "hi")
      expect(server.content_type).to eq("text/plain")
    end

    it "defaults to application/json when neither is set" do
      Tina4::API.new(server.base_url).send_request("PATCH", "/x", body: { a: 1 })
      expect(server.content_type).to eq("application/json")
    end
  end
end
