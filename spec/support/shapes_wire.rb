# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# A real Tina4 app on the built-in server, spoken to in raw bytes (feature 143).
#
# The shapes specs (spec/shapes_contract_spec.rb, the AC-1 recording in
# spec/shapes_no_shape_unchanged_spec.rb and spec/request_body_deep_json_spec.rb)
# each boot a throwaway app in its own process group and talk to it over a
# real loopback socket. The response is read off the socket as sent: the
# status, every header line in the order the server wrote it, and the body
# bytes. Nothing here may need the shapes module, because the AC-1 spec runs
# this same file on the release before shapes to make its recording.

require "socket"
require "json"
require "rbconfig"
require_relative "shutdown_probe"
require_relative "process_group"
require_relative "spec_tmpdir"

module ShapesWire
  module_function

  # Boot +routes+ (Ruby source that registers the app's routes) on the
  # built-in server. Returns a ShutdownProbe::Server serving +ready_path+.
  def boot(routes, ready_path:, env: {}, prefix: "shapes-rb")
    dir = SpecTmpdir.create(prefix)
    port = ShutdownProbe.free_port_with_ai_port
    app_path = File.join(dir, "app.rb")
    File.write(app_path, <<~RUBY)
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      Tina4.initialize!(PROJECT_DIR)

      #{routes}

      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1",
                                        port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      { "TINA4_OVERRIDE_CLIENT" => "true", "PROBE_PORT" => port.to_s, "TINA4_SUPPRESS" => "true" }.merge(env)
    )
    pid = Process.spawn(child_env, RbConfig.ruby, app_path,
                        chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!(ready_path)
  end

  # The body and Content-Type a fixture request describes: `json` is
  # serialised, `raw` is sent byte for byte with its `content_type`, and
  # `nested_list_depth` N is N "[" then N "]" as JSON.
  def payload(request)
    request ||= {}
    if request.key?("json")
      [JSON.generate(request["json"]), "application/json"]
    elsif request.key?("raw")
      [request["raw"], request["content_type"]]
    elsif request.key?("nested_list_depth")
      depth = request["nested_list_depth"]
      [("[" * depth) + ("]" * depth), "application/json"]
    end
  end

  # One request on its own connection. Returns
  # { status:, headers: [[lower-case name, value], ...], body: bytes }.
  def send_request(port, method, path, request = nil, headers: {}, timeout: 60)
    body, content_type = payload(request)
    lines = ["#{method} #{path} HTTP/1.1", "Host: 127.0.0.1:#{port}", "Accept: application/json",
             "Connection: close"]
    headers.each { |name, value| lines << "#{name}: #{value}" }
    unless body.nil?
      lines << "Content-Type: #{content_type}"
      lines << "Content-Length: #{body.bytesize}"
    end
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    begin
      sock.write("#{lines.join("\r\n")}\r\n\r\n".b + body.to_s.b)
      parse(read_all(sock, timeout))
    ensure
      sock.close
    end
  end

  def read_all(sock, timeout)
    buffer = +"".b
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise "no complete response within #{timeout}s (got #{buffer.bytesize} bytes)" if remaining <= 0
      break unless sock.wait_readable(remaining)

      buffer << sock.readpartial(65_536)
    end
    buffer
  rescue EOFError, Errno::ECONNRESET
    buffer
  end

  def parse(raw)
    head, body = raw.split("\r\n\r\n".b, 2)
    raise "the server closed the connection without an answer" if head.nil? || head.empty?

    lines = head.split("\r\n")
    status = lines.first.split(" ")[1].to_i
    headers = lines.drop(1).map do |line|
      name, value = line.split(":", 2)
      [name.downcase, value.to_s.strip]
    end
    { status: status, headers: headers, body: body.to_s }
  end

  def json(answer)
    JSON.parse(answer[:body].dup.force_encoding(Encoding::UTF_8))
  end
end
