# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# A client leaving a streamed (SSE) response, on a REAL server.
#
# A browser closing a tab is the normal end of an event stream, so it is logged
# at DEBUG as "SSE/stream client disconnected", exactly as tina4-python does
# (tina4_python/core/server.py, _send_stream_response). Only a source that
# really raises is an ERROR "SSE/stream source error".
#
# The built-in server reports a dead socket as Tina4::HttpServer::ClientGone,
# which Response#stream_body used to catch as a generic StandardError and log as
# an ERROR "source error" - every closed tab put an error in the log.
#
# NO MOCKS. Each example boots a real child server (the built-in
# Tina4::WebServer, then Puma), opens the stream over a real TCP socket, reads
# the first event and closes the socket. What is asserted comes from the
# generator itself (it writes its progress to a file) and from the level field
# of the server's real JSON log.

require "spec_helper"
require "socket"
require "json"
require_relative "support/shutdown_probe"

module SseClientGoneProbe
  Server = ShutdownProbe::Server

  module_function

  def write_app(dir, server)
    start = if server == :puma
              "abort(\"puma is not installed: it is a development dependency\") unless Tina4.puma_available?\n" \
                "Tina4.start_puma_server(application, host: \"127.0.0.1\", port: Integer(ENV.fetch(\"PROBE_PORT\")))"
            else
              "Tina4::WebServer.new(application, host: \"127.0.0.1\", port: Integer(ENV.fetch(\"PROBE_PORT\"))).start"
            end
    app_path = File.join(dir, "app.rb")
    File.write(app_path, <<~RUBY)
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      EVENTS = File.join(PROJECT_DIR, "events.txt")
      def note(line)
        File.open(EVENTS, "a") { |file| file.puts(line) }
      end
      Tina4.initialize!(PROJECT_DIR)

      Tina4.get("/ping") { |_request, response| response.json({ pong: true }) }

      # Ticks for as long as anyone is listening.
      Tina4.get("/sse/ticks") do |_request, response|
        response.stream do |out|
          count = 0
          begin
            loop do
              count += 1
              note("tick \#{count}")
              out << "data: tick \#{count}\\n\\n"
              sleep 0.05
            end
          ensure
            note("ticks closed")
          end
        end
      end

      # One event, then the source itself fails.
      Tina4.get("/sse/boom") do |_request, response|
        response.stream do |out|
          out << "data: one\\n\\n"
          raise ArgumentError, "generator blew up"
        end
      end

      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      #{start}
    RUBY
    app_path
  end

  def boot(server)
    dir = SpecTmpdir.create("tina4-sse-client-gone")
    port = ShutdownProbe.free_port # TINA4_NO_AI_PORT: no port + 1000 is opened
    app_path = write_app(dir, server)
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      { "TINA4_OVERRIDE_CLIENT" => "true", "PROBE_PORT" => port.to_s, "TINA4_SUPPRESS" => "true",
        "TINA4_LOG_LEVEL" => "DEBUG", "TINA4_LOG_FORMAT" => "json", "TINA4_LOG_OUTPUT" => "stdout" }
    )
    pid = spawn(child_env, RbConfig.ruby, app_path,
                chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    Server.new(pid, port, dir, log_path).wait_until_serving!("/ping")
  end

  # GET the stream over a real socket and read up to the end of the first event.
  def open_stream(server, path)
    sock = Socket.tcp("127.0.0.1", server.port, connect_timeout: 5)
    sock.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n")
    buffer = +"".b
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until buffer.include?("\n\n") && buffer.include?("\r\n\r\n") && buffer.split("\r\n\r\n", 2).last.include?("\n\n")
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise "no first event within 10s: #{buffer.inspect}" if remaining <= 0 || !sock.wait_readable(remaining)

      buffer << sock.readpartial(65_536)
    end
    [sock, buffer]
  end

  def events(server)
    path = File.join(server.dir, "events.txt")
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def records(server, prefix)
    server.log.each_line.filter_map do |line|
      next unless line.start_with?("{")

      record = JSON.parse(line) rescue nil
      record if record && record["message"].to_s.start_with?(prefix)
    end
  end

  def wait_for(timeout = 10)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
    true
  end
end

RSpec.describe "SSE client leaving, on a real server" do
  include SseClientGoneProbe

  %i[builtin puma].each do |server_kind|
    context "on #{server_kind}" do
      before { @server = SseClientGoneProbe.boot(server_kind) }
      after { @server&.destroy! }

      it "logs a client closing the stream at DEBUG, never as a source error" do
        sock, buffer = SseClientGoneProbe.open_stream(@server, "/sse/ticks")
        expect(buffer).to include("data: tick 1\n\n")
        sock.close

        expect(SseClientGoneProbe.wait_for { SseClientGoneProbe.events(@server).include?("ticks closed") })
          .to be(true), "the stream never ended after the client left:\n#{@server.log[-2000..]}"
        expect(SseClientGoneProbe.wait_for { SseClientGoneProbe.records(@server, "SSE/stream client disconnected").any? })
          .to be(true), "no client-disconnected line in the server log:\n#{@server.log[-2000..]}"

        levels = SseClientGoneProbe.records(@server, "SSE/stream client disconnected").map { |r| r["level"] }.uniq
        expect(levels).to eq(["DEBUG"])
        expect(SseClientGoneProbe.records(@server, "SSE/stream source error")).to eq([])

        # ...and the source really stopped: nothing ticks after the close.
        closed_at = SseClientGoneProbe.events(@server).index("ticks closed")
        sleep 0.5
        expect(SseClientGoneProbe.events(@server)[(closed_at + 1)..]).to eq([])
        expect(@server.get("/ping")&.first).to eq(200)
      end

      it "treats a RESET connection as a normal leave, whatever the OS calls it" do
        sock, buffer = SseClientGoneProbe.open_stream(@server, "/sse/ticks")
        expect(buffer).to include("data: tick 1\n\n")
        # SO_LINGER 0: the kernel sends an RST, so the server's next write fails
        # with ECONNRESET / ECONNABORTED (WinError 10054 / 10053 on Windows),
        # not EPIPE - a client leaving all the same.
        sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
        sock.close

        expect(SseClientGoneProbe.wait_for { SseClientGoneProbe.events(@server).include?("ticks closed") })
          .to be(true), "the stream never ended after the reset:\n#{@server.log[-2000..]}"
        expect(SseClientGoneProbe.wait_for { SseClientGoneProbe.records(@server, "SSE/stream client disconnected").any? })
          .to be(true), "no client-disconnected line in the server log:\n#{@server.log[-2000..]}"
        levels = SseClientGoneProbe.records(@server, "SSE/stream client disconnected").map { |r| r["level"] }.uniq
        expect(levels).to eq(["DEBUG"])
        errors = SseClientGoneProbe.records(@server, "").select { |r| %w[ERROR CRITICAL].include?(r["level"]) }
        expect(errors).to eq([])
        expect(@server.get("/ping")&.first).to eq(200)
      end

      it "still logs a source that raises as an ERROR source error" do
        sock, buffer = SseClientGoneProbe.open_stream(@server, "/sse/boom")
        expect(buffer).to include("data: one\n\n")
        sock.close

        expect(SseClientGoneProbe.wait_for { SseClientGoneProbe.records(@server, "SSE/stream source error").any? })
          .to be(true), "no source-error line in the server log:\n#{@server.log[-2000..]}"
        errors = SseClientGoneProbe.records(@server, "SSE/stream source error")
        expect(errors.map { |r| r["level"] }).to eq(["ERROR"])
        expect(errors.first["message"]).to include("generator blew up")
        expect(@server.get("/ping")&.first).to eq(200)
      end
    end
  end
end
