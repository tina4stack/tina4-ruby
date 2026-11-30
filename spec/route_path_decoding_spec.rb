# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Routes match the request path with every percent-escape decoded EXCEPT %2F
# and %25, and each captured parameter is decoded exactly once afterwards. "+"
# stays "+" and the pattern is anchored at the true end. Same rule as tina4-php
# and tina4-python (ADR-0004: the best implementation prevails).
#
# Before this, Ruby matched whatever PATH_INFO the server handed over:
#
# * Puma (and any Rack server) passes PATH_INFO still percent-encoded, so a
#   route with a literal non-ASCII or space segment (/café, /two words) could
#   never be reached, and captured parameters were never decoded at all
#   (/f/a%20b gave x = "a%20b").
# * The built-in server percent-decoded the WHOLE path first, so an encoded
#   slash split one parameter into two segments (/f/a%2Fb reached /f/{x}/{y}),
#   %2541 was decoded twice, and a decoded non-ASCII path met a UTF-8 route
#   pattern as ASCII-8BIT bytes.
#
# NO MOCKS. The Rack half drives Tina4::RackApp through Tina4::TestClient with
# a raw PATH_INFO, exactly what Puma hands the app. The wire half talks raw
# bytes over a real TCP socket to the built-in server in a child process.

require "spec_helper"
require "socket"
require_relative "support/shutdown_probe"

module RoutePathDecodingProbe
  module_function

  # The routes under test. The two-segment route is registered FIRST, so an
  # encoded slash that crossed a segment boundary would land on it.
  ROUTES = <<~RUBY
    Tina4::Router.get("/rp/f/{x}/{y}") { |req, res| res.json({ route: "two", x: req.params["x"], y: req.params["y"] }) }
    Tina4::Router.get("/rp/f/{x}") { |req, res| res.json({ route: "one", x: req.params["x"] }) }
    Tina4::Router.get("/rp/admin") { |_req, res| res.json({ route: "admin" }) }
    Tina4::Router.get("/rp/n/{id:int}") { |req, res| res.json({ route: "typed", id: req.params["id"] }) }
    Tina4::Router.get("/rp/rest/{p:path}") { |req, res| res.json({ route: "rest", p: req.params["p"] }) }
    Tina4::Router.get("/rp/café") { |_req, res| res.json({ route: "unicode" }) }
    Tina4::Router.get("/rp/two words") { |_req, res| res.json({ route: "space" }) }
  RUBY

  def register!
    Object.new.instance_eval(ROUTES)
  end

  def write_app(dir)
    FileUtils.mkdir_p(File.join(dir, "public", "css"))
    File.write(File.join(dir, "public", "css", "app.css"), "body{color:green}")
    File.write(File.join(dir, "public", "my file.txt"), "spaced-name")
    File.write(File.join(dir, "secret.env"), "NOT_FOR_THE_WEB=1")
    app_path = File.join(dir, "app.rb")
    File.write(app_path, <<~RUBY)
      # frozen_string_literal: true
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      Tina4.initialize!(PROJECT_DIR)
      Tina4.get("/ping") { |_request, response| response.json({ pong: true }) }
      #{ROUTES}
      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1",
                                        port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
    app_path
  end

  def boot
    dir = SpecTmpdir.create("tina4-route-decoding")
    port = ShutdownProbe.free_port
    app_path = write_app(dir)
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      { "TINA4_OVERRIDE_CLIENT" => "true", "PROBE_PORT" => port.to_s, "TINA4_SUPPRESS" => "true" }
    )
    # Windows has no process groups to join; the child gets its own instead.
    group = Gem.win_platform? ? { new_pgroup: true } : { pgroup: true }
    pid = spawn(child_env, RbConfig.ruby, app_path,
                chdir: dir, out: log_path, err: log_path, **group)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!("/ping")
  end

  def stop(server)
    return unless server

    # ShutdownProbe kills the process GROUP (-pid), which Windows cannot do.
    Process.kill("KILL", server.pid) if Gem.win_platform?
  rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
    nil
  ensure
    begin
      server&.destroy!
    rescue Errno::EINVAL
      nil
    end
  end

  # A REAL GET whose request-target goes on the wire byte for byte.
  def raw_get(port, target)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    sock.write("GET #{target} HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\nConnection: close\r\n\r\n")
    raw = +"".b
    loop do
      raise "no response for #{target}" unless sock.wait_readable(10)

      chunk = sock.read_nonblock(65_536, exception: false)
      break if chunk.nil?
      next if chunk == :wait_readable

      raw << chunk
    end
    head, body = raw.split("\r\n\r\n", 2)
    [head[%r{\AHTTP/1\.\d (\d{3})}, 1].to_i, body.to_s.force_encoding(Encoding::UTF_8)]
  ensure
    sock&.close
  end
