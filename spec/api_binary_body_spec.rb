# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The buffered API verbs keep a binary response body byte-for-byte, with its
# status and headers (ADR-0109, parity with the fix for tina4-nodejs#234).
#
# Ruby already did this (Net::HTTP bodies are byte strings and the client
# never transcodes them); Python and Node decoded the body and replaced every
# invalid UTF-8 byte with U+FFFD. This spec pins the shared contract here so a
# future "decode the body" change cannot regress it silently.
#
# NO MOCKS: every example is a real round trip to a real loopback TCPServer.

require "spec_helper"
require "socket"
require "json"

class BinaryBodyServer
  ALL_BYTES = (0...512).map { |i| i % 256 }.pack("C*")
  IMAGE = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x80, 0x9C, 0x00, 0x00].pack("C*") + ALL_BYTES
  TEXT = "café ✓ a\u0000b"
  MISSING = "\xFF\xFE\x00gone".b

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { loop { handle(@server.accept) } rescue nil }
  end

  def base_url
    "http://127.0.0.1:#{@server.addr[1]}"
  end

  def stop
    @server.close
    @thread.join(1)
    @thread.kill if @thread.alive?
  end

  private

  def handle(client)
    method, path, = client.gets.to_s.split(" ")
    headers = {}
    while (line = client.gets) && line != "\r\n"
      key, _sep, value = line.partition(":")
      headers[key.strip.downcase] = value.strip
    end
    body = client.read(headers["content-length"].to_i).to_s.b

    status, type, payload =
      if method == "POST" then [200, "application/octet-stream", body]
      elsif path == "/photo.jpg" then [200, "image/jpeg", IMAGE]
      elsif path == "/text" then [200, "text/plain; charset=utf-8", TEXT.b]
      elsif path == "/json" then [200, "application/json", JSON.generate({ name: "café" }).b]
      elsif path == "/missing.bin" then [404, "application/octet-stream", MISSING]
      else [404, "text/plain", "not found".b]
      end
    client.write("HTTP/1.1 #{status} X\r\nContent-Type: #{type}\r\n" \
                 "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n".b)
    client.write(payload)
  ensure
    client&.close
  end
end

RSpec.describe "Tina4::API buffered verbs keep a binary body (real server)" do
  before(:all) { @server = BinaryBodyServer.new }
  after(:all) { @server&.stop }

  let(:api) { Tina4::API.new(@server.base_url) }

  it "returns the exact bytes of a binary body with the status and headers" do
    result = api.get("/photo.jpg")
    expect(result.error).to be_nil
    expect(result.status).to eq(200)
    expect(Array(result.headers["content-type"]).first).to eq("image/jpeg")
    expect(result.body.b).to eq(BinaryBodyServer::IMAGE)
  end

  it "round-trips a binary request body through send_request" do
    result = api.send_request("POST", "/echo", body: BinaryBodyServer::IMAGE,
                                               content_type: "application/octet-stream")
    expect(result.status).to eq(200)
    expect(result.body.b).to eq(BinaryBodyServer::IMAGE)
  end

  it "keeps a binary error body as bytes too" do
    result = api.get("/missing.bin")
    expect(result.status).to eq(404)
    expect(result.body.b).to eq(BinaryBodyServer::MISSING)
  end

  it "still returns UTF-8 text unchanged" do
    expect(api.get("/text").body.dup.force_encoding(Encoding::UTF_8)).to eq(BinaryBodyServer::TEXT)
  end

  it "still parses a JSON body through #json" do
    expect(api.get("/json").json).to eq({ "name" => "café" })
  end
end
