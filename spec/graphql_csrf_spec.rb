# frozen_string_literal: true

# The built-in GraphQL route: public, and CSRF-safe without a login.
#
# POST /graphql is public, as in Python (@noauth), PHP (register()->noAuth())
# and Node.js (.noAuth()): a POST with no bearer token runs. Until this change
# Ruby answered 401, because `Tina4.post path, auth: false` drops only the bearer
# auth handler and a write route keeps its own auth_required flag until .no_auth
# clears it.
#
# Public must not mean forgeable. A browser sends a cross-site POST without a
# CORS preflight only when its media type is text/plain, form-urlencoded or
# multipart (the Fetch standard's CORS-safelisted Content-Type). So the route
# takes ONLY application/json - the media type before any ';', trimmed and
# compared case-insensitively - and answers 415 to anything else, including a
# header that merely mentions application/json somewhere other than its type.
#
# The route does NOT opt out of CSRF (.no_csrf): with TINA4_CSRF on, a browser
# POST still needs a form token, and an API client its bearer token - the same
# answers as a public write route in the other three.
#
# GET stays query-only: a cross-site GET carries the victim's cookies, so a
# mutation over GET is refused.
#
# Real Tina4::RackApp front controller via TestClient, a real session store and
# the real CsrfMiddleware. No mocks. The same matrix against real servers of all
# four frameworks: ~/t4w/gqlpublic-matrix/matrix.sh on the lab.
require "spec_helper"
require "cgi"
require "tmpdir"
require "fileutils"

