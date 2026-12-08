# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Feature 30 contract runner: one buffered response, strict JSON, explicit
# representation types (ADR-0050 as accepted and amended 2026-12-08).
#
# Fixture: tina4-documentation/plan/v3/fixtures/response_types_contract.json
# (vendored as spec/fixtures/response_types_contract.json). Every case is an
# example below, named "<id> <fixture name>", and the last example proves the
# file carries every id the fixture lists.
#
# NO MOCKS. Wire cases boot a real child server and speak raw HTTP over a real
# loopback socket, on both servers Ruby ships an app on: Tina4's built-in
# server, and Puma started from a real config.ru (`puma config.ru`). ORM cases
# use a real SQLite file through the real ORM; file cases a real temp
# filesystem; RT-F07 a real 64 MiB file read slowly while the child's real
# memory is measured.
#
# Ruby-specific spellings, decided here and reported in the PR:
#   * Ruby has no naive datetime type. A Time on the local clock (Time.new or
#     Time.now with no offset) is the wall-clock analogue and prints with no
#     offset (RT-T01); a Time with an explicit offset prints it; UTC prints Z.
#   * Ruby has no UUID type; a UUID is already a String and passes through
#     unchanged (RT-T06).
#   * BigDecimal does not keep a scale: BigDecimal("12.50") IS 12.5, so its
#     exact string is "12.5" (RT-T07). No digit of the value is lost.

require "spec_helper"
require "socket"
require "json"
require "set"
require "date"
require "bigdecimal"
require "rbconfig"
require "timeout"
require_relative "support/shutdown_probe"

