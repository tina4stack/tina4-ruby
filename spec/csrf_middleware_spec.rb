# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "base64"
require "openssl"
require "json"
require_relative "support/real_env"
require_relative "support/spec_browser"

# Behavioural tests for CsrfMiddleware -- CSRF token enforcement on
# state-changing requests. Feature 37.
#
# Every request is DISPATCHED: Tina4::TestClient drives the real RackApp front
# controller with CsrfMiddleware attached as global middleware, so the
# middleware sees the Request, the matched Route and the session the pipeline
# builds -- never one assembled or injected by the test. A session exists
# because a page stored something in it and the browser sent the cookie back;
# a "foreign" session is another browser's. Tokens are real RS256 JWTs from
# Tina4::Auth or the real Frond generator.
#
# Driving the middleware by hand (a Request built from an env, a session and a
# route put onto it) is what hid three real bugs against the live pipeline in
# the past: the no_auth skip read request.handler (never set on a real
# request), the session binding read session.session_id (a real Tina4::Session
# exposes get_session_id) and the query-string check read request.params (which
# merges the body). Dispatch catches all three.
RSpec.describe Tina4::CsrfMiddleware do
  let(:tmp_dir) { Dir.mktmpdir("tina4_csrf_test") }
  let(:client) { Tina4::TestClient.new(Tina4::RackApp.new(root_dir: tmp_dir)) }

  # A real application middleware that ends the session on one path, before
  # CsrfMiddleware runs -- the only way a dispatched request reaches the CSRF
  # check with no session at all (every other request has one).
  let(:session_ender) do
    Class.new do
      def self.before_end_session(request, response)
        request.session.destroy if request.path == "/__csrf/ended"
        [request, response]
      end
    end
  end

  before(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    # A real signing secret so the SEC-01 blank-secret HARD-FAIL does not fire for
    # the behavioural cases (they exercise token validation, not the fail-closed
    # gate). The two SEC-01 cases unset it deliberately. Mirrors Python's autouse
    # fixture (TINA4_SECRET = "test-csrf-secret-0123456789abcde").
    set_real_env(
      "TINA4_SECRET" => "test-csrf-secret-0123456789abcde",
      "TINA4_SESSION_PATH" => File.join(tmp_dir, "sessions"),
      "TINA4_CSRF" => nil
    )
    # An RS256 key pair provisioned in tmp_dir: every token here is RS256.
    Tina4::Auth.keys_root = tmp_dir
    Tina4::Auth.setup(tmp_dir)
    # No ambient session binding on Frond-generated tokens unless a test asks.
    @saved_fallback_id = Tina4::Frond.form_token_session_id
    Tina4::Frond.form_token_session_id = ""

    # A page: keeps the visitor's session and renders a form token bound to it.
    Tina4::Router.get("/__csrf/page") do |request, response|
      request.session.set("seen", true)
      response.html(Tina4::Frond.new.render_string("{{ form_token_value() }}"))
    end
    # A PUBLIC write route (.no_auth): CSRF alone decides it (#265 -- .no_auth
    # no longer skips CSRF). Every write method, so each one is dispatched.
    %i[post put patch delete].each do |verb|
      Tina4::Router.public_send(verb, "/__csrf/public") { |_req, res| res.json({ ok: true }) }.no_auth
    end
    Tina4::Router.post("/__csrf/ended") { |_req, res| res.json({ ok: true }) }.no_auth
    # Safe methods, each with its own route so the post-match middleware runs.
    Tina4::Router.get("/__csrf/safe") { |_req, res| res.json({ ok: true }) }
    Tina4::Router.head("/__csrf/safe") { |_req, res| res.json({ ok: true }) }
    Tina4::Router.options("/__csrf/safe") { |_req, res| res.json({ ok: true }) }
    # A write route that opts OUT of CSRF with .no_csrf (webhook).
    Tina4::Router.post("/__csrf/webhook") { |_req, res| res.json({ ok: true }) }.no_auth.no_csrf
    # A secured write route (auth_required stays true by default).
    Tina4::Router.post("/__csrf/guarded") { |_req, res| res.json({ ok: true }) }

    Tina4::Middleware.use(session_ender)
    Tina4::Middleware.use(Tina4::CsrfMiddleware)
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4::Frond.form_token_session_id = @saved_fallback_id
    Tina4::Auth.keys_root = Dir.pwd
    FileUtils.rm_rf(tmp_dir)
  end

  # ── Helpers ────────────────────────────────────────────────────

  # A browser that has opened a page, so it holds a session cookie.
  def visitor
    browser = SpecBrowser.new(client)
    expect(browser.get("/__csrf/page").status).to eq(200)
    expect(browser.session_id).not_to be_nil, "the page set no session cookie"
    browser
  end

  # A form token bound to +browser+'s own session.
  def form_token(browser, claims = {})
    Tina4::Auth.get_token({ "type" => "form", "session_id" => browser.session_id }.merge(claims))
  end

  # A form token with NO session_id claim, as a render outside a request mints.
  def unbound_form_token
    Tina4::Auth.get_token({ "type" => "form" })
  end

  # A request with an arbitrary method, through the same TestClient env
  # builder (TestClient has helpers for GET/POST/PUT/PATCH/DELETE only).
  def dispatch(method, path)
    client.__send__(:request, method, path)
  end

  def json_headers
    { "Accept" => "application/json" }
  end

  # ── 1. Skips GET requests ──────────────────────────────────────

  it "skips GET requests" do
    expect(dispatch("GET", "/__csrf/safe").status).to eq(200)
  end

  # ── 2. Skips HEAD requests ─────────────────────────────────────

  it "skips HEAD requests" do
    expect(dispatch("HEAD", "/__csrf/safe").status).to eq(200)
  end

  # ── 3. Skips OPTIONS requests ──────────────────────────────────

  it "skips OPTIONS requests" do
    expect(dispatch("OPTIONS", "/__csrf/safe").status).to eq(200)
  end

  # ── 4. Blocks POST without token — returns 403 ────────────────

  it "blocks POST without token and returns 403" do
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  # ── 5. Accepts formToken in body ───────────────────────────────

  it "accepts formToken in body" do
    browser = visitor
    response = browser.post("/__csrf/public", json: { "formToken" => form_token(browser) })
    expect(response.status).to eq(200)
    expect(response.json["ok"]).to eq(true)
  end

  # ── 6. Accepts X-Form-Token header ────────────────────────────

  it "accepts X-Form-Token header" do
    browser = visitor
    response = browser.post("/__csrf/public", json: {}, headers: { "X-Form-Token" => form_token(browser) })
    expect(response.status).to eq(200)
  end

  # ── 7. Rejects formToken in query params — returns 403 ────────

  it "rejects formToken in query params with 403" do
    browser = visitor
    response = browser.post("/__csrf/public?formToken=#{form_token(browser)}", json: {}, headers: json_headers)
    expect(response.status).to eq(403)

    body_json = response.json
    expect(body_json["error"]).to eq(true)
    expect(body_json["code"]).to eq("CSRF_INVALID")
    expect(body_json["message"]).to include("query string")
  end

  # ── 8. Rejects invalid/expired token — returns 403 ────────────

  it "rejects an invalid token with 403" do
    expect(visitor.post("/__csrf/public", json: { "formToken" => "invalid.token.here" }).status).to eq(403)
  end

  it "rejects an expired token with 403" do
    # An already-expired token, signed with the real key (get_token always
    # stamps its own exp, and a lifetime of 0 or less now means the default).
    now = Time.now.to_i
    token = Tina4::Auth.hmac_encode({ "type" => "form", "iat" => now - 120, "exp" => now - 60 }, ENV["TINA4_SECRET"])
    expect(visitor.post("/__csrf/public", json: { "formToken" => token }).status).to eq(403)
  end

  # ── 9. no_auth stays CSRF-gated; no_csrf is the opt-out (#265) ─────

  it "still gates a no_auth write route without a token (403)" do
    # The #265 regression: a no_auth POST with no token used to pass (CSRF
    # skipped); it must now be blocked 403 like any other write.
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  it "passes a no_auth write route carrying a valid form token" do
    browser = visitor
    expect(browser.post("/__csrf/public", json: { "formToken" => form_token(browser) }).status).to eq(200)
  end

  it "skips routes marked no_csrf" do
    expect(visitor.post("/__csrf/webhook", json: {}).status).to eq(200)
  end

  # ── 10. Skips Bearer auth requests ─────────────────────────────

  it "skips requests with a valid Bearer token" do
    bearer = Tina4::Auth.get_token({ "user_id" => 1 })
    response = visitor.post("/__csrf/public", json: {}, headers: { "Authorization" => "Bearer #{bearer}" })
    expect(response.status).to eq(200)
  end

  # ── 11. Rejects token with wrong session_id — returns 403 ─────

  it "rejects token with wrong session_id" do
    owner = visitor
    other = visitor
    expect(other.post("/__csrf/public", json: { "formToken" => form_token(owner) }).status).to eq(403)
  end

  # ── 12. Accepts token with matching session_id ─────────────────

  it "accepts token with matching session_id" do
    browser = visitor
    token = form_token(browser)
    expect(Tina4::Auth.valid_token(token)["session_id"]).to eq(browser.session_id)
    expect(browser.post("/__csrf/public", json: { "formToken" => token }).status).to eq(200)
  end

  # ── 13. PUT without token returns 403 ─────────────────────────

  it "blocks PUT without token and returns 403" do
    expect(visitor.put("/__csrf/public", json: {}).status).to eq(403)
  end

  # ── 14. DELETE without token returns 403 ──────────────────────

  it "blocks DELETE without token and returns 403" do
    expect(visitor.delete("/__csrf/public").status).to eq(403)
  end

  # ── 15. PUT with valid body token passes ──────────────────────

  it "accepts formToken in body for PUT" do
    browser = visitor
    expect(browser.put("/__csrf/public", json: { "formToken" => form_token(browser) }).status).to eq(200)
  end

  # ── 16. Header used when body has no token ────────────────────

  it "accepts X-Form-Token header when body has no formToken" do
    browser = visitor
    response = browser.post("/__csrf/public", json: { "name" => "Alice" },
                                              headers: { "X-Form-Token" => form_token(browser) })
    expect(response.status).to eq(200)
  end

  # ── 17. Wrong secret token returns 403 ────────────────────────

  it "rejects a token signed with a wrong secret" do
    # Mint with a DIFFERENT real key pair (its own directory), then switch back
    # to this app's pair -- a real cross-key rejection.
    browser = visitor
    wrong_dir = Dir.mktmpdir("tina4_csrf_wrong")
    begin
      Tina4::Auth.keys_root = wrong_dir
      Tina4::Auth.setup(wrong_dir)
      wrong_token = form_token(browser)
      Tina4::Auth.keys_root = tmp_dir
      expect(Tina4::Auth.valid_token(wrong_token)).to be_nil, "CONTROL: the two key pairs are the same"

      expect(browser.post("/__csrf/public", json: { "formToken" => wrong_token }).status).to eq(403)
    ensure
      Tina4::Auth.keys_root = tmp_dir
      FileUtils.rm_rf(wrong_dir)
    end
  end

  # ── 18. Handler without noauth requires CSRF ──────────────────

  it "requires CSRF when handler has no_auth false" do
    # A secured route (auth_required true) still requires a token: the CSRF
    # check runs before the auth gate, so this is 403, not 401.
    expect(visitor.post("/__csrf/guarded", json: {}).status).to eq(403)
  end

  # ── 19. Invalid Bearer does not skip CSRF ─────────────────────

  it "does not skip CSRF for an invalid Bearer token" do
    response = visitor.post("/__csrf/public", json: {}, headers: { "Authorization" => "Bearer invalid-token-here" })
    expect(response.status).to eq(403)
  end

  # ── 20. Token without session_id: binding cannot be skipped ───

  it "rejects a token without a session_id claim on a request that has a session" do
    response = visitor.post("/__csrf/public", json: { "formToken" => unbound_form_token }, headers: json_headers)
    expect(response.status).to eq(403)
    expect(response.json["code"]).to eq("CSRF_INVALID")
  end

  it "accepts a token without a session_id claim on a request with no session" do
    response = visitor.post("/__csrf/ended", json: { "formToken" => unbound_form_token })
    expect(response.status).to eq(200)
  end

  it "rejects a bound token when the request session id cannot be resolved" do
    browser = visitor
    response = browser.post("/__csrf/ended", json: { "formToken" => form_token(browser) }, headers: json_headers)
    expect(response.status).to eq(403)
    expect(response.json["code"]).to eq("CSRF_INVALID")
  end

  # ── 21. CSRF disabled via env false ───────────────────────────

  it "skips CSRF when TINA4_CSRF=false" do
    set_real_env("TINA4_CSRF" => "false")
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(200)
  end

  # ── 22. CSRF default on without env ───────────────────────────

  it "enforces CSRF by default when TINA4_CSRF is not set" do
    set_real_env("TINA4_CSRF" => nil)
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  # ── 23. CSRF enabled via env true ─────────────────────────────

  it "enforces CSRF when TINA4_CSRF=true" do
    set_real_env("TINA4_CSRF" => "true")
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  # ── 24. CSRF disabled via env zero ────────────────────────────

  it "skips CSRF when TINA4_CSRF=0" do
    set_real_env("TINA4_CSRF" => "0")
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(200)
  end

  # ── 25. CSRF disabled via env no ──────────────────────────────

  it "skips CSRF when TINA4_CSRF=no" do
    set_real_env("TINA4_CSRF" => "no")
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(200)
  end

  # ── 26. 403 response has error envelope ───────────────────────

  it "returns error envelope with error and message fields on 403" do
    response = visitor.post("/__csrf/public", json: {}, headers: json_headers)
    expect(response.status).to eq(403)

    body_json = response.json
    expect(body_json["error"]).to eq(true)
    expect(body_json["code"]).to eq("CSRF_INVALID")
    expect(body_json).to have_key("message")
  end

  # ── 27. 403 query param rejection has specific message ────────

  it "returns query string rejection message in error envelope" do
    browser = visitor
    response = browser.post("/__csrf/public?formToken=#{form_token(browser)}", json: {}, headers: json_headers)
    expect(response.status).to eq(403)

    body_json = response.json
    expect(body_json["error"]).to eq(true)
    expect(body_json["code"]).to eq("CSRF_INVALID")
    expect(body_json["message"].downcase).to include("query string")
  end

  # ── 28. Missing token error has descriptive message ───────────

  it "returns descriptive message when no token provided" do
    response = visitor.post("/__csrf/public", json: {}, headers: json_headers)
    expect(response.json["message"]).to include("form token")
  end

  # ── 29. PATCH without token returns 403 ───────────────────────

  it "blocks PATCH without token and returns 403" do
    expect(visitor.patch("/__csrf/public", json: {}).status).to eq(403)
  end

  # ────────────────────────────────────────────────────────────────
  # Cross-framework conformance: the csrf_contract.json invariants.
  #
  # Each `it` description below matches a `case` name in
  # tina4-documentation/plan/v3/fixtures/csrf_contract.json verbatim, so the
  # shared auditor (scripts/audit-contract-fixtures.py) credits this suite. The
  # SAME case names appear in the Python (reference), PHP and Node CSRF suites.
  # Real RS256 (and hand-signed HS256 forgeries), real dispatch, real Frond
  # rendering, real sessions.
  # ────────────────────────────────────────────────────────────────

  # csrf-no-default-secret (SEC-01). Assert the fail-closed MESSAGE, not merely
  # 403 -- a mismatched-signature token would 403 anyway, so the message is what
  # makes these a genuine gate for the blank-secret HARD-FAIL.
  # Sign an HS256 JWT with a raw HMAC, as a forger would. Auth refuses to SIGN
  # with a blank or short key (ADR-0079 s2), so a token made with the retired
  # public "tina4-default-secret" or the blank key is built by hand here: the
  # point is that the middleware REJECTS it.
  def forge_hs256(claims, key)
    now = Time.now.to_i
    b64 = ->(data) { Base64.urlsafe_encode64(data, padding: false) }
    head = b64.call(JSON.generate({ "alg" => "HS256", "typ" => "JWT" }))
    body = b64.call(JSON.generate(claims.merge("iat" => now, "exp" => now + 3600)))
    "#{head}.#{body}.#{b64.call(OpenSSL::HMAC.digest('SHA256', key, "#{head}.#{body}"))}"
  end

  it "forged default secret token is rejected" do
    browser = visitor
    set_real_env("TINA4_SECRET" => nil)
    forged = forge_hs256({ "type" => "form" }, "tina4-default-secret")
    response = browser.post("/__csrf/public", json: { "formToken" => forged }, headers: json_headers)
    expect(response.status).to eq(403)
    expect(response.json["message"]).to include("TINA4_SECRET is not set")
  end

  it "forged blank secret token is rejected" do
    browser = visitor
    set_real_env("TINA4_SECRET" => nil)
    forged = forge_hs256({ "type" => "form" }, "")
    response = browser.post("/__csrf/public", json: { "formToken" => forged }, headers: json_headers)
    expect(response.status).to eq(403)
    expect(response.json["message"]).to include("TINA4_SECRET is not set")
  end

  # csrf-frond-token-validates
  it "a frond emitted form token passes csrf" do
    # The page renders the token during its own request, so Frond binds it to
    # that browser's session; the browser then posts it back.
    browser = SpecBrowser.new(client)
    token = browser.get("/__csrf/page").text.strip
    expect(token).to match(/\A[\w-]+\.[\w-]+\.[\w-]+\z/)
    expect(Tina4::Auth.valid_token(token)["session_id"]).to eq(browser.session_id)

    expect(browser.post("/__csrf/public", json: { "formToken" => token }).status).to eq(200)
  end

  # csrf-type-must-be-form
  it "a non form jwt in the form token slot is rejected" do
    # A validly-signed but non-form JWT (e.g. an auth token) must not be accepted
    # in the formToken slot.
    auth_jwt = Tina4::Auth.get_token({ "user_id" => 1 })
    expect(visitor.post("/__csrf/public", json: { "formToken" => auth_jwt }).status).to eq(403)
  end

  # csrf-session-binding: the token one browser's page rendered, posted by
  # another browser with its own session.
  it "a token bound to a foreign session is rejected" do
    owner = SpecBrowser.new(client)
    token = owner.get("/__csrf/page").text.strip
    stranger = visitor

    expect(stranger.post("/__csrf/public", json: { "formToken" => token }).status).to eq(403)
    expect(owner.post("/__csrf/public", json: { "formToken" => token }).status).to eq(200)
  end

  # csrf-safe-methods-skipped
  it "a safe get request skips csrf" do
    expect(visitor.get("/__csrf/safe").status).to eq(200)
  end

  # csrf-write-methods-gated
  it "a post without a token is rejected" do
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  # csrf-noauth-still-gated (CSRF-DEC-03, supersedes csrf-noauth-exempt)
  it "a noauth write route without a token is rejected" do
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  it "a noauth write route with a valid form token passes" do
    browser = visitor
    expect(browser.post("/__csrf/public", json: { "formToken" => form_token(browser) }).status).to eq(200)
  end

  # csrf-no-csrf-exempt (CSRF-DEC-03)
  it "a no csrf write route skips csrf" do
    expect(visitor.post("/__csrf/webhook", json: {}).status).to eq(200)
  end

  # csrf-bearer-exempt
  it "a valid bearer token skips csrf" do
    bearer = Tina4::Auth.get_token({ "user_id" => 1 })
    response = visitor.post("/__csrf/public", json: {}, headers: { "Authorization" => "Bearer #{bearer}" })
    expect(response.status).to eq(200)
  end

  # csrf-query-token-rejected
  it "a form token in the query string is rejected" do
    browser = visitor
    expect(browser.post("/__csrf/public?formToken=#{form_token(browser)}", json: {}).status).to eq(403)
  end

  # csrf-env-attach
  it "csrf is off by default" do
    set_real_env("TINA4_CSRF" => nil)
    Tina4::Middleware.clear!
    expect(Tina4::CsrfMiddleware.attach_from_env).to eq(false)
    expect(Tina4::Middleware.global_middleware).not_to include(Tina4::CsrfMiddleware)
    # Nothing attached, so a token-less write goes through.
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(200)
  end

  it "csrf true attaches the middleware" do
    set_real_env("TINA4_CSRF" => "true")
    Tina4::Middleware.clear!
    expect(Tina4::CsrfMiddleware.attach_from_env).to eq(true)
    expect(Tina4::Middleware.global_middleware).to include(Tina4::CsrfMiddleware)
    expect(visitor.post("/__csrf/public", json: {}).status).to eq(403)
  end

  # csrf-403-envelope
  it "the rejection body is the csrf invalid envelope" do
    response = visitor.post("/__csrf/public", json: {}, headers: json_headers)
    expect(response.status).to eq(403)

    body_json = response.json
    expect(body_json["error"]).to eq(true)
    expect(body_json["code"]).to eq("CSRF_INVALID")
    expect(body_json["status"]).to eq(403)
  end

  # ────────────────────────────────────────────────────────────────
  # Real dispatch pipeline: proves prepare_route_request attaches the matched
  # Route to the request so the no_csrf skip is NOT dead code.
  # ────────────────────────────────────────────────────────────────

  describe "real dispatch pipeline (no_csrf route wiring)" do
    it "a no_csrf write route passes the real CSRF middleware while a guarded one is blocked" do
      set_real_env("TINA4_CSRF" => "true")
      # .no_auth opts out of the write-auth gate; .no_csrf opts out of CSRF so the
      # webhook POST reaches the handler. #265: .no_auth alone would NOT skip CSRF.
      Tina4::Router.post("/__csrf_e2e_webhook") { |_req, res| res.json({ ok: true }) }.no_auth.no_csrf
      Tina4::Router.post("/__csrf_e2e_guarded") { |_req, res| res.json({ ok: true }) }

      webhook_res = client.post("/__csrf_e2e_webhook", json: {})
      guarded_res = client.post("/__csrf_e2e_guarded", json: {})

      # The no_csrf skip fires only because the pipeline attached request.route.
      expect(webhook_res.status).to eq(200)
      expect(webhook_res.json["ok"]).to eq(true)

      # CSRF is active on a guarded write with no token.
      expect(guarded_res.status).to eq(403)
      expect(guarded_res.json["code"]).to eq("CSRF_INVALID")
    end
  end
end