RSpec.describe "GraphQL route: public and CSRF-safe" do
  let(:client) { Tina4::TestClient.new }
  let(:mutation) { JSON.generate({ query: "mutation { bump }" }) }

  before do
    @tmp_dir = Dir.mktmpdir("tina4_graphql_csrf")
    @saved_env = %w[TINA4_CSRF TINA4_SECRET TINA4_SESSION_PATH].to_h { |k| [k, ENV[k]] }
    ENV.delete("TINA4_CSRF")
    ENV["TINA4_SECRET"] = "graphql-csrf-spec-secret-0123456789abcdef"
    ENV["TINA4_SESSION_PATH"] = File.join(@tmp_dir, "sessions")
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    gql = Tina4::GraphQL.new
    gql.schema.add_query("ping", {}, "String") { |_r, _a, _c| "pong" }
    gql.schema.add_mutation("bump", {}, "String") { |_r, _a, _c| "bumped" }
    gql.register_route("/graphql")
    # A real session, so a request can carry a real session cookie.
    Tina4::Router.get("/gqlpublic-login") do |request, response|
      request.session.set("user", "victim")
      response.json({ ok: true })
    end
  end

  after do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(@tmp_dir)
  end

  def body_of(resp)
    Tina4.parse_json(resp.body)
  rescue StandardError
    {}
  end

  def post_as(content_type, body = mutation, headers = {})
    client.post("/graphql", body: body, headers: { "Content-Type" => content_type }.merge(headers))
  end

  def session_cookie
    resp = client.get("/gqlpublic-login")
    cookie = resp.get_all("set-cookie").flat_map { |v| v.to_s.split("\n") }
                 .find { |c| c.start_with?("tina4_session=") }
    expect(cookie).not_to be_nil, "the login route set no session cookie"
    { "Cookie" => cookie.split(";", 2).first }
  end

  def bearer
    { "Authorization" => "Bearer #{Tina4::Auth.get_token({ 'sub' => 'api-client' })}" }
  end

  describe "the POST route is public" do
    it "answers a query POSTed with no bearer token" do
      resp = client.post("/graphql", json: { query: "{ ping }" })
      expect(resp.status).to eq(200), "status=#{resp.status} body=#{resp.body[0, 200]}"
      expect(body_of(resp).dig("data", "ping")).to eq("pong")
    end

    it "runs a mutation POSTed with no bearer token" do
      resp = client.post("/graphql", json: { query: "mutation { bump }" })
      expect(resp.status).to eq(200), "status=#{resp.status} body=#{resp.body[0, 200]}"
      expect(body_of(resp).dig("data", "bump")).to eq("bumped")
    end

    it "runs the same with a real session cookie" do
      resp = post_as("application/json", mutation, session_cookie)
      expect(resp.status).to eq(200)
      expect(body_of(resp).dig("data", "bump")).to eq("bumped")
    end

    it "is registered with neither gate nor a CSRF opt-out" do
      route, _params = Tina4::Router.find_route("POST", "/graphql")
      expect(route.requires_auth?).to be(false)
      expect(route.no_csrf?).to be(false)
    end
  end

  describe "only application/json gets in" do
    ["application/json; charset=utf-8", "Application/JSON", "  application/json  ;charset=utf-8"].each do |type|
      it "accepts #{type.inspect}" do
        resp = post_as(type)
        expect(resp.status).to eq(200), "status=#{resp.status} body=#{resp.body[0, 200]}"
        expect(body_of(resp).dig("data", "bump")).to eq("bumped")
      end
    end

    {
      "text/plain" => "a cross-site form can send it with no preflight",
      "application/x-www-form-urlencoded" => "the default enctype of a cross-site HTML form",
      "multipart/form-data; boundary=x" => "a cross-site form can send it with no preflight",
      "text/plain; application/json" => "the media type is text/plain",
      "text/plain; x=application/json" => "the JSON type is only a parameter value",
      "application/jsonx" => "a different media type that starts the same",
      "" => "no media type at all"
    }.each do |type, why|
      it "answers 415 to #{type.inspect} (#{why})" do
        body = type.start_with?("application/x-www-form-urlencoded") ? "query=mutation%20%7B%20bump%20%7D" : mutation
        resp = post_as(type, body, session_cookie)
        expect(resp.status).to eq(415), "#{type.inspect} reached the resolver. status=#{resp.status} body=#{resp.body[0, 200]}"
        expect(body_of(resp).dig("data", "bump")).to be_nil
        expect(body_of(resp)["errors"].map { |e| e["message"] }).to eq(["GraphQL requires a Content-Type of application/json"])
      end
    end
  end

  describe "with TINA4_CSRF on, the route stays CSRF-protected" do
    before do
      ENV["TINA4_CSRF"] = "true"
      expect(Tina4::CsrfMiddleware.attach_from_env).to be(true)
    end

    it "refuses a JSON POST with no form token (403)" do
      resp = post_as("application/json", mutation, session_cookie)
      expect(resp.status).to eq(403), "status=#{resp.status} body=#{resp.body[0, 200]}"
      expect(body_of(resp)["code"]).to eq("CSRF_INVALID")
    end

    it "refuses a JSON POST with a bad form token (403)" do
      resp = post_as("application/json", mutation, session_cookie.merge("X-Form-Token" => "not-a-real-token"))
      expect(resp.status).to eq(403), "status=#{resp.status} body=#{resp.body[0, 200]}"
      expect(body_of(resp)["code"]).to eq("CSRF_INVALID")
    end

    it "runs a JSON POST from an API client with a bearer token" do
      resp = post_as("application/json", mutation, bearer)
      expect(resp.status).to eq(200), "status=#{resp.status} body=#{resp.body[0, 200]}"
      expect(body_of(resp).dig("data", "bump")).to eq("bumped")
    end
  end

  describe "GET is for queries only" do
    it "refuses a mutation over GET" do
      resp = client.get("/graphql?query=#{CGI.escape('mutation { bump }')}")
      messages = (body_of(resp)["errors"] || []).map { |e| e["message"] }.join(" ")
      expect(messages).to include("Mutations are not allowed over GET"),
                           "GET ran a mutation (CSRF). errors=#{messages.inspect}"
    end

    it "runs an ordinary query over GET" do
      resp = client.get("/graphql?query=#{CGI.escape('{ ping }')}")
      expect(body_of(resp).dig("data", "ping")).to eq("pong")
    end
  end

  it "parses the media type the way the route does" do
    expect(Tina4::GraphQL.json_media_type?("application/json")).to be(true)
    expect(Tina4::GraphQL.json_media_type?(" APPLICATION/JSON ; charset=utf-8")).to be(true)
    expect(Tina4::GraphQL.json_media_type?("text/plain; application/json")).to be(false)
    expect(Tina4::GraphQL.json_media_type?("application/json-patch+json")).to be(false)
    expect(Tina4::GraphQL.json_media_type?(nil)).to be(false)
  end
end