end

# The cases both halves share: [request-target, expected status, expected JSON
# body or nil]. Status-only rows assert just the status.
ROUTE_PATH_DECODING_CASES = [
  ["/rp/caf%C3%A9", 200, { "route" => "unicode" }],
  ["/rp/caf%c3%a9", 200, { "route" => "unicode" }],
  ["/rp/two%20words", 200, { "route" => "space" }],
  ["/rp/f/a%2Fb", 200, { "route" => "one", "x" => "a/b" }],
  ["/rp/f/a%2fb", 200, { "route" => "one", "x" => "a/b" }],
  ["/rp/f/a/b", 200, { "route" => "two", "x" => "a", "y" => "b" }],
  ["/rp/rest/a%2Fb/c", 200, { "route" => "rest", "p" => "a/b/c" }],
  ["/rp/admin", 200, { "route" => "admin" }],
  ["/rp/admin%0A", 404, nil],
  ["/rp/admin%0a", 404, nil],
  ["/rp/n/42%0A", 404, nil],
  ["/rp/f/a+b", 200, { "route" => "one", "x" => "a+b" }],
  ["/rp/f/a%2Bb", 200, { "route" => "one", "x" => "a+b" }],
  ["/rp/f/a%20b", 200, { "route" => "one", "x" => "a b" }],
  ["/rp/f/a%252Fb", 200, { "route" => "one", "x" => "a%2Fb" }],
  ["/rp/f/%2541", 200, { "route" => "one", "x" => "%41" }],
  ["/rp/f/caf%C3%A9", 200, { "route" => "one", "x" => "café" }],
  ["/rp/n/42", 200, { "route" => "typed", "id" => 42 }],
  ["/rp/f/%E0%A4%A", 200, nil],
  ["/rp/f/%FF", 200, nil]
].freeze

