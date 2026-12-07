# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# A route can set its own request body limit (ADR-0121, contract invariant
# `route-body-limit` in tina4-documentation/plan/v3/fixtures/http_hardening_contract.json).
#
#   Tina4::Router.post("/upload") { ... }.no_auth.max_body_size(150 * 1024 * 1024)
#   Tina4::Router.post("/ping", max_body_size: 1024) { ... }
#
# TINA4_MAX_UPLOAD_SIZE used to be the only cap, so an app taking large uploads
# had to let every route buffer them. The route's value replaces the global cap
# on that route, up or down. The route is found from the request head the way
# the dispatcher finds it (method, raw path without the query, the same
# parameter matching), so the built-in server refuses a declared length over it
# before a body byte is read and counts a chunked body against it as it arrives.
#
# Two servers, every case on both: Tina4's built-in server, and Puma (the Rack
# server Tina4 hands off to when an application bundles it, ADR-0067). Puma
# reads the whole body before it calls the app, so there the framework checks
# what it received and Puma's own limit still applies (ADR-0121 s4); the one
# case that is about NOT reading the body sends only the head to the built-in
# server, and on Puma proves the refusal comes from the declared length before
# the handler or Tina4's body reader runs.
#
# NO MOCKS: real child servers on real loopback sockets, raw HTTP bytes. The
# registration cases use the real Tina4::Router. Case names are the fixture's.

require "spec_helper"
require "socket"
require_relative "support/shutdown_probe"

