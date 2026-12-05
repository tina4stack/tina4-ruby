# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Medium security finding F5 — the configured Authorization token must never be
# sent to a host other than the client's configured base origin.
#
# A path that resolves to an off-origin host (e.g. the userinfo trick
# "@evil:port/x", which URI.parse resolves to host evil) previously reused the
# base client's Authorization header, leaking a bearer token to an attacker-
# chosen host. The cross-origin strip already existed for REDIRECT following;
# this pins it for the initial request target too. Only same-origin requests
# carry the token. Case names match the sibling regressions in
# tina4-nodejs/test/apiCrossOriginToken.test.ts,
# tina4-python/tests/test_api_cross_origin_token.py and
# tina4-php/tests/ApiCrossOriginTokenTest.php.
#
# Two REAL loopback TCP servers (two origins). No mocks.
require "spec_helper"
require "socket"

RSpec.describe "API cross-origin token leak (F5)" do
  # Minimal recording server: captures the headers of the last request it saw.
  class TokenRecordingServer
    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @headers = {}
      @running = true
      @thread = Thread.new { serve_loop }
    end

    def port = @server.addr[1]
    def base_url = "http://127.0.0.1:#{port}"
    def last_headers = @headers
    def last_path = @path

    def stop
      @running = false
      @server.close unless @server.closed?
      @thread.join(1) if @thread&.alive?
      @thread.kill if @thread&.alive?
    rescue StandardError
      nil
    end

    private

    def serve_loop
      while @running
        begin
          client = @server.accept
          headers = {}
          request_line = client.gets
          while (line = client.gets) && line != "\r\n"
            key, _, value = line.partition(":")
            headers[key.strip.downcase] = value.strip
          end
          client.read(headers.fetch("content-length", "0").to_i)
          @headers = headers unless request_line.nil?
          @path = request_line.to_s.split[1]
          target = @path.to_s[%r{\A/redirect\?to=(.+)\z}, 1]
          if target
            client.write("HTTP/1.1 302 Found\r\nLocation: #{URI.decode_www_form_component(target)}\r\n" \
                         "Content-Length: 0\r\nConnection: close\r\n\r\n")
            client.close
            next
          end
          body = '{"ok":true}'
          client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" \
                       "Set-Cookie: session=synthetic-cookie; Path=/\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          client.close
        rescue StandardError
          nil
        end
      end
    end
  end

  it "absolute off-origin path does not leak the Authorization token" do
    base = TokenRecordingServer.new
    evil = TokenRecordingServer.new
    begin
      api = Tina4::API.new(base.base_url)
      api.set_bearer_token("SECRET-TOKEN")
      api.get("#{evil.base_url}/steal")
      expect(evil.last_path).to eq("/steal")
      expect(evil.last_headers).not_to have_key("authorization")
    ensure
      base.stop
      evil.stop
    end
  end

  it "same-origin request still carries the Authorization token" do
    base = TokenRecordingServer.new
    begin
      api = Tina4::API.new(base.base_url)
      api.set_bearer_token("SECRET-TOKEN")
      api.get("/me")
      expect(base.last_headers["authorization"]).to eq("Bearer SECRET-TOKEN")
    ensure
      base.stop
    end
  end
  # An absolute URL is used as it is, never joined to the base URL (the same as
  # tina4-python, tina4-php and tina4-nodejs); any other path joins the base
  # with one "/", so a path can never name another host.
  it "an absolute URL is used as it is, not joined to the base URL" do
    base = TokenRecordingServer.new
    other = TokenRecordingServer.new
    begin
      api = Tina4::API.new(base.base_url)
      expect(api.get("#{other.base_url}/absolute").status).to eq(200)
      expect(other.last_path).to eq("/absolute")
      expect(base.last_path).to be_nil
    ensure
      base.stop
      other.stop
    end
  end

  it "a path starting with http is relative to the base url" do
    base = TokenRecordingServer.new
    begin
      api = Tina4::API.new(base.base_url)
      expect(api.get("httpbin/echo").status).to eq(200)
      expect(base.last_path).to eq("/httpbin/echo")
    ensure
      base.stop
    end
  end

  it "a relative path joins the base URL with exactly one slash" do
    base = TokenRecordingServer.new
    other = TokenRecordingServer.new
    begin
      api = Tina4::API.new("#{base.base_url}/")
      expect(api.get("users").status).to eq(200)
      expect(base.last_path).to eq("/users")
      expect(api.get("//users").status).to eq(200)
      expect(base.last_path).to eq("/users")
      expect(api.get("@127.0.0.1:#{other.port}/probe").status).to eq(200)
      expect(base.last_path).to eq("/@127.0.0.1:#{other.port}/probe")
      expect(other.last_path).to be_nil
    ensure
      base.stop
      other.stop
    end
  end

  [:get, :post, :upload, :download, :stream].each do |mode|
    [false, true].each do |off_origin|
      it "final target credentials on every http path (#{mode}, off_origin=#{off_origin})" do
        base = TokenRecordingServer.new
        other = TokenRecordingServer.new
        begin
          api = Tina4::API.new(base.base_url, headers: {"aUtHoRiZaTiOn" => "Bearer configured", "cOoKiE" => "manual=value"}, cookies: true)
          expect(api.get("/seed").status).to eq(200)
          target = off_origin ? other : base
          path = off_origin ? "#{other.base_url}/probe" : "/probe"
          Dir.mktmpdir do |dir|
            result = case mode
                     when :get then api.get(path)
                     when :post then api.post(path, body: {hello: "world"})
                     when :upload
                       file = File.join(dir, "upload.txt"); File.write(file, "upload")
                       api.upload(path, file_path: file)
                     when :download then api.download(path, dest_path: File.join(dir, "download.txt"))
                     else
                       chunks = api.stream_bytes(path, headers: {"Authorization" => "Bearer stream", "Cookie" => "stream=value"}).to_a
                       expect(chunks.join).not_to be_empty
                       nil
                     end
            expect(result.status).to eq(200) if result
          end
          expect(target.last_headers.key?("authorization")).to eq(!off_origin)
          expect(target.last_headers.key?("cookie")).to eq(!off_origin)
        ensure
          base.stop; other.stop
        end
      end
    end
  end

  # A configured header can carry a credential under any name. It is bound to
  # the base origin exactly like the token: never to a target on another origin,
  # never onto a cross-origin redirect hop.
  def redirect_to(url) = "/redirect?to=#{URI.encode_www_form_component(url)}"

  [:ctor, :add_headers].each do |how|
    it "configured header stays off an off-origin target (#{how})" do
      base = TokenRecordingServer.new
      other = TokenRecordingServer.new
      begin
        api = how == :ctor ? Tina4::API.new(base.base_url, headers: { "X-Api-Key" => "synthetic-key" }) : Tina4::API.new(base.base_url)
        api.add_headers("X-Api-Key" => "synthetic-key") if how == :add_headers
        expect(api.get("#{other.base_url}/probe").status).to eq(200)
        expect(other.last_path).to eq("/probe")
        expect(other.last_headers).not_to have_key("x-api-key")
        api.get("/probe")
        expect(base.last_headers["x-api-key"]).to eq("synthetic-key")
      ensure
        base.stop
        other.stop
      end
    end
  end

  it "configured and per-call headers stay off a cross-origin redirect" do
    base = TokenRecordingServer.new
    other = TokenRecordingServer.new
    begin
      api = Tina4::API.new(base.base_url, headers: { "X-Api-Key" => "synthetic-key", "Accept" => "text/plain" })
      expect(api.get(redirect_to("#{other.base_url}/landed")).status).to eq(200)
      expect(other.last_headers).not_to have_key("x-api-key")
      expect(other.last_headers["accept"]).to eq("text/plain")

      api.upload(redirect_to("#{other.base_url}/uploaded"), file_bytes: "x", filename: "x.txt",
                                                            headers: { "X-Upload-Token" => "synthetic-call" })
      expect(other.last_path).to eq("/uploaded")
      expect(other.last_headers).not_to have_key("x-upload-token")

      api.get(redirect_to("#{base.base_url}/landed"))
      expect(base.last_headers["x-api-key"]).to eq("synthetic-key")
    ensure
      base.stop
      other.stop
    end
  end

  it "baseless client sends a configured header only to the URL it names" do
    named = TokenRecordingServer.new
    other = TokenRecordingServer.new
    begin
      api = Tina4::API.new("", headers: { "X-Api-Key" => "synthetic-key" })
      api.get("#{named.base_url}/probe")
      expect(named.last_headers["x-api-key"]).to eq("synthetic-key")
      api.get("#{named.base_url}#{redirect_to("#{other.base_url}/landed")}")
      expect(other.last_path).to eq("/landed")
      expect(other.last_headers).not_to have_key("x-api-key")
    ensure
      named.stop
      other.stop
    end
  end

  # A client built without a base URL has no origin to bind its Authorization
  # header to, so it goes to the URL each call names - the same rule as its
  # configured headers. A redirect to another origin still drops it.
  it "a client without a base url sends its authorization header" do
    target = TokenRecordingServer.new
    begin
      api = Tina4::API.new("", bearer_token: "SECRET-TOKEN")
      expect(api.get("#{target.base_url}/me").status).to eq(200)
      expect(target.last_headers["authorization"]).to eq("Bearer SECRET-TOKEN")
    ensure
      target.stop
    end
  end

  it "a client without a base url drops it on a cross origin redirect" do
    first = TokenRecordingServer.new
    second = TokenRecordingServer.new
    begin
      api = Tina4::API.new("", bearer_token: "SECRET-TOKEN")
      hop = "#{first.base_url}/redirect?to=#{URI.encode_www_form_component("#{second.base_url}/landing")}"
      expect(api.get(hop).status).to eq(200)
      expect(first.last_headers["authorization"]).to eq("Bearer SECRET-TOKEN")
      expect(second.last_path).to eq("/landing")
      expect(second.last_headers).not_to have_key("authorization")
    ensure
      first.stop
      second.stop
    end
  end
end