module ResponseTypesContract
  FIXTURE_PATH = File.join(__dir__, "fixtures", "response_types_contract.json")
  FIXTURE = JSON.parse(File.read(FIXTURE_PATH))
  MIME_TABLE = FIXTURE.dig("constants", "mime_table")
  BIG_FILE_BYTES = 64 * 1024 * 1024
  MIB = 1024 * 1024

  module_function

  def windows?
    RbConfig::CONFIG["host_os"].match?(/mswin|mingw|cygwin/)
  end

  # The handlers every wire case requests. One file, loaded by both servers.
  def routes_source
    <<~'RUBY'
      Tina4.get("/ping") { |_request, response| response.json({ "pong" => true }) }

      Tina4.get("/rt/a01") { |_request, response| response.status(202).text("ok"); response }
      Tina4.get("/rt/a02") { |_request, _response| nil }
      Tina4.get("/rt/a03") { |_request, response| response.json({ "a" => 1 }); nil }
      Tina4.get("/rt/a04") { |_request, _response| { "b" => 2, "a" => 1 } }
      Tina4.get("/rt/a05") { |_request, _response| "<h1>name</h1>" }
      Tina4.get("/rt/a06") { |_request, _response| "hello" }
      Tina4.get("/rt/a07") { |_request, _response| "\x00\xff".b }
      Tina4.get("/rt/a08/true") { |_request, _response| true }
      Tina4.get("/rt/a08/int") { |_request, _response| 42 }
      Tina4.get("/rt/a08/float") { |_request, _response| 1.5 }
      Tina4.get("/rt/a09") { |_request, _response| 404 }
      Tina4.get("/rt/a10") { |_request, _response| Object.new }

      Tina4.get("/rt/j02/nan") { |_request, _response| { "x" => Float::NAN } }
      Tina4.get("/rt/j02/inf") { |_request, _response| { "x" => Float::INFINITY } }
      Tina4.get("/rt/j03") { |_request, _response| { "n" => 9_007_199_254_740_992 } }
      Tina4.get("/rt/j08") do |_request, response|
        response.header("X-Before", "1")
        { "x" => Object.new }
      end

      Tina4::Middleware.after("/rt/b01") do |_request, response|
        response.header("X-After", "1")
        response.status(202)
      end
      Tina4.get("/rt/b01") { |_request, response| response.json({ "a" => 1 }) }
      Tina4.get("/rt/b02") do |_request, response|
        response.header("content-type", "text/plain")
        response.header("Content-Type", "text/csv")
        response.text("x")
      end
      Tina4.get("/rt/b03") do |_request, response|
        response.cookie("a", "1")
        response.cookie("b", "2")
        "x"
      end

      Tina4.get("/rt/n01") { |_request, _response| { "a" => 1 } }
      Tina4.get("/rt/n02/204") { |_request, response| response.status(204).json({ "a" => 1 }) }
      Tina4.get("/rt/n02/205") { |_request, response| response.status(205).json({ "a" => 1 }) }
      Tina4.get("/rt/n03") do |_request, response|
        response.status(304)
        response.header("ETag", '"v1"')
        response.json({ "a" => 1 })
      end

      Tina4.get("/rt/d05") do |_request, response|
        response.cookie("s", "1")
        response.redirect("/x")
      end

      Tina4.get("/rt/f07") { |_request, response| response.file(ENV.fetch("RT_BIG_FILE")) }
      Tina4.get("/rt/f13") { |_request, response| response.file(ENV.fetch("RT_TEN_BYTE_FILE")) }
      Tina4.get("/rt/wire-text") do |request, response|
        response.json({ "accept" => request.headers["accept"], "host" => request.headers["host"],
                        "peer" => request.remote_ip })
      end
    RUBY
  end

  # Write the throwaway project: routes, the built-in server's app.rb, and a
  # real config.ru plus the launcher that hands it to Puma's own CLI.
  def write_project(dir)
    File.write(File.join(dir, "routes.rb"), routes_source)
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      Tina4.initialize!(PROJECT_DIR)
      require_relative "routes"
      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1", port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
    File.write(File.join(dir, "config.ru"), <<~RUBY)
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      Tina4.initialize!(PROJECT_DIR)
      require_relative "routes"
      run Tina4::RackApp.new(root_dir: PROJECT_DIR)
    RUBY
    File.write(File.join(dir, "puma_launcher.rb"), <<~RUBY)
      require "puma/cli"
      Puma::CLI.new(["--bind", "tcp://127.0.0.1:" + ENV.fetch("PROBE_PORT"),
                     "--threads", "0:16", "--environment", "production",
                     #{File.join(dir, "config.ru").inspect}]).run
    RUBY
  end

  def write_files(dir)
    big = File.join(dir, "big.bin")
    File.open(big, "wb") do |io|
      block = ("0123456789abcdef" * 4096).b # 64 KiB
      (BIG_FILE_BYTES / block.bytesize).times { io.write(block) }
    end
    ten = File.join(dir, "ten.txt")
    File.binwrite(ten, "0123456789")
    [big, ten]
  end

  def boot(server_kind, extra_env = {})
    dir = SpecTmpdir.create("tina4-response-types-#{server_kind}")
    write_project(dir)
    big, ten = write_files(dir)
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      {
        "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_SUPPRESS" => "true",
        "TINA4_LOG_OUTPUT" => "stdout", "TINA4_LOG_LEVEL" => "INFO",
        "TINA4_REQUEST_TIMEOUT" => "30",
        "PROBE_PORT" => port.to_s, "RT_BIG_FILE" => big, "RT_TEN_BYTE_FILE" => ten
      }.merge(extra_env)
    )
    script = server_kind == "puma" ? "puma_launcher.rb" : "app.rb"
    pid = spawn(child_env, RbConfig.ruby, File.join(dir, script),
                chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!("/ping", timeout: 60)
  end

  # ── a real loopback stand-in for the feedback agent ────────────────

  # What the agent answers, byte for byte: a 202, a Content-Type with a
  # parameter, a key order that is not sorted, uneven spacing and an integer
  # past 2^53. Any parse-and-rewrite on the way back changes at least one.
  AGENT_REPLY = %({"z": 1,   "n" :9007199254740993}\n)
  AGENT_TYPE = "application/json; charset=utf-8"
  AGENT_STATUS = 202
  FEEDBACK_USER = "relay@example.com"

  # A real TCPServer on 127.0.0.1 that reads each request (head and
  # Content-Length body), records the body and writes AGENT_REPLY.
  def start_agent
    listener = TCPServer.new("127.0.0.1", 0)
    seen = []
    thread = Thread.new do
      loop do
        client = listener.accept
        head = +"".b
        head << client.readpartial(4096) until head.include?("\r\n\r\n".b)
        head, body = head.split("\r\n\r\n".b, 2)
        length = head[/^content-length:\s*(\d+)/i, 1].to_i
        body << client.read(length - body.bytesize) while body.bytesize < length
        seen << body
        client.write("HTTP/1.1 #{AGENT_STATUS} Accepted\r\nContent-Type: #{AGENT_TYPE}\r\n" \
                     "Content-Length: #{AGENT_REPLY.bytesize}\r\nConnection: close\r\n\r\n#{AGENT_REPLY}")
        client.close
      rescue IOError, SystemCallError
        break if listener.closed?
      end
    end
    { listener: listener, thread: thread, seen: seen, port: listener.addr[1] }
  end

  def stop_agent(agent)
    return unless agent

    agent[:listener].close
    agent[:thread].join(2)
  end

  # The feedback route answers only a whitelisted, identified user with the
  # feature switched on, and forwards to TINA4_SUPERVISOR_URL.
  def feedback_env(agent_port)
    { "TINA4_ENABLE_FEEDBACK" => "true", "TINA4_FEEDBACK_WHITELIST" => FEEDBACK_USER,
      "TINA4_FEEDBACK_DEV_USER" => FEEDBACK_USER, "TINA4_SUPERVISOR_URL" => "http://127.0.0.1:#{agent_port}" }
  end

  # ── raw HTTP over a real socket ─────────────────────────────────────

  def post_json(port, path, json, timeout: 20)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    sock.write("POST #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n" \
               "Content-Length: #{json.bytesize}\r\nConnection: close\r\n\r\n#{json}")
    parse(read_all(sock, timeout))
  ensure
    sock&.close
  end

  def request(port, method, path, accept: "*/*", timeout: 20)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    sock.write("#{method} #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: #{accept}\r\nConnection: close\r\n\r\n")
    parse(read_all(sock, timeout))
  ensure
    sock&.close
  end

  def read_all(sock, timeout)
    raw = +"".b
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if remaining <= 0 || !sock.wait_readable(remaining)

      raw << sock.readpartial(65_536)
    end
    raw
  rescue EOFError, Errno::ECONNRESET, Errno::ECONNABORTED
    raw
  end

  def parse(raw)
    head, body = raw.split("\r\n\r\n".b, 2)
    lines = head.to_s.split("\r\n")
    headers = lines.drop(1).map { |line| line.split(":", 2).map(&:strip) }
    { status: lines.first.to_s.split(" ")[1].to_i, headers: headers, body: body.to_s.b, head: head.to_s }
  end

  def header(response, name)
    response[:headers].find { |key, _| key.casecmp?(name) }&.last
  end

  def header_count(response, name)
    response[:headers].count { |key, _| key.casecmp?(name) }
  end

  # ── RT-F07: a slow reader and the child's real memory ───────────────

  # Peak resident memory of a live process, in bytes: VmHWM on Linux,
  # PeakWorkingSet64 on Windows. nil where the OS keeps no peak (macOS), and
  # the caller then samples the current RSS through the whole transfer.
  def peak_rss(pid)
    if File.readable?("/proc/#{pid}/status")
      kib = File.read("/proc/#{pid}/status")[/^VmHWM:\s+(\d+)/, 1]
      return kib && Integer(kib) * 1024
    end
    return nil unless windows?

    out = IO.popen(["powershell", "-NoProfile", "-Command", "(Get-Process -Id #{pid}).PeakWorkingSet64"], &:read)
    Integer(out.strip)
  end

  def current_rss(pid)
    out = IO.popen(["ps", "-o", "rss=", "-p", pid.to_s], &:read)
    Integer(out.strip) * 1024
  end

  # GET a large body reading 64 KiB at a time with a pause between reads, so
  # the server meets backpressure for the whole transfer. Returns the parsed
  # head and the number of body bytes received.
  def slow_download(port, path)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 65_536)
    sock.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
    buffer = +"".b
    buffer << sock.readpartial(65_536) until buffer.include?("\r\n\r\n".b)
    head, rest = buffer.split("\r\n\r\n".b, 2)
    received = rest.bytesize
    loop do
      break unless sock.wait_readable(30)

      received += sock.readpartial(65_536).bytesize
      sleep 0.002
    end
    [parse("#{head}\r\n\r\n".b), received]
  rescue EOFError
    [parse("#{head}\r\n\r\n".b), received]
  ensure
    sock&.close
  end

  # ── in-process helpers ──────────────────────────────────────────────

  def body_bytes(response)
    _status, _headers, body = response.to_rack
    bytes = +"".b
    body.each { |chunk| bytes << chunk.to_s.b }
    body.close if body.respond_to?(:close)
    bytes
  end

  # The headers a server would get; the body is closed unread, as HEAD does.
  def rack_headers(response)
    _status, headers, body = response.to_rack
    body.close if !body.is_a?(Array) && body.respond_to?(:close)
    headers
  end

  def content_type(response)
    rack_headers(response).find { |key, _| key.casecmp?("content-type") }&.last
  end
end

RSpec.describe "Response types contract (ADR-0050, feature 30)" do
  rt = ResponseTypesContract

  def fresh
    Tina4::Response.new
  end

  def serialization_error(&block)
    error = nil
    begin
      block.call
    rescue Tina4::ResponseSerializationError => e
      error = e
    end
    expect(error).to be_a(Tina4::ResponseSerializationError), "no ResponseSerializationError was raised"
    error
  end

  # ── wire cases, on both servers ───────────────────────────────────────
  %w[builtin puma].each do |server_kind|
    describe "on the #{server_kind} server (real socket)", :slow do
      before(:all) do
        @agent = ResponseTypesContract.start_agent
        @server = ResponseTypesContract.boot(server_kind, ResponseTypesContract.feedback_env(@agent[:port]))
      end
      after(:all) do
        @server&.destroy!
        ResponseTypesContract.stop_agent(@agent)
      end

      let(:port) { @server.port }

      def get(path, method: "GET", accept: "*/*")
        ResponseTypesContract.request(port, method, path, accept: accept)
      end

      def expect_status(response, status)
        expect(response[:status]).to eq(status),
                                     "#{response[:head]}\n#{response[:body][0, 300]}\n--- server log ---\n#{@server.log[-3000..]}"
      end

      # The ERR-DEC-02 production 500 for an API client, the cause kept out of
      # the body, logged by class with its path and never with the value.
      def expect_production_500(response, offending_values)
        expect_status(response, 500)
        expect(ResponseTypesContract.header(response, "Content-Type")).to eq("application/json")
        envelope = JSON.parse(response[:body])
        expect(envelope.keys).to eq(%w[error code message status request_id])
        expect(envelope).to include("error" => true, "code" => "INTERNAL_SERVER_ERROR",
                                    "message" => "Server Error", "status" => 500)
        log = @server.log
        expect(log).to include("ResponseSerializationError")
        offending_values.each { |value| expect(log).not_to include(value) }
      end

      it "RT-A01 a returned response builder is used unchanged" do
        response = get("/rt/a01")
        expect_status(response, 202)
        expect(rt.header(response, "Content-Type")).to eq("text/plain; charset=utf-8")
        expect(response[:body]).to eq("ok")
      end

      it "RT-A02 a handler that returns nothing and touched nothing answers 204" do
        response = get("/rt/a02")
        expect_status(response, 204)
        expect(response[:body]).to eq("")
        expect(rt.header(response, "Content-Type")).to be_nil
        expect(rt.header(response, "Content-Length")).to be_nil
      end

      it "RT-A03 a handler that returns nothing keeps the body it set" do
        response = get("/rt/a03")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("application/json")
        expect(response[:body]).to eq('{"a":1}')
      end

      it "RT-A04 a returned map is strict json" do
        response = get("/rt/a04")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("application/json")
        expect(response[:body]).to eq('{"b":2,"a":1}')
      end

      it "RT-A05 a returned string that looks like markup is text not html" do
        response = get("/rt/a05")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("text/plain; charset=utf-8")
        expect(response[:body]).to eq("<h1>name</h1>")
      end

      it "RT-A06 a returned plain string is text" do
        response = get("/rt/a06")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("text/plain; charset=utf-8")
        expect(response[:body]).to eq("hello")
      end

      it "RT-A07 a returned byte string is octet stream" do
        response = get("/rt/a07")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("application/octet-stream")
        expect(response[:body].unpack1("H*")).to eq("00ff")
      end

      it "RT-A08 a returned boolean or number is a json scalar" do
        { "/rt/a08/true" => "true", "/rt/a08/int" => "42", "/rt/a08/float" => "1.5" }.each do |path, body|
          response = get(path)
          expect_status(response, 200)
          expect(rt.header(response, "Content-Type")).to eq("application/json")
          expect(response[:body]).to eq(body)
        end
      end

      it "RT-A09 a returned integer is never taken as a status" do
        response = get("/rt/a09")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("application/json")
        expect(response[:body]).to eq("404")
      end

      it "RT-A10 a returned value json cannot represent is a production 500" do
        expect_production_500(get("/rt/a10", accept: "application/json"), ["#<Object:0x"])
      end

      it "RT-J02 nan and infinity are refused" do
        expect_production_500(get("/rt/j02/nan", accept: "application/json"), ["NaN"])
        expect_production_500(get("/rt/j02/inf", accept: "application/json"), ["Infinity"])
        expect(get("/rt/j02/nan", accept: "application/json")[:body]).not_to include("NaN")
      end

      it "RT-J03 an unsafe integer is refused" do
        response = get("/rt/j03", accept: "application/json")
        expect_production_500(response, ["9007199254740992"])
        expect(response[:body]).not_to include("9007199254740992")
      end

      it "RT-J08 a serialization failure commits nothing" do
        response = get("/rt/j08", accept: "application/json")
        expect_production_500(response, ["#<Object:0x"])
        expect(rt.header(response, "X-Before")).to be_nil
      end

      it "RT-B01 an after hook can still change a response a helper built" do
        response = get("/rt/b01")
        expect_status(response, 202)
        expect(rt.header(response, "X-After")).to eq("1")
        expect(response[:body]).to eq('{"a":1}')
      end

      it "RT-B02 a header set twice under different casing is one field" do
        response = get("/rt/b02")
        expect_status(response, 200)
        expect(rt.header_count(response, "content-type")).to eq(1)
        expect(rt.header(response, "Content-Type")).to eq("text/plain; charset=utf-8")
      end

      it "RT-B03 set cookie accumulates" do
        response = get("/rt/b03")
        expect_status(response, 200)
        expect(rt.header_count(response, "Set-Cookie")).to eq(2)
        expect(response[:headers].select { |k, _| k.casecmp?("Set-Cookie") }.map(&:last).join("|")).to match(/a=1.*\|b=2/)
      end

      it "RT-N01 head keeps the get headers and sends nothing" do
        response = get("/rt/n01", method: "HEAD")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Type")).to eq("application/json")
        expect(rt.header(response, "Content-Length")).to eq("7")
        expect(response[:body]).to eq("")
      end

      it "RT-N02 204 and 205 carry no representation" do
        %w[204 205].each do |code|
          response = get("/rt/n02/#{code}")
          expect_status(response, code.to_i)
          expect(response[:body]).to eq("")
          expect(rt.header(response, "Content-Type")).to be_nil
          # Puma writes Content-Length: 0 for any Array body on 205/304; the
          # framework hands it a non-Array empty body so no length is stated.
          expect(rt.header(response, "Content-Length")).to be_nil
        end
      end

      it "RT-N03 304 keeps validators only" do
        response = get("/rt/n03")
        expect_status(response, 304)
        expect(response[:body]).to eq("")
        expect(rt.header(response, "ETag")).to eq('"v1"')
        expect(rt.header(response, "Content-Type")).to be_nil
        expect(rt.header(response, "Content-Length")).to be_nil
      end

      it "RT-D05 a redirect keeps cookies set before it" do
        response = get("/rt/d05")
        expect_status(response, 302)
        expect(rt.header(response, "Location")).to eq("/x")
        expect(rt.header_count(response, "Set-Cookie")).to eq(1)
        expect(rt.header(response, "Content-Type")).to be_nil
        expect(response[:body]).to eq("")
      end

      it "RT-F13 head on a file sends no bytes" do
        response = get("/rt/f13", method: "HEAD")
        expect_status(response, 200)
        expect(rt.header(response, "Content-Length")).to eq("10")
        expect(response[:body]).to eq("")
        get_response = get("/rt/f13")
        expect(get_response[:body]).to eq("0123456789")
      end

      # Ruby regression, not a fixture case: a request's own text (headers, the
      # peer address) reaches JSON as text on both servers. The parsers hand
      # these over ASCII-8BIT, and a binary String is base64 in JSON.
      it "request headers and the peer address are text in JSON" do
        response = get("/rt/wire-text", accept: "text/x-probe")
        expect_status(response, 200)
        expect(JSON.parse(response[:body])).to eq("accept" => "text/x-probe", "host" => "127.0.0.1", "peer" => "127.0.0.1")
      end

      # Ruby regression, not a fixture case: a relay forwards what upstream
      # sent. The feedback turn hands the agent's reply on with its status,
      # its Content-Type and its exact bytes. Parsing and re-writing it would
      # change the spacing, the key order and the big integer, and a value
      # strict JSON refuses would become a 500.
      it "the feedback relay forwards the agent's reply untouched" do
        response = rt.post_json(port, "/__feedback/api/turn", '{"message":"hi","sender":"spoof@example.com"}')
        expect_status(response, rt::AGENT_STATUS)
        expect(rt.header(response, "Content-Type")).to eq(rt::AGENT_TYPE)
        expect(response[:body]).to eq(rt::AGENT_REPLY.b)
        expect(JSON.parse(@agent[:seen].last)).to include("message" => "hi", "sender" => rt::FEEDBACK_USER)
      end

      it "RT-F07 a large file streams under a memory ceiling" do
        # Warm the file path and everything it loads, so the baseline peak
        # already holds the code and only the transfer itself can move it.
        3.times { expect_status(get("/rt/f13"), 200) }
        pid = @server.pid
        before = rt.peak_rss(pid)
        sampled = []
        sampler = nil
        if before.nil?
          before = rt.current_rss(pid)
          sampler = Thread.new { loop { sampled << rt.current_rss(pid); sleep 0.05 } }
        end

        head, received = rt.slow_download(port, "/rt/f07")
        sampler&.kill
        after = sampler ? ([before] + sampled).max : rt.peak_rss(pid)

        expect_status(head, 200)
        expect(rt.header(head, "Content-Length")).to eq(rt::BIG_FILE_BYTES.to_s)
        expect(received).to eq(rt::BIG_FILE_BYTES)
        growth = after - before
        expect(growth).to be < 16 * rt::MIB,
                          "peak memory grew #{(growth.to_f / rt::MIB).round(1)} MiB serving a 64 MiB file " \
                          "(before #{before / rt::MIB} MiB, after #{after / rt::MIB} MiB)"
      end
    end
  end

  # ── builder cases ─────────────────────────────────────────────────────

  describe "explicit helpers and status" do
    it "RT-H01 json null is a 200 with body null" do
      response = fresh.json(nil)
      expect(response.status).to eq(200)
      expect(rt.content_type(response)).to eq("application/json")
      expect(rt.body_bytes(response)).to eq("null")
    end

    it "RT-H02 a status set before a helper is kept" do
      response = fresh.status(201).json({ "id" => 7 })
      expect(response.status).to eq(201)
      expect(rt.body_bytes(response)).to eq('{"id":7}')
      expect(fresh.status(201).html("x").status).to eq(201)
      expect(fresh.status(201).text("x").status).to eq(201)
      expect(fresh.status(201).xml("<a/>").status).to eq(201)
      expect(fresh.status(201).binary("x".b).status).to eq(201)
      expect(fresh.json({ "id" => 7 }, 202).status).to eq(202)
    end

    it "RT-H03 each helper sets exactly its media type" do
      expect(rt.content_type(fresh.html("x"))).to eq("text/html; charset=utf-8")
      expect(rt.content_type(fresh.text("x"))).to eq("text/plain; charset=utf-8")
      expect(rt.content_type(fresh.xml("<a/>"))).to eq("application/xml; charset=utf-8")
      expect(rt.content_type(fresh.binary("x".b))).to eq("application/octet-stream")
      expect(rt.content_type(fresh.binary("x".b, content_type: "image/png"))).to eq("image/png")
      expect { fresh.binary("x".b, content_type: "not a type") }.to raise_error(ArgumentError)
    end

    it "RT-H04 the error helper emits the canonical object" do
      response = fresh.error("VALIDATION_FAILED", "Email is required")
      expect(response.status).to eq(400)
      expect(rt.content_type(response)).to eq("application/json")
      expect(rt.body_bytes(response))
        .to eq('{"error":true,"code":"VALIDATION_FAILED","message":"Email is required","status":400}')
    end

    it "RT-H05 an object passed to html text or xml is a type error" do
      object = Object.new
      def object.to_s
        "<b>stringified</b>"
      end
      %i[html text xml].each do |helper|
        response = fresh
        expect { response.public_send(helper, object) }.to raise_error(TypeError, /#{helper}/)
        expect(rt.body_bytes(response)).to eq("")
      end
    end

    it "RT-H06 a final status outside 200 to 599 is refused" do
      [199, 600].each do |code|
        response = fresh
        expect { response.status(code) }.to raise_error(ArgumentError)
        expect(response.status).to eq(200)
        expect { fresh.json({}, status: code) }.to raise_error(ArgumentError)
      end
      expect { fresh.status("201") }.to raise_error(ArgumentError)
    end
  end

  describe "strict json bytes" do
    it "RT-J01 json bytes are compact unicode and keep key order" do
      body = rt.body_bytes(fresh.json({ "z" => "café", "a" => "a/b", "n" => [1, 2] }))
      expect(body).to eq('{"z":"café","a":"a/b","n":[1,2]}'.b)
    end

    it "RT-J04 a cycle is refused with its path" do
      direct = {}
      direct["self"] = direct
      expect(serialization_error { fresh.json(direct) }.path).to eq("$.self")

      indirect = { "b" => { "c" => [] } }
      indirect["b"]["c"] << indirect
      expect(serialization_error { fresh.json(indirect) }.path).to eq("$.b.c[0]")

      # The same object twice is not a cycle.
      shared = { "k" => 1 }
      expect(rt.body_bytes(fresh.json({ "x" => shared, "y" => shared }))).to eq('{"x":{"k":1},"y":{"k":1}}')
    end

    it "RT-J05 a set is refused so the app turns it into a list" do
      response = fresh
      error = serialization_error { response.json({ "tags" => Set[1, 2] }) }
      expect(error.path).to eq("$.tags")
      expect(rt.body_bytes(response)).to eq("")
    end

    it "RT-J06 a non string map key is refused" do
      expect(serialization_error { fresh.json({ 1 => "a" }) }.path).to eq("$")
      # A Symbol key is Ruby's spelling of a string key, not a non-string key.
      expect(rt.body_bytes(fresh.json({ a: 1 }))).to eq('{"a":1}')
    end

    it "RT-J07 the error path names the nested position" do
      error = serialization_error { fresh.json({ "users" => [{}, {}, { "balance" => Object.new }] }) }
      expect(error.path).to eq("$.users[2].balance")
      expect(error.message).to include("$.users[2].balance")
      expect(error.message).not_to include("#<Object")
    end

    it "RT-J02 nan and infinity are refused (builder)" do
      expect(serialization_error { fresh.json({ "x" => Float::NAN }) }.path).to eq("$.x")
      expect(serialization_error { fresh.json({ "x" => -Float::INFINITY }) }.path).to eq("$.x")
    end

    it "RT-J03 an unsafe integer is refused (builder)" do
      expect(serialization_error { fresh.json({ "n" => 9_007_199_254_740_992 }) }.path).to eq("$.n")
      expect(serialization_error { fresh.json({ "n" => -9_007_199_254_740_992 }) }.path).to eq("$.n")
      expect(rt.body_bytes(fresh.json({ "n" => 9_007_199_254_740_991 }))).to eq('{"n":9007199254740991}')
    end
  end

  describe "json types match the orm to_json" do
    it "RT-T01 a naive datetime is iso 8601 with a T" do
      expect(rt.body_bytes(fresh.json({ "at" => Time.new(2026, 12, 8, 10, 0, 0) })))
        .to eq('{"at":"2026-12-08T10:00:00"}')
    end

    it "RT-T02 a utc datetime carries Z" do
      expect(rt.body_bytes(fresh.json({ "at" => Time.utc(2026, 12, 8, 10, 0, 0) })))
        .to eq('{"at":"2026-12-08T10:00:00Z"}')
      # A value that carries another zone keeps it.
      expect(rt.body_bytes(fresh.json({ "at" => Time.new(2026, 12, 8, 10, 0, 0, "+02:00") })))
        .to eq('{"at":"2026-12-08T10:00:00+02:00"}')
      expect(rt.body_bytes(fresh.json({ "at" => DateTime.new(2026, 12, 8, 10, 0, 0) })))
        .to eq('{"at":"2026-12-08T10:00:00Z"}')
    end

    it "RT-T03 a fractional second appears only when non zero" do
      expect(rt.body_bytes(fresh.json({ "at" => Time.utc(2026, 12, 8, 10, 0, 0, 250_000) })))
        .to eq('{"at":"2026-12-08T10:00:00.25Z"}')
      expect(rt.body_bytes(fresh.json({ "at" => Time.utc(2026, 12, 8, 10, 0, 0, 0) })))
        .to eq('{"at":"2026-12-08T10:00:00Z"}')
    end

    it "RT-T04 a date is iso 8601" do
      expect(rt.body_bytes(fresh.json({ "d" => Date.new(2026, 12, 8) }))).to eq('{"d":"2026-12-08"}')
    end

    it "RT-T05 bytes inside a structure are base64" do
      expect(rt.body_bytes(fresh.json({ "b" => "hi".b }))).to eq('{"b":"aGk="}')
    end

    it "RT-T06 a uuid is its canonical string" do
      # Ruby has no UUID type: a UUID is a String already and passes unchanged.
      expect(rt.body_bytes(fresh.json({ "id" => "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11" })))
        .to eq('{"id":"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"}')
    end

    it "RT-T07 a decimal is its exact string" do
      # BigDecimal keeps no scale: BigDecimal("12.50") is 12.5, exactly.
      expect(rt.body_bytes(fresh.json({ "price" => BigDecimal("12.50") }))).to eq('{"price":"12.5"}')
      expect(rt.body_bytes(fresh.json({ "sum" => BigDecimal("0.1") + BigDecimal("0.2") }))).to eq('{"sum":"0.3"}')
      expect(rt.body_bytes(fresh.json({ "whole" => BigDecimal("12") }))).to eq('{"whole":"12"}')
    end

    it "RT-T08 a model returned whole matches its own to_json" do
      with_sqlite_model do |model, db|
        row = model.new(name: "Widget", created_at: Time.utc(2026, 12, 8, 10, 0, 0),
                        price: "12.50", payload: "\x00\xffhi".b)
        row.save
        loaded = model.find(row.id)
        expect(loaded.payload.encoding).to eq(Encoding::BINARY)

        body = rt.body_bytes(Tina4::Response.auto_detect(loaded, fresh))
        expect(body).to eq(loaded.to_json.b)
        decoded = JSON.parse(body)
        expect(decoded["payload"]).to eq(["\x00\xffhi".b].pack("m0"))
        expect(decoded["created_at"]).to eq("2026-12-08T10:00:00Z")

        # The same with native values assigned on the loaded model.
        loaded.created_at = Time.utc(2026, 12, 8, 10, 0, 0, 500_000)
        loaded.price = BigDecimal("12.50")
        body = rt.body_bytes(Tina4::Response.auto_detect(loaded, fresh))
        expect(body).to eq(loaded.to_json.b)
        expect(JSON.parse(body)).to include("created_at" => "2026-12-08T10:00:00.5Z", "price" => "12.5")
        expect(db).to be_a(Tina4::Database)
      end
    end
  end

  describe "recursive orm and results" do
    it "RT-R01 a list of models is a list of objects" do
      with_sqlite_model do |model, _db|
        model.new(name: "a").save
        model.new(name: "b").save
        decoded = JSON.parse(rt.body_bytes(fresh.json(model.all)))
        expect(decoded.length).to eq(2)
        decoded.each { |item| expect(item.keys).to eq(%w[id name created_at price payload]) }
        expect(decoded.map { |item| item["name"] }).to eq(%w[a b])
      end
    end

    it "RT-R02 a model nested in a map is normalised" do
      with_sqlite_model do |model, _db|
        model.new(name: "owner").save
        loaded = model.find(1)
        decoded = JSON.parse(rt.body_bytes(fresh.json({ "user" => loaded, "meta" => { "owner" => loaded } })))
        expect(decoded["user"]).to be_a(Hash)
        expect(decoded["meta"]["owner"]).to be_a(Hash)
        expect(decoded["meta"]["owner"]["name"]).to eq("owner")
      end
    end

    it "RT-R03 a database result nested in a list is its records" do
      with_sqlite_model do |model, db|
        model.new(name: "a").save
        model.new(name: "b").save
        result = db.fetch("select id, name from rt_items order by id")
        expect(result).to be_a(Tina4::DatabaseResult)
        decoded = JSON.parse(rt.body_bytes(fresh.json([result])))
        expect(decoded).to eq([[{ "id" => 1, "name" => "a" }, { "id" => 2, "name" => "b" }]])
      end
    end

    it "RT-R04 an application protocol value recurses" do
      value = Object.new
      def value.to_response_data
        { "when" => Time.new(2026, 12, 8, 10, 0, 0) }
      end
      expect(rt.body_bytes(fresh.json({ "x" => value }))).to eq('{"x":{"when":"2026-12-08T10:00:00"}}')
    end
  end

  describe "redirect contract" do
    it "RT-D01 the five redirect statuses are accepted" do
      [301, 302, 303, 307, 308].each do |code|
        response = fresh.redirect("/x", code)
        expect(response.status).to eq(code)
        headers = rt.rack_headers(response)
        expect(headers.find { |k, _| k.casecmp?("Location") }&.last).to eq("/x")
        expect(headers.keys.map(&:downcase)).not_to include("content-type")
        expect(rt.body_bytes(response)).to eq("")
      end
      expect(fresh.redirect("/x").status).to eq(302)
      expect(fresh.redirect("/x", status: 308).status).to eq(308)
    end

    it "RT-D02 any other redirect status is refused" do
      [200, 304].each do |code|
        response = fresh
        expect { response.redirect("/x", code) }.to raise_error(ArgumentError)
        expect(response.status).to eq(200)
        expect(response.header("Location")).to be_nil
      end
    end

    it "RT-D03 non ascii is percent encoded" do
      expect(fresh.redirect("/café?q=é").header("Location")).to eq("/caf%C3%A9?q=%C3%A9")
      expect(fresh.redirect("https://example.com/a?b=c#d").header("Location")).to eq("https://example.com/a?b=c#d")
    end

    it "RT-D04 surrounding whitespace or an empty location is refused" do
      [" /x", "/x ", "", "/a\tb", "/a b", "/x\r\nSet-Cookie: a=b"].each do |location|
        response = fresh
        expect { response.redirect(location) }.to raise_error(ArgumentError)
        expect(response.status).to eq(200)
        expect(response.header("Location")).to be_nil
      end
    end
  end

  describe "file delivery (real temp filesystem)" do
    around(:each) do |example|
      Dir.mktmpdir("tina4-rt-files") do |dir|
        @dir = File.realpath(dir)
        example.run
      end
    end

    it "RT-F01 a directory is 404" do
      response = fresh.file(@dir)
      expect(response.status).to eq(404)
      expect(rt.body_bytes(response)).to eq("File not found")
    end

    it "RT-F02 a missing file is 404" do
      response = fresh.file(File.join(@dir, "missing.txt"))
      expect(response.status).to eq(404)
      expect(rt.body_bytes(response)).to eq("File not found")
    end

    it "RT-F03 a fifo is 404 and the call does not block" do
      if rt.windows?
        # Windows has no named pipe in the filesystem: the fixture runs RT-F01 again.
        expect(fresh.file(@dir).status).to eq(404)
      else
        pipe = File.join(@dir, "pipe")
        File.mkfifo(pipe)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        response = Timeout.timeout(5) { fresh.file(pipe) }
        elapsed_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        expect(response.status).to eq(404)
        expect(elapsed_ms).to be < 1000
      end
    end

    it "RT-F04 a dot dot segment is 403 before opening" do
      Dir.mkdir(File.join(@dir, "downloads"))
      File.write(File.join(@dir, "secret.env"), "TOKEN=1")
      Dir.chdir(@dir) do
        response = fresh.file("downloads/../secret.env")
        expect(response.status).to eq(403)
        expect(rt.body_bytes(response)).not_to include("TOKEN")
        expect(fresh.file("downloads\\..\\secret.env").status).to eq(403)
      end
    end

    it "RT-F05 a symlink out of root is 403" do
      public_dir = File.join(@dir, "public")
      Dir.mkdir(public_dir)
      if rt.windows?
        # A file symlink needs Developer Mode on Windows; a directory junction
        # needs no privilege and resolves the same way, so public/link is a
        # junction to a directory outside the root.
        outside = File.join(@dir, "outside")
        Dir.mkdir(outside)
        File.write(File.join(outside, "secret.txt"), "secret")
        ok = system("cmd", "/c", "mklink", "/J", File.join(public_dir, "link").tr("/", "\\"),
                    outside.tr("/", "\\"), out: File::NULL)
        expect(ok).to be(true)
        target = "link/secret.txt"
      else
        File.write(File.join(@dir, "secret.txt"), "secret")
        File.symlink("../secret.txt", File.join(public_dir, "link"))
        target = "link"
      end
      begin
        response = fresh.file(target, root: public_dir)
        expect(response.status).to eq(403)
        expect(rt.body_bytes(response)).not_to include("secret")
        # A file really inside the root is served.
        File.write(File.join(public_dir, "ok.txt"), "fine")
        expect(rt.body_bytes(fresh.file("ok.txt", root: public_dir))).to eq("fine")
      ensure
        system("cmd", "/c", "rmdir", File.join(public_dir, "link").tr("/", "\\"), out: File::NULL) if rt.windows?
      end
    end

    it "RT-F06 an absolute path without root is served" do
      path = File.join(@dir, "outside.txt")
      File.write(path, "served")
      response = fresh.file(path)
      expect(response.status).to eq(200)
      expect(rt.body_bytes(response)).to eq("served")
      expect(rt.rack_headers(response)["content-length"]).to eq("6")
    end

    it "RT-F08 content type comes from the shared table" do
      expect(rt::MIME_TABLE.size).to be >= 30
      rt::MIME_TABLE.each do |ext, type|
        path = File.join(@dir, "file#{ext}")
        File.write(path, "x")
        expect(rt.content_type(fresh.file(path))).to eq(type), "#{ext} gave #{rt.content_type(fresh.file(path))}"
      end
      path = File.join(@dir, "UPPER.PNG")
      File.write(path, "x")
      expect(rt.content_type(fresh.file(path))).to eq("image/png")
      expect(rt.content_type(fresh.file(path, content_type: "text/x-custom"))).to eq("text/x-custom")
      expect { fresh.file(path, content_type: "bad\r\ntype") }.to raise_error(ArgumentError)
    end

    it "RT-F09 an unknown extension is octet stream" do
      File.write(File.join(@dir, "data.qqq"), "x")
      Dir.chdir(@dir) do
        expect(rt.content_type(fresh.file("data.qqq"))).to eq("application/octet-stream")
      end
    end

    it "RT-F10 download uses the basename" do
      Dir.mkdir(File.join(@dir, "dir"))
      File.write(File.join(@dir, "dir", "report.csv"), "a,b\n")
      Dir.chdir(@dir) do
        response = fresh.file("dir/report.csv", download: true)
        expect(rt.rack_headers(response)["content-disposition"]).to eq('attachment; filename="report.csv"')
        expect(rt.content_type(response)).to eq("text/csv; charset=utf-8")
        plain = fresh.file("dir/report.csv")
        expect(rt.rack_headers(plain).keys.map(&:downcase)).not_to include("content-disposition")
      end
    end

    it "RT-F11 a non ascii filename gets filename star" do
      path = File.join(@dir, "r.pdf")
      File.write(path, "%PDF")
      response = fresh.file(path, download: true, filename: "résumé.pdf")
      expect(rt.rack_headers(response)["content-disposition"])
        .to eq("attachment; filename=\"r_sum_.pdf\"; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf")
      quoted = fresh.file(path, download: true, filename: 'a"b.pdf')
      expect(rt.rack_headers(quoted)["content-disposition"]).to eq('attachment; filename="a\\"b.pdf"')
    end

    it "RT-F12 a filename with a separator or control is refused" do
      path = File.join(@dir, "r.pdf")
      File.write(path, "%PDF")
      ["a/b.pdf", "a\\b.pdf", "a\r\nb.pdf", "a\u0000b.pdf", ""].each do |name|
        response = fresh
        expect { response.file(path, download: true, filename: name) }.to raise_error(ArgumentError)
        expect(response.status).to eq(200)
        expect(rt.body_bytes(response)).to eq("")
      end
    end
  end

  describe "canonical surface" do
    it "RT-S01 every neutral operation exists" do
      response = fresh
      %i[status header add_header cookie json html text xml binary error redirect file send render stream].each do |name|
        expect(response).to respond_to(name), "Tina4::Response lacks #{name}"
      end
      expect(response).to respond_to(:headers)
      expect(response).to respond_to(:body)
    end

    it "RT-S02 file takes the six canonical arguments" do
      parameters = Tina4::Response.instance_method(:file).parameters
      expect(parameters.map(&:last)).to eq(%i[path status content_type download filename root])
      expect(parameters.first.first).to eq(:req)
    end

    it "RT-S03 ruby drops csv and add cors headers" do
      expect(fresh.respond_to?(:csv)).to be(false)
      expect(fresh.respond_to?(:add_cors_headers)).to be(false)
    end
  end

  it "carries every case the fixture lists" do
    source = File.read(__FILE__)
    ids = rt::FIXTURE["invariants"].flat_map { |inv| inv["cases"].map { |c| [c["id"], c["name"]] } }
    expect(ids.length).to eq(63)
    ids.each do |id, name|
      expect(source).to include("\"#{id} #{name}"), "#{id} (#{name}) has no example"
    end
  end

  # A real SQLite file, a real ORM subclass with a datetime, a decimal and a
  # blob column, created through the ORM's own DDL.
  def with_sqlite_model
    Dir.mktmpdir("tina4-rt-orm") do |dir|
      db = Tina4::Database.new("sqlite:///#{File.join(dir, 'rt.db')}")
      model = Class.new(Tina4::ORM) do
        table_name "rt_items"
        integer_field :id, primary_key: true, auto_increment: true
        string_field :name
        datetime_field :created_at
        decimal_field :price
        blob_field :payload
      end
      model.db = db
      model.create_table
      begin
        yield model, db
      ensure
        db.close
      end
    end
  end
end