module RouteBodyLimitProbe
  GLOBAL_LIMIT = 65_536     # TINA4_MAX_UPLOAD_SIZE for the child: small, as an app would set it
  UPLOAD_LIMIT = 2_097_152  # raised on the upload routes only
  FORM_LIMIT = 98_304       # every declaration form: above the global cap, so it must be the route's
  TINY_LIMIT = 16           # lowered below the global cap

  # Every declaration form that can set no_auth, each with the route's own
  # limit, keyed by the request that reaches it, and the status a body under
  # that limit gets. 200: an open route answering with the byte count. 401 /
  # 403: a secured route - the limit is applied before the auth gate
  # (ADR-0121 s8), so a body over the global cap still reaches the gate, which
  # refuses it (401 from the bearer gate, 403 from the legacy per-route
  # auth_handler that Tina4.secure_* attaches).
  FORMS = [
    ["POST", "/form/router-chain", 200],
    ["POST", "/form/router-option", 200],
    ["PUT", "/form/router-put/7", 200],
    ["PATCH", "/form/router-patch", 200],
    ["DELETE", "/form/router-delete", 200],
    ["POST", "/form/router-any", 200],
    ["OPTIONS", "/form/router-options", 200],
    ["POST", "/form/router-add", 200],
    ["POST", "/form/router-group/item", 200],
    ["POST", "/form/router-group/nested/item", 200],
    ["POST", "/form/dsl-post", 200],
    ["PUT", "/form/dsl-put", 200],
    ["PATCH", "/form/dsl-patch", 200],
    ["DELETE", "/form/dsl-delete", 200],
    ["POST", "/form/dsl-chain", 200],
    ["OPTIONS", "/form/dsl-options", 200],
    ["POST", "/form/dsl-group/item", 200],
    ["POST", "/form/dsl-any", 401],
    ["POST", "/form/dsl-secure-post", 403],
    ["PUT", "/form/dsl-secure-put", 403]
  ].freeze

  module_function

  def write_app(dir)
    app_path = File.join(dir, "app.rb")
    File.write(app_path, <<~RUBY)
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      Tina4.initialize!(PROJECT_DIR)

      COUNT = ->(request, response) { response.json({ bytes: request.body_raw.bytesize }) }

      Tina4.get("/ping") { |_request, response| response.json({ pong: true }) }

      # No limit: TINA4_MAX_UPLOAD_SIZE applies.
      Tina4::Router.post("/api/json") { |request, response| COUNT.call(request, response) }.no_auth

      # Raised, on the chain.
      Tina4::Router.post("/upload") { |request, response| COUNT.call(request, response) }
                   .no_auth.max_body_size(#{UPLOAD_LIMIT})

      # Raised, as an option, on a parameterised route.
      Tina4::Router.put("/files/{id}", max_body_size: #{UPLOAD_LIMIT}) do |request, response|
        COUNT.call(request, response)
      end.no_auth

      # Lowered below the global cap.
      Tina4::Router.post("/tiny", max_body_size: #{TINY_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth

      # ── every declaration form that can set no_auth ──
      Tina4::Router.post("/form/router-chain") { |request, response| COUNT.call(request, response) }
                   .max_body_size(#{FORM_LIMIT}).no_auth
      Tina4::Router.post("/form/router-option", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4::Router.put("/form/router-put/{id:int}", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4::Router.patch("/form/router-patch", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4::Router.delete("/form/router-delete", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4::Router.any("/form/router-any", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4::Router.options("/form/router-options", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4::Router.add("POST", "/form/router-add", COUNT, max_body_size: #{FORM_LIMIT}).no_auth
      Tina4::Router.group("/form/router-group") do
        post("/item", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
        group("/nested") do
          post("/item") { |request, response| COUNT.call(request, response) }.no_auth.max_body_size(#{FORM_LIMIT})
        end
      end
      Tina4.post("/form/dsl-post", auth: false, max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4.put("/form/dsl-put", auth: false, max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4.patch("/form/dsl-patch", auth: false, max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4.delete("/form/dsl-delete", auth: false, max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      Tina4.post("/form/dsl-chain", auth: false) { |request, response| COUNT.call(request, response) }.no_auth.max_body_size(#{FORM_LIMIT})
      Tina4.options("/form/dsl-options") { |request, response| COUNT.call(request, response) }.max_body_size(#{FORM_LIMIT})
      Tina4.group("/form/dsl-group") do
        post("/item", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }.no_auth
      end
      Tina4.any("/form/dsl-any", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }
      Tina4.secure_post("/form/dsl-secure-post", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }
      Tina4.secure_put("/form/dsl-secure-put", max_body_size: #{FORM_LIMIT}) { |request, response| COUNT.call(request, response) }

      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      port = Integer(ENV.fetch("PROBE_PORT"))
      if ENV.fetch("PROBE_SERVER") == "puma"
        abort("puma is not loadable") unless Tina4.puma_available?
        Tina4.start_puma_server(application, host: "127.0.0.1", port: port)
      else
        Tina4::WebServer.new(application, host: "127.0.0.1", port: port).start
      end
    RUBY
    app_path
  end

  def boot(server_kind)
    dir = SpecTmpdir.create("tina4-route-body-limit-#{server_kind}")
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_SUPPRESS" => "true",
      "PROBE_PORT" => port.to_s, "PROBE_SERVER" => server_kind,
      "TINA4_MAX_UPLOAD_SIZE" => GLOBAL_LIMIT.to_s, "TINA4_REQUEST_TIMEOUT" => "5"
    )
    pid = spawn(child_env, RbConfig.ruby, write_app(dir),
                chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!("/ping")
  end

  def head(method, path, length)
    "#{method} #{path} HTTP/1.1\r\nHost: x\r\nContent-Type: application/octet-stream\r\n" \
      "Content-Length: #{length}\r\nConnection: close\r\n\r\n"
  end

  # Send a whole request, then read until the server closes. Every request
  # says Connection: close, and every transport rejection closes.
  def send_body(port, method, path, bytes, timeout: 20)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    begin
      sock.write(head(method, path, bytes) + ("a" * bytes))
    rescue Errno::EPIPE, Errno::ECONNRESET, Errno::ECONNABORTED
      # refused and closed while the body was still going out: the answer is read below
    end
    parse(read_all(sock, timeout))
  ensure
    sock&.close
  end

  # Only the head: Content-Length declared, not one body byte sent.
  def send_head_only(port, method, path, declared, timeout: 4)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    sock.write(head(method, path, declared))
    parse(read_all(sock, timeout))
  ensure
    sock&.close
  end

  # A chunked body of chunk_count chunks of chunk_size bytes, then the
  # terminating chunk. No Content-Length: only a running count can stop it.
  def send_chunked(port, path, chunk_size, chunk_count, timeout: 20)
    sock = Socket.tcp("127.0.0.1", port, connect_timeout: 5)
    begin
      sock.write("POST #{path} HTTP/1.1\r\nHost: x\r\nContent-Type: application/octet-stream\r\n" \
                 "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
      chunk = "c" * chunk_size
      chunk_count.times { sock.write("#{chunk_size.to_s(16)}\r\n#{chunk}\r\n") }
      sock.write("0\r\n\r\n")
    rescue Errno::EPIPE, Errno::ECONNRESET, Errno::ECONNABORTED
      # answered and closed mid-stream
    end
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
    head, body = raw.split("\r\n\r\n", 2)
    lines = head.to_s.split("\r\n")
    headers = lines.drop(1).map { |line| line.split(":", 2).map(&:strip) }
    { status: lines.first.to_s.split(" ")[1].to_i, headers: headers, body: body.to_s, head: head.to_s }
  end

  def header(response, name)
    response[:headers].find { |key, _| key.casecmp?(name) }&.last
  end

  def global_refusal(bytes)
    %({"error":"Request body (#{bytes} bytes) exceeds TINA4_MAX_UPLOAD_SIZE (#{GLOBAL_LIMIT} bytes)"})
  end

  def route_refusal(bytes, limit)
    %({"error":"Request body (#{bytes} bytes) exceeds the route's max_body_size (#{limit} bytes)"})
  end
end

RSpec.describe "Per-route request body limit (ADR-0121)", :slow do
  probe = RouteBodyLimitProbe
  global = probe::GLOBAL_LIMIT
  upload = probe::UPLOAD_LIMIT
  tiny = probe::TINY_LIMIT
  form = probe::FORM_LIMIT

  %w[builtin puma].each do |server_kind|
    describe "on the #{server_kind} server" do
      before(:all) { @server = RouteBodyLimitProbe.boot(server_kind) }
      after(:all) { @server&.destroy! }

      let(:port) { @server.port }

      def expect_status(response, status)
        expect(response[:status]).to eq(status), "#{response[:head]}\n#{response[:body][0, 300]}\n--- server log ---\n#{@server.log[-2000..]}"
      end

      def expect_refusal(response, body)
        expect_status(response, 413)
        expect(response[:body]).to eq(body)
        expect(RouteBodyLimitProbe.header(response, "Content-Type")).to start_with("application/json")
      end

      def expect_served(response, bytes)
        expect_status(response, 200)
        expect(JSON.parse(response[:body])).to eq("bytes" => bytes)
      end

      it "a route without a limit refuses a body over the global limit" do
        expect_refusal(probe.send_body(port, "POST", "/api/json", global * 4), probe.global_refusal(global * 4))
        expect_refusal(probe.send_body(port, "POST", "/api/json", global + 1), probe.global_refusal(global + 1))
      end

      it "a route without a limit serves a body under the global limit" do
        expect_served(probe.send_body(port, "POST", "/api/json", 1024), 1024)
        expect_served(probe.send_body(port, "POST", "/api/json", global), global)
      end

      it "a route with a raised limit accepts a body over the global limit" do
        expect_served(probe.send_body(port, "POST", "/upload", upload - 1024), upload - 1024)
        expect_served(probe.send_body(port, "POST", "/upload", upload), upload)
        # Found the way the dispatcher finds it: the parameter route, with an
        # encoded segment and a query string, is still the route that sets the cap.
        expect_served(probe.send_body(port, "PUT", "/files/a%20b?x=1", global * 8), global * 8)
        # A literal route with a query string: the query is not part of the
        # path the dispatcher matches, so it must not cost the route its cap.
        expect_served(probe.send_body(port, "POST", "/upload?name=a.bin", global * 4), global * 4)
      end

      it "a route refuses a declared body over its own limit before reading it" do
        if server_kind == "builtin"
          # The head alone: the answer can only come from the declared length.
          expect_refusal(probe.send_head_only(port, "POST", "/upload", upload + 1),
                         probe.route_refusal(upload + 1, upload))
          expect_refusal(probe.send_head_only(port, "POST", "/tiny", 1_000_000),
                         probe.route_refusal(1_000_000, tiny))
          # The route is found from the head the way the dispatcher finds it:
          # a query string does not hide it.
          expect_refusal(probe.send_head_only(port, "POST", "/tiny?q=1", 1_000_000),
                         probe.route_refusal(1_000_000, tiny))
        else
          # Puma reads the whole body before it calls the app, so the head alone
          # gets no answer from Tina4 (ADR-0121 s4: the host's own limit
          # applies). Tina4 refuses on the declared length as the request is
          # built, before the handler or its own body reader runs: the handler
          # would have answered 200 with the byte count.
          expect_refusal(probe.send_body(port, "POST", "/upload", upload + 1),
                         probe.route_refusal(upload + 1, upload))
          expect_refusal(probe.send_body(port, "POST", "/tiny", 1000), probe.route_refusal(1000, tiny))
          expect_refusal(probe.send_body(port, "POST", "/tiny?q=1", 1000), probe.route_refusal(1000, tiny))
        end
      end

      it "a route can lower the limit below the global limit" do
        expect_served(probe.send_body(port, "POST", "/tiny", tiny), tiny)
        expect_served(probe.send_body(port, "POST", "/tiny", 0), 0)
        expect_refusal(probe.send_body(port, "POST", "/tiny", tiny + 1), probe.route_refusal(tiny + 1, tiny))
        # Same route with a trailing slash and a query string: the dispatcher
        # serves it, so its cap applies.
        expect_refusal(probe.send_body(port, "POST", "/tiny/?q=1", tiny + 1), probe.route_refusal(tiny + 1, tiny))
      end

      it "a chunked body is counted against the route limit" do
        # Raised: 4x the global cap in chunks reaches the handler whole.
        expect_served(probe.send_chunked(port, "/upload", 16_384, 16), 16_384 * 16)
        # Lowered: the third 8-byte chunk takes the count to 24, over 16.
        expect_refusal(probe.send_chunked(port, "/tiny", 8, 3), probe.route_refusal(24, tiny))
        # No limit: the global cap, counted the same way.
        expect_refusal(probe.send_chunked(port, "/api/json", 16_384, 5), probe.global_refusal(16_384 * 5))
      end

      it "an unmatched path keeps the global limit" do
        expect_refusal(probe.send_body(port, "POST", "/nowhere", global * 4), probe.global_refusal(global * 4))
        expect_status(probe.send_body(port, "POST", "/nowhere", 1024), 404)
        # A limited PATH under another method is not that route: PUT /files/{id}
        # raised its cap, POST /files/{id} matches nothing and keeps the global one.
        expect_refusal(probe.send_body(port, "POST", "/files/42", global * 2), probe.global_refusal(global * 2))
        # A path that only looks like a limited one.
        expect_refusal(probe.send_body(port, "POST", "/upload/extra", global * 2), probe.global_refusal(global * 2))
      end

      it "the 413 over a route limit names the route's max_body_size" do
        response = probe.send_body(port, "POST", "/upload", upload + 4096)
        expect_refusal(response, probe.route_refusal(upload + 4096, upload))
        expect(response[:body]).not_to include("TINA4_MAX_UPLOAD_SIZE")
        if server_kind == "builtin"
          # ADR-0068's transport shape: JSON body, its length, Connection: close,
          # the canonical security headers.
          expect(probe.header(response, "Content-Length")).to eq(response[:body].bytesize.to_s)
          expect(probe.header(response, "Connection")).to eq("close")
          expect(probe.header(response, "X-Content-Type-Options")).to eq("nosniff")
        end
        # A route WITHOUT a limit still names the global cap.
        expect(probe.send_body(port, "POST", "/api/json", global + 10)[:body]).to eq(probe.global_refusal(global + 10))
      end

      it "every route declaration form can set the limit" do
        over_global = global + 16_384
        probe::FORMS.each do |method, path, status|
          accepted = probe.send_body(port, method, path, over_global)
          expect(accepted[:status]).to eq(status),
                                       "#{method} #{path} did not take its own limit: #{accepted[:head]}\n#{accepted[:body][0, 200]}"
          expect(JSON.parse(accepted[:body])).to eq("bytes" => over_global) if status == 200
          refused = probe.send_body(port, method, path, form + 1)
          expect(refused[:status]).to eq(413), "#{method} #{path} over its own limit: #{refused[:head]}"
          expect(refused[:body]).to eq(probe.route_refusal(form + 1, form)), "#{method} #{path}"
        end
      end
    end
  end

  describe "registration" do
    before do
      @saved_routes = Tina4::Router.routes.dup
      Tina4::Router.clear!
    end

    after do
      Tina4::Router.clear!
      @saved_routes.each { |route| Tina4::Router.routes << route && Tina4::Router.method_index[route.method] << route }
    end

    handler = proc { |_request, response| response.json({}) }

    it "every route declaration form can set the limit (in the router)" do
      Tina4::Router.post("/r/chain", &handler).max_body_size(10)
      Tina4::Router.post("/r/option", max_body_size: 11, &handler)
      Tina4::Router.get("/r/get", max_body_size: 12, &handler)
      Tina4::Router.head("/r/head", max_body_size: 13, &handler)
      Tina4::Router.options("/r/options", max_body_size: 14, &handler)
      Tina4::Router.any("/r/any/{id}", max_body_size: 15, &handler)
      Tina4::Router.add("PUT", "/r/add", handler, max_body_size: 16)
      Tina4::Router.group("/r/g") { patch("/x", max_body_size: 17, &handler) }
      Tina4.post("/d/post", max_body_size: 18, &handler)
      Tina4.get("/d/get", max_body_size: 19, &handler)
      Tina4.any("/d/any", max_body_size: 20, &handler)
      Tina4.secure_get("/d/secure-get", max_body_size: 21, &handler)
      Tina4.secure_patch("/d/secure-patch", max_body_size: 22, &handler)
      Tina4.secure_delete("/d/secure-delete", max_body_size: 23, &handler)
      Tina4.options("/d/options", &handler).max_body_size(24)
      Tina4.group("/d/g") { delete("/x", max_body_size: 25, &handler) }
      Tina4::Router.post("/r/zero", max_body_size: 0, &handler)
      Tina4::Router.post("/r/none", &handler)

      expect(Tina4::Router.body_limit("POST", "/r/chain")).to eq(10)
      expect(Tina4::Router.body_limit("POST", "/r/option")).to eq(11)
      expect(Tina4::Router.body_limit("GET", "/r/get")).to eq(12)
      expect(Tina4::Router.body_limit("HEAD", "/r/head")).to eq(13)
      expect(Tina4::Router.body_limit("HEAD", "/r/get")).to eq(12) # HEAD falls back to GET, as dispatched
      expect(Tina4::Router.body_limit("OPTIONS", "/r/options")).to eq(14)
      expect(Tina4::Router.body_limit("DELETE", "/r/any/9")).to eq(15)
      expect(Tina4::Router.body_limit("PUT", "/r/add")).to eq(16)
      expect(Tina4::Router.body_limit("PATCH", "/r/g/x")).to eq(17)
      expect(Tina4::Router.body_limit("POST", "/d/post")).to eq(18)
      expect(Tina4::Router.body_limit("GET", "/d/get")).to eq(19)
      %w[GET POST PUT PATCH DELETE].each { |m| expect(Tina4::Router.body_limit(m, "/d/any")).to eq(20) }
      expect(Tina4::Router.body_limit("GET", "/d/secure-get")).to eq(21)
      expect(Tina4::Router.body_limit("PATCH", "/d/secure-patch")).to eq(22)
      expect(Tina4::Router.body_limit("DELETE", "/d/secure-delete")).to eq(23)
      expect(Tina4::Router.body_limit("OPTIONS", "/d/options")).to eq(24)
      expect(Tina4::Router.body_limit("DELETE", "/d/g/x")).to eq(25)
      expect(Tina4::Router.body_limit("POST", "/r/zero")).to eq(0)
      expect(Tina4::Router.body_limit("POST", "/r/none")).to be_nil
      expect(Tina4::Router.body_limit("GET", "/r/chain")).to be_nil   # another method is another route
      expect(Tina4::Router.body_limit("POST", "/nowhere")).to be_nil
      expect(Tina4::Router.find_route("POST", "/r/chain").first.max_body_size).to eq(10)
    end

    it "an invalid limit is refused at registration" do
      [-1, 1.5, 10.0, "10", true, false, nil, Object.new].each do |bad|
        expect { Tina4::Router.post("/bad/chain", &handler).max_body_size(bad) }
          .to raise_error(ArgumentError, /max_body_size must be a whole number of bytes >= 0/), bad.inspect
        expect { Tina4::Router.post("/bad/option-#{bad.class}", max_body_size: bad, &handler) }
          .to raise_error(ArgumentError, /max_body_size/), bad.inspect
        expect { Tina4.post("/bad/dsl-#{bad.class}", max_body_size: bad, &handler) }
          .to raise_error(ArgumentError, /max_body_size/), bad.inspect
        expect { Tina4::Router.group("/bad/g") { post("/x", max_body_size: bad, &handler) } }
          .to raise_error(ArgumentError, /max_body_size/), bad.inspect
      end
      # A refused option registers nothing; a refused chain call leaves the
      # route without a limit.
      expect(Tina4::Router.routes.map(&:path)).to eq(["/bad/chain"])
      expect(Tina4::Router.body_limit("POST", "/bad/chain")).to be_nil
    end
  end
end
