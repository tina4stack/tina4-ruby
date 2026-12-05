# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# SSO configured while the identity provider cannot be reached, the same rule
# in all four frameworks:
#
#   * Start-up: a configuration error, or a discovery document that is wrong
#     (another issuer), still stops the start. A provider that merely cannot be
#     reached logs one warning and the application serves.
#   * Ordinary routes never contact the provider.
#   * The SSO routes fetch discovery when first used; when that fails they
#     answer 503 SSO_PROVIDER_UNAVAILABLE, and the fetch is retried at most
#     once per 60 seconds. Signing out still ends the local session and
#     returns to the application.
#
# Before, Tina4.initialize! raised while the provider was down, so the
# application could not start at all. NO DOUBLES: a real discovery endpoint on a
# real loopback socket (stopped and started on the same port), a REAL child
# process booted through Tina4.run!, real HTTP.
require "spec_helper"
require "json"
require "net/http"
require "rbconfig"
require "socket"
require "tmpdir"
require "fileutils"

RSpec.describe "SSO while the identity provider is unreachable" do
  # A real discovery endpoint on a fixed loopback port that can go down and come back.
  class UnreachableSpecProvider
    attr_reader :port, :hits

    def initialize(port, published_issuer = nil)
      @port = port
      @published_issuer = published_issuer
      @hits = 0
    end

    def issuer
      "http://127.0.0.1:#{@port}"
    end

    def start
      @server = TCPServer.new("127.0.0.1", @port)
      @thread = Thread.new do
        loop do
          client = @server.accept
          serve(client)
        rescue IOError, SystemCallError
          break
        end
      end
      self
    end

    def stop
      @server&.close
      @thread&.join(5)
      @server = nil
    end

    private

    def serve(client)
      request_line = client.gets.to_s
      while (line = client.gets) && line != "\r\n"; end
      if request_line.start_with?("GET /.well-known/openid-configuration ")
        @hits += 1
        body = JSON.generate("issuer" => @published_issuer || issuer, "authorization_endpoint" => "#{issuer}/authorize",
                             "token_endpoint" => "#{issuer}/token", "introspection_endpoint" => "#{issuer}/introspect")
        client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                     "Connection: close\r\n\r\n#{body}")
      else
        client.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      end
    ensure
      client.close
    end
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def boot_env(provider, app_port)
    {
      "TINA4_DEBUG" => "false", "TINA4_NO_BROWSER" => "true", "TINA4_OVERRIDE_CLIENT" => "true",
      "TINA4_NO_AI_PORT" => "true", "TINA4_SUPPRESS" => "true", "TINA4_LOG_LEVEL" => "INFO",
      "TINA4_SECRET" => "sso-unreachable-secret-0123456789abcdef",
      "TINA4_SSO_ISSUER" => provider.issuer, "TINA4_SSO_CLIENT_ID" => "tina4-app",
      "TINA4_SSO_CLIENT_SECRET" => "tina4-secret",
      "TINA4_SSO_REDIRECT_URI" => "http://127.0.0.1:#{app_port}/auth/callback",
    }
  end

  def boot(provider)
    app_port = free_port
    log = File.join(@dir, "server-#{app_port}.log")
    # Unbuffered, so the log can be read while the server is still running.
    script = "$stdout.sync = true; require 'tina4'; Tina4.run!(#{@dir.inspect}, port: #{app_port}, host: '127.0.0.1', no_browser: true)"
    @pid = Process.spawn(boot_env(provider, app_port), RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script,
                         chdir: @dir, out: log, err: %i[child out])
    deadline = Time.now + 30
    loop do
      return [app_port, log] if get(app_port, "/hello").code.to_i == 200
    rescue Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EADDRNOTAVAIL, EOFError, Net::ReadTimeout
      raise "the application never served on #{app_port}:\n#{File.read(log)}" if Time.now > deadline ||
                                                                                 Process.wait(@pid, Process::WNOHANG)

      sleep 0.1
    end
  end

  def get(port, path)
    Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 20) { |http| http.get(path) }
  end

  before(:each) do
    @dir = Dir.mktmpdir("tina4-sso-unreachable")
    FileUtils.mkdir_p(File.join(@dir, "src", "routes"))
    File.write(File.join(@dir, "src", "routes", "hello.rb"),
               "Tina4::Router.get(\"/hello\") { |_req, res| res.json({ hello: true }) }\n")
    @provider = UnreachableSpecProvider.new(free_port)
  end

  after(:each) do
    if @pid
      begin
        Process.kill("KILL", @pid) # our own child, by its PID
        Process.wait(@pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
    end
    @provider.stop
    FileUtils.rm_rf(@dir)
  end

  it "starts and serves while the provider is down, with one warning" do
    port, log = boot(@provider)
    expect(get(port, "/hello").code.to_i).to eq(200)
    expect(File.read(log).scan("identity provider could not be reached at start-up").size).to eq(1)
  end

  it "never contacts the provider on ordinary routes and fetches discovery on first sign-in" do
    port, = boot(@provider)
    @provider.start
    3.times { expect(get(port, "/hello").code.to_i).to eq(200) }
    expect(@provider.hits).to eq(0)
    login = get(port, "/auth/login")
    expect(login.code.to_i).to eq(302), login.body
    expect(login["location"]).to start_with("#{@provider.issuer}/authorize?")
    expect(@provider.hits).to eq(1)
    expect(get(port, "/auth/login").code.to_i).to eq(302)
    expect(@provider.hits).to eq(1)
  end

  it "answers 503 on sign-in while the provider is down and retries at most once a minute" do
    port, = boot(@provider)
    login = get(port, "/auth/login")
    expect(login.code.to_i).to eq(503), login.body
    expect(JSON.parse(login.body)["code"]).to eq("SSO_PROVIDER_UNAVAILABLE")
    logout = Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 20) { |http| http.post("/auth/logout", "") }
    expect([logout.code.to_i, logout["location"]]).to eq([302, "/"]), "signing out still returns to the application"
    @provider.start
    expect(get(port, "/auth/login").code.to_i).to eq(503)
    expect(@provider.hits).to eq(0)
    expect(get(port, "/hello").code.to_i).to eq(200)
  end

  it "still stops the start on a wrong discovery document" do
    wrong = UnreachableSpecProvider.new(free_port, "https://another-issuer.example").start
    begin
      app_port = free_port
      script = "require 'tina4'; Tina4.run!(#{@dir.inspect}, port: #{app_port}, host: '127.0.0.1', no_browser: true)"
      out = IO.popen(boot_env(wrong, app_port), [RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script],
                     chdir: @dir, err: %i[child out], &:read)
      expect($?.success?).to be(false)
      expect(out).to include("OIDC discovery issuer does not exactly match configuration")
      expect(wrong.hits).to eq(1)
    ensure
      wrong.stop
    end
  end
end