RSpec.describe "Route path decoding (%2F/%25 kept, params decoded once)" do
  describe "through the Rack app with a raw PATH_INFO (what Puma hands over)" do
    before(:each) do
      Tina4::Router.clear!
      RoutePathDecodingProbe.register!
    end

    after(:each) { Tina4::Router.clear! }

    let(:client) { Tina4::TestClient.new }

    ROUTE_PATH_DECODING_CASES.each do |target, status, body|
      it "GET #{target} -> #{status}#{body ? " #{body}" : ""}" do
        response = client.get(target, headers: { "Accept" => "application/json" })
        expect(response.status).to eq(status), "#{target} -> #{response.status} #{response.body[0, 200]}"
        expect(response.json).to eq(body) if body
      end
    end

    it "answers 405 (not 404) for a wrong method on an encoded literal route" do
      response = client.post("/rp/caf%C3%A9", headers: { "Accept" => "application/json" })
      expect(response.status).to eq(405)
    end
  end

  describe "the router surface" do
    before(:each) { Tina4::Router.clear! }
    after(:each) { Tina4::Router.clear! }

    it "builds Allow from the decoded path and ignores a trailing %0A" do
      RoutePathDecodingProbe.register!
      expect(Tina4::Router.methods_allowed_for_path("/rp/caf%C3%A9")).to include("GET")
      expect(Tina4::Router.methods_allowed_for_path("/rp/admin%0A")).to eq([])
    end

    it "keeps an encoded slash inside a WebSocket parameter and decodes it once" do
      Tina4::Router.websocket("/rp/ws/{room}") { |_c, _e, _d| nil }
      _route, params = Tina4::Router.find_ws_route("/rp/ws/a%2Fb")
      expect(params[:room]).to eq("a/b")
      expect(Tina4::Router.find_ws_route("/rp/ws/a/b")).to be_nil
      _route, params = Tina4::Router.find_ws_route("/rp/ws/caf%C3%A9")
      expect(params[:room]).to eq("café")
      expect(params[:room].encoding).to eq(Encoding::UTF_8)
    end

    it "does not let an encoded backslash split a segment" do
      RoutePathDecodingProbe.register!
      route, params = Tina4::Router.find_route("GET", "/rp/f/a%5Cb")
      expect(route.path).to eq("/rp/f/{x}")
      expect(params[:x]).to eq("a\\b")
    end

    it "Tina4::RoutePath keeps %2F and %25 encoded, leaves + alone and never raises" do
      expect(Tina4::RoutePath.matchable("/a%2Fb%2fc%25d%41")).to eq("/a%2Fb%2fc%25dA")
      expect(Tina4::RoutePath.decode_param("a+b")).to eq("a+b")
      expect(Tina4::RoutePath.decode_param("%FF")).to eq("�")
      expect(Tina4::RoutePath.decode_param("%zz%A")).to eq("%zz%A")
      expect(Tina4::RoutePath.routing_path("/x/")).to eq("/x")
    end

    it "decodes a matched parameter as UTF-8 text" do
      RoutePathDecodingProbe.register!
      _route, params = Tina4::Router.find_route("GET", (+"/rp/f/caf%C3%A9").force_encoding(Encoding::ASCII_8BIT))
      expect(params[:x]).to eq("café")
      expect(params[:x].encoding).to eq(Encoding::UTF_8)
    end
  end

  # find_ws_route now decodes "/__d%65v_reload" to the /__dev_reload route, so
  # the upgrade gate (ADR-0082: Host allow-list + loopback peer) must test the
  # same decoded path, or an escaped letter in "/__dev" skips it.
  describe "the /__dev_reload upgrade gate sees the path the router matches" do
    before(:each) do
      Tina4::Router.clear!
      Tina4::RackApp.register_dev_reload_ws
    end

    after(:each) { Tina4::Router.clear! }

    let(:app) { Tina4::RackApp.new(root_dir: SpecTmpdir.create("tina4-ws-gate")) }

    def upgrade(path, peer:, host: "localhost")
      app.call(
        "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
        "REMOTE_ADDR" => peer, "HTTP_HOST" => host, "HTTP_UPGRADE" => "websocket",
        "HTTP_CONNECTION" => "Upgrade", "HTTP_SEC_WEBSOCKET_KEY" => "dGhlIHNhbXBsZSBub25jZQ==",
        "HTTP_SEC_WEBSOCKET_VERSION" => "13", "rack.input" => StringIO.new(""),
        "rack.errors" => StringIO.new, "rack.url_scheme" => "http"
      )
    end

    %w[/__dev_reload /__d%65v_reload /%5F%5Fdev_reload /__dev_r%65load].each do |path|
      it "refuses #{path} from a non-loopback peer" do
        expect(upgrade(path, peer: "203.0.113.9")[0]).to eq(403)
      end

      it "refuses #{path} with a foreign Host" do
        expect(upgrade(path, peer: "127.0.0.1", host: "rebind.evil.example")[0]).to eq(403)
      end
    end
  end

  describe "through the built-in server on the wire", :slow do
    before(:all) { @server = RoutePathDecodingProbe.boot }
    after(:all) { RoutePathDecodingProbe.stop(@server) }

    ROUTE_PATH_DECODING_CASES.each do |target, status, body|
      it "GET #{target} -> #{status}#{body ? " #{body}" : ""}" do
        got_status, got_body = RoutePathDecodingProbe.raw_get(@server.port, target)
        expect(got_status).to eq(status), "#{target} -> #{got_status} #{got_body[0, 200]}"
        expect(JSON.parse(got_body)).to eq(body) if body
      end
    end

    it "still serves a static file, including one with an encoded space in its name" do
      expect(RoutePathDecodingProbe.raw_get(@server.port, "/css/app.css")).to eq([200, "body{color:green}"])
      expect(RoutePathDecodingProbe.raw_get(@server.port, "/my%20file.txt")).to eq([200, "spaced-name"])
    end

    ["/..%2Fsecret.env", "/css/..%2F..%2Fsecret.env", "/%2E%2E%2Fsecret.env",
     "/..%5Csecret.env", "/css/..%5C..%5Csecret.env", "/%2e%2e/secret.env"].each do |target|
      it "refuses the encoded traversal #{target}" do
        status, body = RoutePathDecodingProbe.raw_get(@server.port, target)
        expect([400, 404]).to include(status), "#{target} -> #{status}"
        expect(body).not_to include("NOT_FOR_THE_WEB")
      end
    end
  end
end
