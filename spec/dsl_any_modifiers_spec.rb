# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A modifier chained on Tina4.any reaches all five methods it registered.
#
# Tina4.any registers one route per method and used to return the Array of
# method names, so Tina4.any("/x") { ... }.role("admin") raised NoMethodError
# AFTER the routes were registered. Where a broken route file is skipped
# (TINA4_DEBUG=true, or TINA4_STRICT_DISCOVER=false; ADR-0112) the five routes
# were served with no role check. Elsewhere the app did not start.
#
# NO MOCKS: the route file is auto-loaded by a real child server and every
# status is a real HTTP answer to a real token.

require "spec_helper"
require "net/http"
require_relative "support/shutdown_probe"

RSpec.describe "Modifiers chained on Tina4.any" do
  verbs = %w[GET POST PUT PATCH DELETE]
  writes = verbs - ["GET"]
  secret = "dsl-any-modifiers-secret-0123456789"

  # One file per route: a chain that raises must not hide the others.
  route_files = {
    "ping" => 'Tina4.get("/ping") { |_q, r| r.json({ ok: true }) }',
    "role" => 'Tina4.any("/m/role") { |_q, r| r.json({ ok: true }) }.role("admin")',
    "can" => 'Tina4.any("/m/can") { |_q, r| r.json({ ok: true }) }.can("posts.delete")',
    "both" => 'Tina4.any("/m/both") { |_q, r| r.json({ ok: true }) }.role("admin").can("posts.delete").no_auth',
    "secure" => 'Tina4.any("/m/secure") { |_q, r| r.json({ ok: true }) }.secure',
    "no_auth" => 'Tina4.any("/m/no_auth") { |_q, r| r.json({ ok: true }) }.no_auth',
    "hook" => 'Tina4.any("/m/hook") { |_q, r| r.json({ ok: true }) }.no_auth.no_csrf',
    "limit" => 'Tina4.any("/m/limit") { |_q, r| r.json({ ok: true }) }.no_auth.no_csrf.max_body_size(16)',
    "cache" => <<~RUBY,
      CACHE_HITS = Queue.new
      Tina4.any("/m/cache") { |_q, r| CACHE_HITS << 1; r.json({ n: CACHE_HITS.size }) }.no_auth.no_csrf.cache(120)
    RUBY
    "middleware" => <<~RUBY
      class TeapotGate
        def self.before_gate(request, response)
          [request, response.json({ gate: true }, 418)]
        end
      end
      Tina4.any("/m/middleware") { |_q, r| r.json({ ok: true }) }.no_auth.no_csrf.middleware(TeapotGate)
    RUBY
  }

  boot = lambda do |env|
    dir = SpecTmpdir.create("tina4-dsl-any")
    FileUtils.mkdir_p(File.join(dir, "src", "routes"))
    route_files.each { |name, source| File.write(File.join(dir, "src", "routes", "#{name}.rb"), "#{source}\n") }
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      #{ShutdownProbe.load_guard}
      Tina4.run!(#{dir.inspect}, no_browser: true)
    RUBY
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env({
      "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_SUPPRESS" => "true", "TINA4_PORT" => port.to_s,
      "TINA4_HOST" => "127.0.0.1", "TINA4_DEFAULT_WEBSERVER" => "true", "TINA4_SECRET" => secret,
      "TINA4_CSRF" => "false", "TINA4_API_KEY" => nil, "TINA4_RATE_LIMIT" => "100000",
      "TINA4_STRICT_DISCOVER" => nil
    }.merge(env))
    pid = spawn(child_env, RbConfig.ruby, "app.rb", chdir: dir, out: log_path, err: log_path,
                                                    **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!("/ping")
  end

  def hit(verb, path, token: nil, body: "{}")
    request = Net::HTTP.const_get(verb.capitalize).new(path)
    request["Content-Type"] = "application/json"
    request["Authorization"] = "Bearer #{token}" if token
    request.body = body unless verb == "GET"
    Net::HTTP.start("127.0.0.1", @server.port, open_timeout: 5, read_timeout: 10) { |http| http.request(request) }
  end

  def statuses(path, verbs, **options)
    verbs.to_h { |verb| [verb, hit(verb, path, **options).code.to_i] }
  end

  def every(verbs, status)
    verbs.to_h { |verb| [verb, status] }
  end

  # A production boot stops on a file that cannot load, so there the same route
  # files also prove that the app starts at all.
  { "debug" => "true", "production" => "false" }.each do |mode, debug|
    describe "on a real server in #{mode}" do
      before(:all) { @server = boot.call("TINA4_DEBUG" => debug) }
      after(:all) { @server&.destroy! }

      let(:tokens) do
        payloads = { user: { "roles" => ["user"] }, admin: { "roles" => ["admin"] },
                     deleter: { "permissions" => ["posts.delete"] },
                     owner: { "roles" => ["admin"], "permissions" => ["posts.*"] } }
        payloads.transform_values { |payload| Tina4::Auth.hmac_encode(payload.merge("sub" => "u", "exp" => Time.now.to_i + 600), secret) }
      end

      it ".role refuses an anonymous caller and a token without the role, on every method" do
        expect(statuses("/m/role", verbs)).to eq(every(verbs, 401))
        expect(statuses("/m/role", verbs, token: tokens[:user])).to eq(every(verbs, 403))
        expect(statuses("/m/role", verbs, token: tokens[:admin])).to eq(every(verbs, 200))
      end

      it ".can refuses a token without the permission, on every method" do
        expect(statuses("/m/can", verbs)).to eq(every(verbs, 401))
        expect(statuses("/m/can", verbs, token: tokens[:admin])).to eq(every(verbs, 403))
        expect(statuses("/m/can", verbs, token: tokens[:deleter])).to eq(every(verbs, 200))
      end

      it "stacks .role and .can, and a later .no_auth opens neither" do
        expect(statuses("/m/both", verbs)).to eq(every(verbs, 401))
        expect(statuses("/m/both", verbs, token: tokens[:admin])).to eq(every(verbs, 403))
        expect(statuses("/m/both", verbs, token: tokens[:deleter])).to eq(every(verbs, 403))
        expect(statuses("/m/both", verbs, token: tokens[:owner])).to eq(every(verbs, 200))
      end

      it ".secure needs a token on every method, GET included" do
        expect(statuses("/m/secure", verbs)).to eq(every(verbs, 401))
        expect(statuses("/m/secure", verbs, token: tokens[:user])).to eq(every(verbs, 200))
      end

      it ".no_auth opens every method" do
        expect(statuses("/m/no_auth", verbs)).to eq(every(verbs, 200))
      end

      it ".max_body_size caps every method" do
        expect(statuses("/m/limit", writes, body: "a" * 17)).to eq(every(writes, 413))
        expect(statuses("/m/limit", writes, body: "{}")).to eq(every(writes, 200))
      end

      it ".cache caches GET and never a write" do
        expect(hit("GET", "/m/cache").code).to eq("200")
        expect(hit("GET", "/m/cache").body).to eq(hit("GET", "/m/cache").body)
        bodies = writes.map { |verb| hit(verb, "/m/cache").body }
        expect(bodies.uniq.length).to eq(writes.length), "a write was answered from the cache: #{bodies}"
      end

      it ".middleware runs for every method" do
        expect(statuses("/m/middleware", verbs)).to eq(every(verbs, 418))
      end
    end
  end

  describe "with the CSRF gate on" do
    before(:all) { @server = boot.call("TINA4_CSRF" => "true") }
    after(:all) { @server&.destroy! }

    it ".no_auth keeps the CSRF check on a write, .no_csrf drops it on every method" do
      expect(statuses("/m/no_auth", verbs)).to eq("GET" => 200, **every(writes, 403))
      expect(statuses("/m/hook", verbs)).to eq(every(verbs, 200))
    end
  end

  describe "the RouteSet it returns" do
    before { Tina4::Router.clear! }
    after { Tina4::Router.clear! }

    let(:handler) { ->(_request, response) { response.json({}) } }

    it "covers exactly the routes the router serves, and nothing registered around it" do
      before_route = Tina4.get("/before", &handler)
      Tina4.get("/x", &handler)
      set = Tina4.any("/x", &handler).role("admin")
      after_route = Tina4.get("/after", &handler)

      expect(set.routes.map(&:method)).to eq(verbs)
      verbs.each { |verb| expect(Tina4::Router.find_route(verb, "/x").first).to equal(set.routes[verbs.index(verb)]) }
      expect([before_route, after_route].map(&:guarded?)).to eq([false, false])
    end

    it "reads back what was set when a dual-mode modifier gets no argument" do
      gate = Class.new
      set = Tina4.any("/x", max_body_size: 5, &handler)
      expect(set.max_body_size).to eq(5)
      expect(set.middleware).to eq([])
      expect(set.max_body_size(7).middleware(gate)).to equal(set)
      expect(set.routes.map { |route| [route.max_body_size, route.middleware] }).to all(eq([7, [gate]]))
      expect(set.max_body_size).to eq(7)
      expect(set.middleware).to eq([gate])
    end

    it "marks every route cached, with the ttl" do
      routes = Tina4.any("/x", &handler).cache(120).routes
      expect(routes.map { |route| [route.cached, route.middleware] }).to all(eq([true, ["ResponseCache:120"]]))
    end

    it "applies the flag setters to every route" do
      set = Tina4.any("/x", &handler)
      set.auth_required = true
      set.cached = true
      expect(set.routes.map { |route| [route.auth_required, route.cached] }).to all(eq([true, true]))
    end

    # The chain fails open when a modifier is missing, so a modifier added to
    # Route later must be added here: every public Route setter, and every
    # method that hands the route back when called with nothing, 1 or "x".
    it "has every modifier Route has" do
      modifiers = Tina4::Route.public_instance_methods(false).select do |name|
        next true if name.end_with?("=")

        [[], [1], ["x"]].any? do |args|
          route = Tina4::Route.new("GET", "/x", handler)
          route.public_send(name, *args).equal?(route)
        rescue StandardError
          false
        end
      end

      expect(modifiers).to include(:secure, :no_auth, :no_csrf, :role, :can, :cache, :max_body_size, :middleware,
                                   :auth_required=, :cached=)
      expect(modifiers - Tina4::RouteSet.public_instance_methods(false)).to eq([])
    end
  end
end
