# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"

# The CSRF check and the route gate must agree on who sent a write, and a role
# or permission guard must hold whatever else the route is marked with. Every
# request goes through the real Rack app.
RSpec.describe "CSRF and route guards" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_csrf_guards") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }
  let(:api_key) { "K" * 40 }

  before(:each) do
    @saved_env = %w[TINA4_CSRF TINA4_SECRET TINA4_API_KEY TINA4_SESSION_PATH].to_h { |k| [k, ENV[k]] }
    ENV["TINA4_CSRF"] = "true"
    ENV["TINA4_SECRET"] = "csrf-and-guards-secret-0123456789abcdef"
    ENV["TINA4_API_KEY"] = api_key
    ENV["TINA4_SESSION_PATH"] = File.join(tmp_dir, "sessions")
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4::CsrfMiddleware.attach_from_env

    Tina4::Router.get("/login") do |request, response|
      request.session.set("token", Tina4::Auth.get_token({ "sub" => "victim" }))
      response.json({ ok: true })
    end
    Tina4::Router.post("/transfer") do |request, response|
      response.json({ done_as: request.user })
    end
    Tina4::Router.post("/public-write") do |_request, response|
      response.json({ ran: true })
    end.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(tmp_dir)
  end

  def call(method, path, headers = {}, body = "{}")
    env = {
      "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
      "REMOTE_ADDR" => "127.0.0.1", "CONTENT_TYPE" => "application/json",
      "CONTENT_LENGTH" => body.bytesize.to_s,
      "rack.input" => StringIO.new(body), "rack.url_scheme" => "http"
    }.merge(headers)
    status, resp_headers, parts = app.call(env)
    text = parts.respond_to?(:each) ? parts.to_enum(:each).to_a.join : parts.to_s
    [status, resp_headers.transform_keys { |k| k.to_s.downcase }, text]
  end

  def victim_cookie
    _status, headers, _body = call("GET", "/login", {}, "")
    cookie = Array(headers["set-cookie"]).flat_map { |v| v.to_s.split("\n") }.first
    { "HTTP_COOKIE" => cookie.split(";", 2).first }
  end

  describe "another user's token next to a session cookie" do
    ["Bearer %s ", "Bearer  %s", "Bearer %s\t"].each do |format|
      it "never carries out the write as the session's user for #{format.inspect}" do
        cookie = victim_cookie
        other = Tina4::Auth.get_token({ "sub" => "someone-else" })
        header = { "HTTP_AUTHORIZATION" => format(format, other) }

        _status, _h, body = call("POST", "/transfer", cookie.merge(header))
        expect(body).not_to include("victim")
      end

      it "does not skip the form token check on a public write for #{format.inspect}" do
        cookie = victim_cookie
        header = { "HTTP_AUTHORIZATION" => format(format, Tina4::Auth.get_token({ "sub" => "someone-else" })) }

        status, _h, body = call("POST", "/public-write", cookie.merge(header))
        expect(status).to eq(403), body
      end
    end

    it "still skips the form token check for a well-formed Bearer token" do
      token = Tina4::Auth.get_token({ "sub" => "api-client" })
      status, _h, body = call("POST", "/transfer", { "HTTP_AUTHORIZATION" => "Bearer #{token}" })
      expect(status).to eq(200), body
    end

    # The scheme name is case-insensitive (RFC 9110 s11.1): the CSRF check
    # reads it with the same helper as the route gate.
    %w[bearer BEARER BeArEr].each do |scheme|
      it "skips the form token check for the scheme written #{scheme.inspect}" do
        token = Tina4::Auth.get_token({ "sub" => "api-client" })
        status, _h, body = call("POST", "/transfer", { "HTTP_AUTHORIZATION" => "#{scheme} #{token}" })
        expect(status).to eq(200), body
        status, _h, body = call("POST", "/public-write", { "HTTP_AUTHORIZATION" => "#{scheme} #{api_key}" })
        expect(status).to eq(200), body
      end
    end

    it "does not skip the check for a padded value after a lower-case scheme" do
      cookie = victim_cookie
      header = { "HTTP_AUTHORIZATION" => "bearer #{Tina4::Auth.get_token({ "sub" => "someone-else" })} " }
      status, _h, body = call("POST", "/public-write", cookie.merge(header))
      expect(status).to eq(403), body
    end
  end

  describe "a role or permission guard on a route also marked public" do
    before(:each) do
      ENV["TINA4_CSRF"] = "false" # only the route gate decides here
      Tina4::Router.post("/purge-a") { |_req, res| res.json({ ran: true }) }.role("admin").no_auth
      Tina4::Router.post("/purge-b") { |_req, res| res.json({ ran: true }) }.no_auth.role("admin")
      Tina4::Router.post("/purge-p") { |_req, res| res.json({ ran: true }) }.can("orders.delete").no_auth
      Tina4::Router.get("/report-a") { |_req, res| res.json({ ran: true }) }.role("admin").no_auth
      # Auth switched off on the route object itself, after the guard.
      Tina4::Router.post("/purge-o") { |_req, res| res.json({ ran: true }) }.role("admin").auth_required = false
    end

    [%w[POST /purge-a], %w[POST /purge-b], %w[POST /purge-p], %w[GET /report-a], %w[POST /purge-o]].each do |method, path|
      it "refuses an anonymous #{method} #{path}" do
        status, _h, body = call(method, path)
        expect(status).to eq(401), body
        expect(body).not_to include("ran")
      end
    end

    it "reports a guarded public route as needing a token" do
      route = Tina4::Router.post("/purge-l") { |_req, res| res.json({ ran: true }) }.role("admin").no_auth
      expect(route.auth_required).to be(true)
    end

    it "is documented by Swagger as needing a token" do
      spec = Tina4::Swagger.generate
      [%w[/purge-a post], %w[/purge-b post], %w[/purge-p post], %w[/report-a get], %w[/purge-o post]].each do |path, method|
        operation = spec["paths"][path][method]
        expect(operation["security"]).not_to be_nil, "#{method} #{path} documented as public"
        expect(operation["security"]).not_to be_empty, "#{method} #{path} documented as public"
      end
      expect(spec["paths"]["/public-write"]["post"]["security"].to_a).to be_empty
    end

    %w[/purge-a /purge-b].each do |path|
      it "admits the right role and refuses the wrong one on #{path}" do
        admin = Tina4::Auth.get_token({ "sub" => "a", "roles" => ["admin"] })
        user = Tina4::Auth.get_token({ "sub" => "u", "roles" => ["user"] })
        expect(call("POST", path, { "HTTP_AUTHORIZATION" => "Bearer #{admin}" })[0]).to eq(200)
        expect(call("POST", path, { "HTTP_AUTHORIZATION" => "Bearer #{user}" })[0]).to eq(403)
      end
    end
  end

  it "states in the sample settings file the CSRF default the code uses" do
    example = File.expand_path("../example/.env.example", __dir__)
    lines = File.readlines(example, chomp: true).select { |l| l.include?("TINA4_CSRF=") }
    expect(lines.size).to eq(1)
    expect(lines.first).to start_with("# TINA4_CSRF=false")
    expect(lines.first).to include("off by default")

    ENV.delete("TINA4_CSRF")
    Tina4::Middleware.clear!
    expect(Tina4::CsrfMiddleware.attach_from_env).to be(false)
  end

  describe "a write authenticated by the API key" do
    it "is not asked for a form token on a protected route" do
      status, _h, body = call("POST", "/transfer", { "HTTP_AUTHORIZATION" => "Bearer #{api_key}" })
      expect(status).to eq(200), body
    end

    it "is not asked for a form token on a public route" do
      status, _h, body = call("POST", "/public-write", { "HTTP_AUTHORIZATION" => "Bearer #{api_key}" })
      expect(status).to eq(200), body
    end

    it "does not skip the check with a wrong key" do
      expect(call("POST", "/public-write", { "HTTP_AUTHORIZATION" => "Bearer #{'X' * 40}" })[0]).to eq(403)
    end
  end
end
