# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Real, no-mock regressions for two Tina4::API hardening fixes:
#
#   1. Header injection. Net::HTTP refuses CR/LF in a header VALUE but writes a
#      header NAME verbatim, so a name such as "X-A\r\nInjected: yes" put a
#      second header on the wire. Names must be RFC 9110 tokens and values must
#      not hold CR, LF or NUL; a bad header is refused with the client's normal
#      error result and nothing is sent.
#   2. Redirect policy. A 307/308 preserves the method and body, so following
#      one to another origin re-sent the request body (form data, JSON with
#      secrets) to a host the caller never addressed, and an https -> http hop
#      was followed into cleartext. Both now return the 3xx to the caller.
#
# Every test drives REAL loopback listeners (raw TCPServer on 127.0.0.1:0, TLS
# via an in-process self-signed certificate) and asserts on the bytes the
# listener actually received.

require "spec_helper"
require "socket"
require "openssl"
require "tmpdir"

# A loopback HTTP(S) listener recording every request it receives. One request
# per connection (Connection: close). Scripted responses per [method, path].
class HardeningListener
  attr_reader :requests

  def initialize(tls: false)
    @routes = {}
    @requests = []
    @tls = tls
    @tcp = TCPServer.new("127.0.0.1", 0)
    @server = tls ? OpenSSL::SSL::SSLServer.new(@tcp, self.class.tls_context) : @tcp
    @running = true
    @thread = Thread.new { serve_loop }
  end

  # One self-signed certificate per run, generated in memory (never on disk).
  def self.tls_context
    @tls_context ||= begin
      key = OpenSSL::PKey::RSA.new(2048)
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = 1
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
      cert.public_key = key.public_key
      cert.not_before = Time.now - 60
      cert.not_after = Time.now + 3600
      cert.sign(key, OpenSSL::Digest.new("SHA256"))
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      context
    end
  end

  def port
    @tcp.addr[1]
  end

  def base_url
    "#{@tls ? 'https' : 'http'}://127.0.0.1:#{port}"
  end

  def route(method, path, status, headers = {}, body = "")
    @routes[[method, path]] = [status, headers, body]
  end

  def stop
    @running = false
    begin
      @server.close
    rescue StandardError
      nil
    end
    @thread.join(1)
    @thread.kill if @thread.alive?
  end

  private

  def serve_loop
    while @running
      begin
        client = @server.accept
      rescue OpenSSL::SSL::SSLError
        next
      rescue StandardError
        break
      end
      handle(client)
    end
  end

  def handle(client)
    request_line = client.gets
    return if request_line.nil?

    method, path, = request_line.split(" ")
    header_lines = []
    headers = {}
    while (line = client.gets)
      break if ["\r\n", "\n"].include?(line)

      header_lines << line
      key, _sep, value = line.partition(":")
      headers[key.strip.downcase] = value.strip
    end
    length = headers["content-length"].to_i
    body = length.positive? ? client.read(length) : ""
    @requests << { method: method, path: path, headers: headers, header_lines: header_lines, body: body }

    status, resp_headers, payload = @routes.fetch([method, path.split("?", 2).first], [200, {}, %({"ok":true})])
    out = +"HTTP/1.1 #{status} X\r\n"
    resp_headers.each { |key, value| out << "#{key}: #{value}\r\n" }
    out << "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}"
    client.write(out)
  rescue StandardError
    nil
  ensure
    client&.close
  end
end

