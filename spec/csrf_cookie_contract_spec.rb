# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# The signed CSRF cookie - the runner for the ADR-0119 cases of csrf_contract.json.
#
# spec/fixtures/csrf_contract.json is a byte-identical copy of
# tina4-documentation/plan/v3/fixtures/csrf_contract.json; the Python, PHP and
# Node suites read the same file and carry the same case names.
#
# A visitor with no session gets a form token bound to the signed tina4_csrf
# cookie, and nothing is stored in the session store. A visitor with a session
# keeps the session binding. A page that carries a cookie-bound token is never
# cached. Every case runs against a REAL Tina4::WebServer: real HTTP, real
# cookies on real requests, the real response cache. The signature and the
# binding are checked with an independent OpenSSL::HMAC, never with the
# framework's own helper.

require "spec_helper"
require "net/http"
require "socket"
require "tmpdir"
require "fileutils"
require "json"
require "openssl"
require "base64"

RSpec.describe "CSRF cookie contract (csrf_contract.json, ADR-0119)" do
  fixture = JSON.parse(File.read(File.join(__dir__, "fixtures", "csrf_contract.json")))
  cookie_spec = fixture.fetch("csrf_cookie")
  cookie_name = cookie_spec.fetch("name")
  secret = "csrf-cookie-contract-secret-0123456789abcdef"

  let(:cookie_spec) { cookie_spec }
  let(:cookie_name) { cookie_name }
  let(:secret) { secret }

  def b64(data)
    Base64.urlsafe_encode64(data, padding: false)
  end

  def mac(label, value)
    b64(OpenSSL::HMAC.digest("SHA256", secret, label + value))
  end

  def signature_of(value)
    mac("tina4-csrf-cookie|", value)
  end

  def binding_of(value)
    mac("tina4-csrf-binding|", value)
  end

  def claims(token)
    body = token.split(".")[1]
    JSON.parse(Base64.urlsafe_decode64(body + ("=" * (-body.length % 4))))
  end

  def stored_sessions
    Dir.exist?(@sessions) ? Dir.children(@sessions).sort : []
  end

  # One cookie jar sent with every request over a real socket.
  class CsrfCookieBrowser
    attr_reader :cookies, :set_cookies, :headers

    def initialize(port, cookie_name)
      @port = port
      @cookie_name = cookie_name
      @cookies = {}
      @set_cookies = []
      @headers = {}
    end

    def request(method, path, body: nil, extra: {})
      Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 15) do |http|
        req = method == "POST" ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
        extra.each { |k, v| req[k] = v }
        req["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
        if body
          req["Content-Type"] = "application/json"
          req.body = JSON.generate(body)
        end
        response = http.request(req)
        @set_cookies = response.get_fields("set-cookie") || []
        @headers = response.each_header.to_h.reject { |k, _| k == "set-cookie" }
        @set_cookies.each do |line|
          name, rest = line.split("=", 2)
          @cookies[name] = rest.split(";", 2).first
        end
        [response.code.to_i, response.body.to_s]
      end
    end

    def token(path = "/csrf-cookie/form", extra: {})
      status, text = request("GET", path, extra: extra)
      raise "GET #{path} answered #{status}: #{text}" unless status == 200

      token = text.strip
      raise "not a token: #{token}" unless token.match?(/\A[\w-]+\.[\w-]+\.[\w-]+\z/)

      token
    end

    def csrf_set_cookie
      @set_cookies.find { |line| line.start_with?("#{@cookie_name}=") }
    end

    def post(token)
      request("POST", "/csrf-cookie/contact", body: { "formToken" => token })[0]
    end
  end

  def browser
    CsrfCookieBrowser.new(@port, cookie_name)
  end

  before(:all) do
    @saved_env = %w[TINA4_CSRF TINA4_SECRET TINA4_SESSION_PATH TINA4_SESSION_BACKEND TINA4_TRUSTED_PROXIES
                    TINA4_SESSION_SECURE TINA4_SESSION_SAMESITE TINA4_CACHE_BACKEND TINA4_OVERRIDE_CLIENT
                    TINA4_NO_AI_PORT TINA4_DEBUG].to_h { |k| [k, ENV[k]] }
    @dir = Dir.mktmpdir("tina4-csrf-cookie-contract")
    @sessions = File.join(@dir, "sessions")
    ENV["TINA4_CSRF"] = "true"
    ENV["TINA4_SECRET"] = secret
    ENV["TINA4_SESSION_PATH"] = @sessions
    ENV["TINA4_SESSION_BACKEND"] = "file"
    ENV["TINA4_TRUSTED_PROXIES"] = "127.0.0.1"
    ENV["TINA4_CACHE_BACKEND"] = "memory"
    ENV["TINA4_OVERRIDE_CLIENT"] = "true"
    ENV["TINA4_NO_AI_PORT"] = "true"
    ENV.delete("TINA4_SESSION_SECURE")
    ENV.delete("TINA4_SESSION_SAMESITE")
    ENV.delete("TINA4_DEBUG")
    server = TCPServer.new("127.0.0.1", 0)
    @port = server.addr[1]
    server.close
    @server = Tina4::WebServer.new(Tina4::RackApp.new(root_dir: @dir), host: "127.0.0.1", port: @port)
    @thread = Thread.new { @server.start }
    deadline = Time.now + 10
    begin
      TCPSocket.new("127.0.0.1", @port).close
    rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL
      raise "server never came up" if Time.now > deadline

      sleep 0.05
      retry
    end
  end

  after(:all) do
    @server&.stop
    @thread&.join(5)
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4::Middleware.use(Tina4::CsrfMiddleware)
    render = -> { Tina4::Frond.new.render_string("{{ form_token_value() }}") }
    Tina4::Router.get("/csrf-cookie/form") { |_request, response| response.html(render.call) }
    Tina4::Router.get("/csrf-cookie/public-form") do |_request, response|
      response.header("Cache-Control", "public, max-age=600")
      response.html(render.call)
    end
    Tina4::Router.get("/csrf-cookie/login") do |request, response|
      request.session.set("user", "visitor")
      response.json({ "signed_in" => true })
    end
    Tina4::Router.get("/csrf-cookie/cached-form", middleware: ["ResponseCache:60"]) do |_request, response|
      response.html(render.call)
    end
    Tina4::Router.get("/csrf-cookie/cached-plain", middleware: ["ResponseCache:60"]) do |_request, response|
      response.json({ "plain" => true })
    end
    Tina4::Router.post("/csrf-cookie/contact") { |_request, response| response.json({ "sent" => true }) }.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
  end

  # -- csrf-anon-cookie-issued ------------------------------------------------

  it "an anonymous form render sets the signed csrf cookie" do
    visitor = browser
    token = visitor.token

    set_cookie = visitor.csrf_set_cookie
    expect(set_cookie).not_to be_nil
    pair, *attributes = set_cookie.split(";").map(&:strip)
    value, signature = pair.split("=", 2)[1].split(".")
    expect(value).to match(/\A[A-Za-z0-9_-]{43}\z/)
    expect(signature).to eq(signature_of(value))
    expect(attributes).to eq(cookie_spec["attributes"])

    payload = claims(token)
    expect(payload["type"]).to eq("form")
    expect(payload).not_to have_key("session_id")
    expect(payload[cookie_spec["binding_claim"]]).to eq(binding_of(value))
    expect(token).not_to include(value)
    expect(visitor.set_cookies.grep(/\Atina4_session=/)).to be_empty
  end

  it "the csrf cookie is secure on an https request" do
    plain = browser
    https = browser
    plain.token
    https.token(extra: { "X-Forwarded-Proto" => "https" })

    expect(plain.csrf_set_cookie.split(";").map(&:strip)).not_to include("Secure")
    expect(https.csrf_set_cookie.split(";").map(&:strip)[1..]).to eq(cookie_spec["attributes"] + ["Secure"])
  end

  it "an anonymous form render stores no session" do
    before = stored_sessions
    visitor = browser
    3.times { visitor.token }
    browser.token

    expect(stored_sessions).to eq(before)
    expect(visitor.cookies).not_to have_key("tina4_session")
  end

  it "a valid csrf cookie is reused not reissued" do
    visitor = browser
    first = visitor.token
    cookie = visitor.cookies[cookie_name]
    second = visitor.token

    expect(visitor.csrf_set_cookie).to be_nil
    expect(visitor.cookies[cookie_name]).to eq(cookie)
    expect(claims(second)[cookie_spec["binding_claim"]]).to eq(claims(first)[cookie_spec["binding_claim"]])
    expect(visitor.post(first)).to eq(200)
    expect(visitor.post(second)).to eq(200)
  end

  it "the csrf cookie and binding match the known answer" do
    answer = cookie_spec["known_answer"]
    expect(Tina4::CsrfCookie::COOKIE_NAME).to eq(cookie_name)
    expect(Tina4::CsrfCookie::BINDING_CLAIM).to eq(cookie_spec["binding_claim"])
    expect(Tina4::CsrfCookie.sign(answer["value"], answer["secret"])).to eq(answer["cookie"])
    expect(Tina4::CsrfCookie.binding(answer["value"], answer["secret"])).to eq(answer["binding"])
    expect(Tina4::CsrfCookie.verified_value(answer["cookie"], answer["secret"])).to eq(answer["value"])
    expect(Tina4::CsrfCookie.verified_value(answer["cookie"], "#{answer['secret']}x")).to be_nil
    expect(Tina4::CsrfCookie.new_value.length).to eq(43)
  end

  # -- csrf-anon-cookie-binding -----------------------------------------------

  it "an anonymous form token with its csrf cookie passes" do
    visitor = browser
    expect(visitor.post(visitor.token)).to eq(200)
  end

  it "an anonymous form token without its csrf cookie is rejected" do
    visitor = browser
    token = visitor.token
    visitor.cookies.delete(cookie_name)

    status, text = visitor.request("POST", "/csrf-cookie/contact", body: { "formToken" => token })
    expect(status).to eq(403)
    expect(text).to include("CSRF_INVALID")
  end

  it "a tampered csrf cookie is rejected" do
    visitor = browser
    token = visitor.token
    value, signature = visitor.cookies[cookie_name].split(".")
    visitor.cookies[cookie_name] = "#{value}.#{signature[0] == 'A' ? 'B' : 'A'}#{signature[1..]}"

    expect(visitor.post(token)).to eq(403)
  end

  it "an unsigned csrf cookie is rejected" do
    visitor = browser
    token = visitor.token
    visitor.cookies[cookie_name] = visitor.cookies[cookie_name].split(".").first

    expect(visitor.post(token)).to eq(403)
  end

  it "a csrf cookie from another visitor is rejected" do
    victim = browser
    attacker = browser
    victim.token
    stolen = attacker.token
    attacker.cookies[cookie_name] = victim.cookies[cookie_name]

    expect(attacker.post(stolen)).to eq(403)
  end

  # -- csrf-session-wins ------------------------------------------------------

  it "a visitor with a session gets a session bound token and no csrf cookie" do
    visitor = browser
    visitor.request("GET", "/csrf-cookie/login")
    expect(visitor.cookies).to have_key("tina4_session")
    token = visitor.token

    expect(visitor.csrf_set_cookie).to be_nil
    expect(visitor.cookies).not_to have_key(cookie_name)
    payload = claims(token)
    expect(payload["session_id"].to_s).not_to be_empty
    expect(payload).not_to have_key(cookie_spec["binding_claim"])
    expect(visitor.post(token)).to eq(200)
  end

  # -- csrf-cookie-page-never-cached ------------------------------------------

  it "a page that issues the csrf cookie is marked no store" do
    visitor = browser
    visitor.token
    expect(visitor.csrf_set_cookie).not_to be_nil
    expect(visitor.headers["cache-control"]).to eq(cookie_spec["cache_control"])

    # A Cache-Control the route set does not reopen the page to caches.
    other = browser
    other.token("/csrf-cookie/public-form")
    expect(other.csrf_set_cookie).not_to be_nil
    expect(other.headers["cache-control"]).to eq(cookie_spec["cache_control"])
  end

  it "a page that reuses the csrf cookie is still marked no store" do
    visitor = browser
    visitor.token
    visitor.token
    expect(visitor.csrf_set_cookie).to be_nil
    expect(visitor.headers["cache-control"]).to eq(cookie_spec["cache_control"])
  end

  it "a page that issues the csrf cookie is never stored by the response cache" do
    # The cache is live on this server: a plain page is stored and served again.
    browser.request("GET", "/csrf-cookie/cached-plain")
    probe = browser
    probe.request("GET", "/csrf-cookie/cached-plain")
    expect(probe.headers["x-cache"]).to eq("HIT")

    first = browser
    second = browser
    first_token = first.token("/csrf-cookie/cached-form")
    second_token = second.token("/csrf-cookie/cached-form")
    expect(second.headers["x-cache"]).not_to eq("HIT")
    expect(second.csrf_set_cookie).not_to be_nil
    expect(second_token).not_to eq(first_token)
    expect(first.post(first_token)).to eq(200)
    expect(second.post(second_token)).to eq(200)
  end
end
