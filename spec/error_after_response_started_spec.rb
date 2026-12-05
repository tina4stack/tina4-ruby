# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# An error raised after the response has started is logged and the response
# ended; the server goes on answering.
#
# A streamed body starts once the handler returns, so the error that can arrive
# after the status line and headers are on the wire is the stream's own source
# raising (block or enumerator form). It must be logged, end the response
# cleanly - no 500 page, no second status line - and leave the server serving.
# Parity with tina4-nodejs, where a handler that raises after starting its
# stream is handled the same way.
#
# NO MOCKS: a real Tina4::WebServer child, raw sockets, the child's own log.

require "spec_helper"
require "socket"
require_relative "support/shutdown_probe"

module ErrorAfterStartProbe
  module_function

  def write_app(dir)
    app_path = File.join(dir, "app.rb")
    File.write(app_path, <<~'RUBY'.sub("__GUARD__", ShutdownProbe.load_guard).sub("__DIR__", dir.inspect))
      __GUARD__
      PROJECT_DIR = __DIR__
      Tina4.initialize!(PROJECT_DIR)

      Tina4.get("/ping") { |_request, response| response.json({ pong: true }) }

      Tina4.get("/started/block-source-error") do |_request, response|
        response.stream(content_type: "text/event-stream") do |out|
          out << "data: first\n\n"
          sleep 0.1
          raise "source failed after the response started (block)"
        end
      end

      Tina4.get("/started/enumerator-source-error") do |_request, response|
        source = Enumerator.new do |y|
          y << "partial body"
          raise "source failed after the response started (enumerator)"
        end
        response.stream(source, content_type: "text/plain")
      end

      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1",
                                        port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
    app_path
  end

  def boot
    dir = SpecTmpdir.create("tina4-error-after-start")
    port = ShutdownProbe.free_port
    app_path = write_app(dir)
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      { "TINA4_OVERRIDE_CLIENT" => "true", "PROBE_PORT" => port.to_s, "TINA4_SUPPRESS" => "true" }
    )
    pid = spawn(child_env, RbConfig.ruby, app_path,
                chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!("/ping")
  end

  def complete?(raw)
    head, body = raw.split("\r\n\r\n", 2)
    return false if body.nil?

    lower = head.downcase
    return raw.end_with?("\r\n0\r\n\r\n") if lower.include?("transfer-encoding: chunked")

    length = lower[/content-length:\s*(\d+)/, 1]
    !length.nil? && body.bytesize >= length.to_i
  end

  # Raw GET; returns [raw, ended] - ended when the response arrived complete or
  # the server closed the connection after it.
  def raw_get(port, path, timeout: 5)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    sock.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n")
    raw = +"".b
    closed = false
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until complete?(raw)
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if remaining <= 0 || !sock.wait_readable(remaining)

      begin
        raw << sock.readpartial(65_536)
      rescue EOFError, Errno::ECONNRESET
        closed = true
        break
      end
    end
    [raw, complete?(raw) || closed]
  ensure
    sock&.close
  end
end

RSpec.describe "an error after the response has started (real server)" do
  before(:all) { @server = ErrorAfterStartProbe.boot }
  after(:all) { @server&.destroy! }

  {
    "/started/block-source-error" => ["data: first", "source failed after the response started (block)"],
    "/started/enumerator-source-error" => ["partial body", "source failed after the response started (enumerator)"]
  }.each do |path, (first, message)|
    it "is logged and the response ended on #{path}" do
      raw, ended = ErrorAfterStartProbe.raw_get(@server.port, path)

      expect(raw).to start_with("HTTP/1.1 200")
      expect(raw).to include(first)
      expect(raw).not_to include("HTTP/1.1 500")
      expect(raw).not_to include("Internal Server Error")
      expect(ended).to be(true), "the response must end, not hang"

      after_raw, = ErrorAfterStartProbe.raw_get(@server.port, "/ping")
      expect(after_raw).to start_with("HTTP/1.1 200"), "the server must answer the next request"

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      sleep 0.05 until @server.log.include?(message) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      expect(@server.log).to include(message), "the error must be logged"
    end
  end
end