RSpec.describe "Tina4::API client hardening" do
  def listener(tls: false)
    server = HardeningListener.new(tls: tls)
    @listeners << server
    server
  end

  around(:each) do |example|
    @listeners = []
    begin
      example.run
    ensure
      @listeners.each(&:stop)
    end
  end

  # ── 1. header injection ─────────────────────────────────────────────────
  describe "header validation" do
    injected_name = "X-Note\r\nInjected: yes"
    injected_value = "ok\r\nInjected: yes"

    it "refuses a configured header NAME carrying CRLF and sends nothing" do
      server = listener
      api = Tina4::API.new(server.base_url, headers: { injected_name => "v" })
      result = api.get("/probe")

      expect(result.status).to eq(0)
      expect(result.error).to match(/header/i)
      expect(server.requests).to be_empty
    end

    it "refuses a configured header VALUE carrying CRLF with an error result, not an exception" do
      server = listener
      api = Tina4::API.new(server.base_url).add_headers("X-Note" => injected_value)
      result = api.get("/probe")

      expect(result.status).to eq(0)
      expect(result.error).to match(/header/i)
      expect(server.requests).to be_empty
    end

    it "refuses a NUL byte in a header value" do
      server = listener
      api = Tina4::API.new(server.base_url, headers: { "X-Note" => "a\0b" })
      expect(api.get("/probe").status).to eq(0)
      expect(server.requests).to be_empty
    end

    it "refuses a header name that is not an RFC 9110 token" do
      server = listener
      ["X Note", "X:Note", "", "X-Nöte"].each do |name|
        api = Tina4::API.new(server.base_url, headers: { name => "v" })
        expect(api.get("/probe").status).to eq(0), "accepted #{name.inspect}"
      end
      expect(server.requests).to be_empty
    end

    it "refuses a CRLF content_type on a body verb" do
      server = listener
      api = Tina4::API.new(server.base_url)
      result = api.post("/probe", body: { "a" => 1 }, content_type: "text/plain\r\nInjected: yes")

      expect(result.status).to eq(0)
      expect(server.requests).to be_empty
    end

    it "refuses an injected per-call upload header" do
      server = listener
      api = Tina4::API.new(server.base_url)
      result = api.upload("/up", file_bytes: "abc", filename: "a.txt", headers: { injected_name => "v" })

      expect(result.status).to eq(0)
      expect(server.requests).to be_empty
    end

    it "refuses an injected configured header on download and writes no file" do
      server = listener
      Dir.mktmpdir do |dir|
        dest = File.join(dir, "out.bin")
        api = Tina4::API.new(server.base_url, headers: { injected_name => "v" })
        result = api.download("/file", dest_path: dest)

        expect(result.status).to eq(0)
        expect(result.path).to be_nil
        expect(File.exist?(dest)).to be(false)
      end
      expect(server.requests).to be_empty
    end

    it "refuses an injected per-call stream header with APIStreamError" do
      server = listener
      api = Tina4::API.new(server.base_url)
      expect { api.stream_bytes("/s", headers: { injected_name => "v" }) { |_chunk| nil } }
        .to raise_error(Tina4::APIStreamError, /header/i)
      expect(server.requests).to be_empty
    end

    it "still sends ordinary headers, including every RFC 9110 token character" do
      server = listener
      token = "X-Ok!#$%&'*+.^_`|~09az"
      api = Tina4::API.new(server.base_url, headers: { "X-Tenant" => "acme; region=eu", token => "1" })
      result = api.get("/probe")

      expect(result.status).to eq(200)
      rec = server.requests.last
      expect(rec[:headers]["x-tenant"]).to eq("acme; region=eu")
      expect(rec[:headers][token.downcase]).to eq("1")
      expect(rec[:headers]).not_to have_key("injected")
    end
  end

  # ── 2. redirect policy ──────────────────────────────────────────────────
  describe "redirect policy" do
    it "does not follow a cross-origin 307 that would resend a POST body" do
      origin = listener
      other = listener
      origin.route("POST", "/go", 307, { "Location" => "#{other.base_url}/collect" })

      result = Tina4::API.new(origin.base_url).post("/go", body: { "card" => "4111" })

      expect(result.status).to eq(307)
      expect(other.requests).to be_empty
      expect(origin.requests.map { |r| r[:path] }).to eq(["/go"])
    end

    it "does not follow a cross-origin 308 that would resend a PUT body" do
      origin = listener
      other = listener
      origin.route("PUT", "/go", 308, { "Location" => "#{other.base_url}/collect" })

      result = Tina4::API.new(origin.base_url).put("/go", body: "payload")

      expect(result.status).to eq(308)
      expect(other.requests).to be_empty
    end

    it "still follows a same-origin 307 and resends the body" do
      origin = listener
      origin.route("POST", "/go", 307, { "Location" => "/final" })

      result = Tina4::API.new(origin.base_url).post("/go", body: { "a" => 1 })

      expect(result.status).to eq(200)
      final = origin.requests.last
      expect(final[:method]).to eq("POST")
      expect(final[:path]).to eq("/final")
      expect(final[:body]).to eq(%({"a":1}))
    end

    it "still follows a cross-origin 307 on a GET (no body to resend)" do
      origin = listener
      other = listener
      origin.route("GET", "/go", 307, { "Location" => "#{other.base_url}/landing" })

      result = Tina4::API.new(origin.base_url).get("/go")

      expect(result.status).to eq(200)
      expect(other.requests.map { |r| [r[:method], r[:path]] }).to eq([%w[GET /landing]])
    end

    it "still turns a cross-origin 303 POST into a bodiless GET" do
      origin = listener
      other = listener
      origin.route("POST", "/go", 303, { "Location" => "#{other.base_url}/landing" })

      result = Tina4::API.new(origin.base_url).post("/go", body: { "a" => 1 })

      expect(result.status).to eq(200)
      rec = other.requests.last
      expect(rec[:method]).to eq("GET")
      expect(rec[:body]).to eq("")
    end

    it "does not follow an https -> http downgrade" do
      secure = listener(tls: true)
      plain = listener
      secure.route("GET", "/go", 302, { "Location" => "#{plain.base_url}/cleartext" })

      result = Tina4::API.new(secure.base_url, verify_ssl: false).get("/go")

      expect(result.status).to eq(302)
      expect(plain.requests).to be_empty
      expect(secure.requests.map { |r| r[:path] }).to eq(["/go"])
    end

    it "still follows an https -> https redirect (the TLS fixture works)" do
      secure = listener(tls: true)
      secure.route("GET", "/go", 302, { "Location" => "/final" })

      result = Tina4::API.new(secure.base_url, verify_ssl: false).get("/go")

      expect(result.status).to eq(200)
      expect(secure.requests.map { |r| r[:path] }).to eq(["/go", "/final"])
    end

    it "does not write a download whose redirect is refused" do
      secure = listener(tls: true)
      plain = listener
      secure.route("GET", "/file", 301, { "Location" => "#{plain.base_url}/file" })
      Dir.mktmpdir do |dir|
        dest = File.join(dir, "out.bin")
        result = Tina4::API.new(secure.base_url, verify_ssl: false).download("/file", dest_path: dest)

        expect(result.status).to eq(301)
        expect(result.path).to be_nil
        expect(File.exist?(dest)).to be(false)
      end
      expect(plain.requests).to be_empty
    end
  end
end
