# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Two dispatch guarantees, proven on a REAL child server over REAL sockets.
#
# 1. response.stream sends binary chunks byte-for-byte (parity with the fix for
#    tina4-nodejs#228, where Buffer chunks were decoded to UTF-8 text and every
#    invalid byte arrived as U+FFFD).
#
# 2. A path parameter named like the handler's own request/response argument
#    (request, req, response, res) never replaces that argument (parity with
#    the fix for tina4-nodejs#233). The segment is still in request.params.
#
# NO MOCKS: the routes run in a real Tina4::WebServer child process.

require "spec_helper"
require "net/http"
require "json"
require_relative "support/shutdown_probe"

module StreamBinaryReservedArgsProbe
  module_function

  def write_app(dir)
    app_path = File.join(dir, "app.rb")
    File.write(app_path, <<~'RUBY'.sub("__GUARD__", ShutdownProbe.load_guard).sub("__DIR__", dir.inspect))
      __GUARD__
      PROJECT_DIR = __DIR__
      Tina4.initialize!(PROJECT_DIR)

      ALL_BYTES = (0...512).map { |i| i % 256 }.pack("C*")
      JPEG_HEAD = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x80, 0x9C, 0x00, 0x00].pack("C*")

      def describe_arg(value)
        return "string:#{value}" if value.is_a?(String)
        return "request" if value.is_a?(Tina4::Request)
        return "response" if value.is_a?(Tina4::Response)

        value.class.name
      end

      def pick_response(*values)
        values.find { |value| value.is_a?(Tina4::Response) } || raise("no Response among the handler arguments")
      end

      def param_of(request, name)
        request.is_a?(Tina4::Request) ? request.params[name] : nil
      end

      Tina4.get("/ping") { |_request, response| response.json({ pong: true }) }

      Tina4.get("/stream-binary/block") do |_request, response|
        response.stream(content_type: "application/octet-stream") do |out|
          out << JPEG_HEAD
          out << ALL_BYTES
        end
      end

      Tina4.get("/stream-binary/enumerator") do |_request, response|
        response.stream(Enumerator.new { |y| y << JPEG_HEAD; y << ALL_BYTES },
                        content_type: "application/octet-stream")
      end

      Tina4.get("/stream-binary/mixed") do |_request, response|
        response.stream(content_type: "application/octet-stream") do |out|
          out << "naïve "
          out << [0x00, 0xFF].pack("C*")
          out << " ✓"
        end
      end

      Tina4.get("/stream-binary/split-multibyte") do |_request, response|
        response.stream(content_type: "text/plain; charset=utf-8") do |out|
          out << "caf\xC3".b
          out << "\xA9".b
        end
      end

      Tina4.get("/rn/items/{request}") do |request, response|
        pick_response(request, response).json({ first: describe_arg(request), second: describe_arg(response),
                                                param: param_of(request, "request") })
      end

      Tina4.get("/rn/outs/{response}") do |request, response|
        pick_response(request, response).json({ first: describe_arg(request), second: describe_arg(response),
                                                param: param_of(request, "response") })
      end

      Tina4.get("/rn/short/{req}") do |req, res|
        pick_response(req, res).json({ first: describe_arg(req), second: describe_arg(res),
                                       param: param_of(req, "req") })
      end

      Tina4.get("/rn/shortres/{res}") do |req, res|
        pick_response(req, res).json({ first: describe_arg(req), second: describe_arg(res),
                                       param: param_of(req, "res") })
      end

      Tina4.get("/rn/things/{id}") do |request, id, response|
        pick_response(request, id, response).json({ first: describe_arg(request), id: id,
                                                    third: describe_arg(response) })
      end

      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1",
                                        port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
    app_path
  end

  def boot
    dir = SpecTmpdir.create("tina4-stream-binary-args")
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

  def get(port, path)
    Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 10) do |http|
      response = http.get(path)
      [response.code.to_i, response["content-type"].to_s, response.body.to_s.b]
    end
  end

  def get_json(port, path)
    status, _type, body = get(port, path)
    [status, JSON.parse(body.dup.force_encoding(Encoding::UTF_8))]
  rescue JSON::ParserError
    [status, body[0, 200]]
  end
end

RSpec.describe "stream binary chunks and reserved handler argument names (real server)" do
  all_bytes = (0...512).map { |i| i % 256 }.pack("C*")
  jpeg_head = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x80, 0x9C, 0x00, 0x00].pack("C*")

  before(:all) { @server = StreamBinaryReservedArgsProbe.boot }
  after(:all) { @server&.destroy! }

  def fetch(path)
    StreamBinaryReservedArgsProbe.get(@server.port, path)
  end

  def fetch_json(path)
    StreamBinaryReservedArgsProbe.get_json(@server.port, path)
  end

  describe "response.stream" do
    it "sends block-yielded binary chunks byte-for-byte" do
      status, content_type, body = fetch("/stream-binary/block")
      expect(status).to eq(200)
      expect(content_type).to eq("application/octet-stream")
      expect(body).to eq(jpeg_head + all_bytes)
    end

    it "sends enumerator-yielded binary chunks byte-for-byte" do
      _status, _type, body = fetch("/stream-binary/enumerator")
      expect(body).to eq(jpeg_head + all_bytes)
    end

    it "sends UTF-8 text and raw bytes intact in one stream" do
      _status, _type, body = fetch("/stream-binary/mixed")
      expect(body).to eq("naïve ".b + [0x00, 0xFF].pack("C*") + " ✓".b)
    end

    it "keeps a multibyte character split across two chunks intact" do
      _status, _type, body = fetch("/stream-binary/split-multibyte")
      expect(body).to eq("café".b)
    end
  end

  describe "a path parameter named like a handler argument" do
    {
      "/rn/items/abc" => "abc",
      "/rn/outs/xyz" => "xyz",
      "/rn/short/s1" => "s1",
      "/rn/shortres/r1" => "r1"
    }.each do |path, param|
      it "does not replace the request/response arguments on #{path}" do
        status, body = fetch_json(path)
        expect(status).to eq(200), body.inspect
        expect(body).to eq({ "first" => "request", "second" => "response", "param" => param })
      end
    end

    it "still binds an ordinary path parameter by name in the middle" do
      status, body = fetch_json("/rn/things/42")
      expect(status).to eq(200), body.inspect
      expect(body).to eq({ "first" => "request", "id" => "42", "third" => "response" })
    end
  end
end
