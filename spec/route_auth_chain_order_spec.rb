# frozen_string_literal: true

# .secure and .no_auth on one route: the last call wins, as in Python's
# @secured/@noauth and (since its fix) Node's .secure()/.noAuth().
#
# It matters for the built-in GraphQL route, which is public: an app that wants
# it locked chains .secure onto it, and that must lock it. Node once left a
# route public after .noAuth().secure(), so the order is pinned here too.
#
# NO MOCKS: a REAL Tina4::WebServer on a free port and REAL HTTP requests.
require "spec_helper"
require "net/http"
require "socket"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe "route auth: .secure and .no_auth, last call wins (real server)" do
  def chain_free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def chain_post(path, headers = {})
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 10) do |http|
      req = Net::HTTP::Post.new(path)
      req["Content-Type"] = "application/json"
      headers.each { |key, value| req[key] = value }
      req.body = path.include?("graphql") ? JSON.generate({ query: "{ ping }" }) : "{}"
      res = http.request(req)
      [res.code.to_i, res.body.to_s]
    end
  end

  def bearer
    { "Authorization" => "Bearer #{Tina4::Auth.get_token({ 'sub' => 'chain-order' })}" }
  end

  before(:all) do
    @saved_env = %w[TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT TINA4_SECRET TINA4_CSRF].to_h { |k| [k, ENV[k]] }
    ENV["TINA4_OVERRIDE_CLIENT"] = "true"
    ENV["TINA4_NO_AI_PORT"] = "true"
    ENV["TINA4_SECRET"] = "route-chain-order-secret-0123456789abcdef"
    ENV.delete("TINA4_CSRF")
    @dir = Dir.mktmpdir("tina4-chain-order")
    @port = chain_free_port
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
    Tina4::Router.post("/chain/noauth-secure") { |_r, response| response.json({ "ran" => true }) }.no_auth.secure
    Tina4::Router.post("/chain/secure-noauth") { |_r, response| response.json({ "ran" => true }) }.secure.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
  end

  it ".no_auth then .secure is secured: 401 without a token" do
    status, body = chain_post("/chain/noauth-secure")
    expect(status).to eq(401), ".secure after .no_auth left the route public. status=#{status} body=#{body[0, 120]}"
  end

  it ".no_auth then .secure still serves a caller with a valid token" do
    status, body = chain_post("/chain/noauth-secure", bearer)
    expect(status).to eq(200), "status=#{status} body=#{body[0, 120]}"
  end

  it ".secure then .no_auth is public: 200 without a token" do
    status, body = chain_post("/chain/secure-noauth")
    expect(status).to eq(200), ".no_auth after .secure left the route secured. status=#{status} body=#{body[0, 120]}"
  end

  describe "the built-in GraphQL POST route" do
    before(:each) do
      gql = Tina4::GraphQL.new
      gql.schema.add_query("ping", {}, "String") { |_r, _a, _c| "pong" }
      gql.register_route("/graphql")
    end

    it "is public as registered" do
      status, body = chain_post("/graphql")
      expect(status).to eq(200), "status=#{status} body=#{body[0, 120]}"
      expect(JSON.parse(body).dig("data", "ping")).to eq("pong")
    end

    it "is locked by chaining .secure onto it" do
      route, _params = Tina4::Router.find_route("POST", "/graphql")
      route.secure
      status, = chain_post("/graphql")
      expect(status).to eq(401), "chaining .secure onto the built-in route left it public"
      status, body = chain_post("/graphql", bearer)
      expect(status).to eq(200), "status=#{status} body=#{body[0, 120]}"
      expect(JSON.parse(body).dig("data", "ping")).to eq("pong")
    end
  end
end
