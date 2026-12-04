# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# MongoDB session store: logins, refusals and the expired-record sweep.
#
# The same cases, with the same names, exist in all four frameworks:
#
# * a store with credentials (in TINA4_SESSION_MONGO_URI, or in
#   TINA4_SESSION_MONGO_USERNAME / TINA4_SESSION_MONGO_PASSWORD) signs in
#   through the official driver (the mongo gem), and a wrong password fails
#   loudly;
# * with credentials and no driver, every operation fails with an error that
#   names the gem, instead of talking to the server without logging in;
# * the built-in client fails loudly when the server refuses a command (here a
#   database name the server will not accept), instead of losing the session;
# * the sweep removes expired records and leaves a record whose stamp is zero.
#
# No test doubles. The server is the real MongoDB the suite already uses
# (TINA4_TEST_MONGO_URI). The login cases create a real user on it: a server
# that does not enforce logins still checks the password of a client that
# offers one. "Without the driver" is a real ruby subprocess whose RubyGems has
# an empty directory to search, so the mongo gem cannot load.

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "securerandom"
require "socket"
require "tmpdir"

RSpec.describe "Session store logins" do
  STORE_LOGIN_SETTINGS = %w[TINA4_SESSION_BACKEND TINA4_SESSION_MONGO_URI TINA4_SESSION_MONGO_URL
                            TINA4_SESSION_MONGO_DB TINA4_SESSION_MONGO_COLLECTION TINA4_SESSION_MONGO_USERNAME
                            TINA4_SESSION_MONGO_PASSWORD TINA4_SESSION_STRICT TINA4_SESSION_TTL].freeze

  let(:mongo_uri) { ENV["TINA4_TEST_MONGO_URI"] || "mongodb://127.0.0.1:27017" }
  let(:address) do
    authority = mongo_uri.sub(%r{\Amongodb://}, "").split("/", 2).first.split("@").last
    host, port = authority.split(":", 2)
    "#{host}:#{port || 27_017}"
  end

  before(:each) do
    @saved_env = STORE_LOGIN_SETTINGS.to_h { |k| [k, ENV[k]] }
    STORE_LOGIN_SETTINGS.each { |k| ENV.delete(k) }
    host, port = address.split(":")
    begin
      Socket.tcp(host, port.to_i, connect_timeout: 2).close
    rescue StandardError
      skip "[needs:mongo] mongo not reachable at #{address}"
    end
    require "mongo"
    Mongo::Logger.logger.level = Logger::WARN
    @observer = Mongo::Client.new(mongo_uri, server_selection_timeout: 5)
    @drop = []
    @login = nil
  end

  after(:each) do
    if @observer
      @observer.use(@login[:database]).database.command(dropUser: @login[:user]) if @login
      @drop.each { |database| @observer.use(database).database.drop }
      @observer.close
    end
    Tina4::SessionHandlers::MongoHandler.close_shared_clients
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def create_login
    database = "tina4_login_#{SecureRandom.hex(5)}"
    user = "u#{SecureRandom.hex(5)}"
    password = "p#{SecureRandom.hex(16)}"
    @observer.use(database).database.command(createUser: user, pwd: password,
                                             roles: [{ role: "readWrite", db: database }])
    @drop << database
    @login = { database: database, user: user, password: password }
  end

  def stored(session_id)
    @observer.use(@login[:database])[:sessions].find(_id: session_id).first
  end

  def write_one_session
    session = Tina4::Session.new({})
    id = session.start
    session.set("user", "alice")
    session.save
    id
  end

  WRITE_ONE_SESSION = <<~RUBY
    require "json"
    report = { "mongo_gem" => begin; require "mongo"; true; rescue LoadError; false; end }
    require "tina4"
    begin
      session = Tina4::Session.new({})
      id = session.start
      session.set("user", "alice")
      session.save
      again = Tina4::Session.new({})
      again.start(id)
      report["read_back"] = again.get("user")
      report["session_id"] = id
    rescue StandardError => e
      report["error"] = e.message
    end
    puts "TINA4_REPORT " + JSON.generate(report)
  RUBY

  # A real ruby subprocess whose RubyGems has an empty directory to search.
  def run_without_gems(environment)
    Dir.mktmpdir("tina4-no-gems") do |sandbox|
      gems = File.join(sandbox, "gems")
      FileUtils.mkdir_p(gems)
      script = File.join(sandbox, "case.rb")
      File.write(script, WRITE_ONE_SESSION)
      env = { "GEM_HOME" => gems, "GEM_PATH" => gems, "RUBYOPT" => nil, "RUBYLIB" => nil,
              "BUNDLE_GEMFILE" => nil, "BUNDLE_BIN_PATH" => nil, "BUNDLE_PATH" => nil, "BUNDLER_SETUP" => nil,
              "BUNDLER_VERSION" => nil }
      STORE_LOGIN_SETTINGS.each { |k| env[k] = nil }
      env["TINA4_SESSION_STRICT"] = "true"
      env.merge!(environment)
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", script)
      line = stdout.lines.find { |l| l.start_with?("TINA4_REPORT ") }
      raise "no report (#{status.exitstatus})\n#{stdout}\n#{stderr}" if line.nil?

      JSON.parse(line.sub("TINA4_REPORT ", ""))
    end
  end

  # ── Credentials go through the driver ──────────────────────────────────────

  it "mongo credentials in the uri sign in through the driver" do
    login = create_login
    ENV["TINA4_SESSION_BACKEND"] = "mongodb"
    ENV["TINA4_SESSION_MONGO_URI"] = "mongodb://#{login[:user]}:#{login[:password]}@#{address}/?authSource=#{login[:database]}"
    ENV["TINA4_SESSION_MONGO_DB"] = login[:database]
    ENV["TINA4_SESSION_STRICT"] = "true"
    id = write_one_session
    expect(stored(id)["data"]["user"]).to eq("alice")
  end

  it "mongo username and password settings sign in through the driver" do
    login = create_login
    ENV["TINA4_SESSION_BACKEND"] = "mongodb"
    ENV["TINA4_SESSION_MONGO_URI"] = "mongodb://#{address}/?authSource=#{login[:database]}"
    ENV["TINA4_SESSION_MONGO_USERNAME"] = login[:user]
    ENV["TINA4_SESSION_MONGO_PASSWORD"] = login[:password]
    ENV["TINA4_SESSION_MONGO_DB"] = login[:database]
    ENV["TINA4_SESSION_STRICT"] = "true"
    id = write_one_session
    expect(stored(id)["data"]["user"]).to eq("alice")
  end

  it "mongo wrong password fails loudly" do
    login = create_login
    ENV["TINA4_SESSION_BACKEND"] = "mongodb"
    ENV["TINA4_SESSION_MONGO_URI"] = "mongodb://#{address}/?authSource=#{login[:database]}"
    ENV["TINA4_SESSION_MONGO_USERNAME"] = login[:user]
    ENV["TINA4_SESSION_MONGO_PASSWORD"] = "not-#{login[:password]}"
    ENV["TINA4_SESSION_MONGO_DB"] = login[:database]
    ENV["TINA4_SESSION_STRICT"] = "true"
    expect { write_one_session }.to raise_error(StandardError, /auth/i)
  end

  it "mongo credentials without the driver fail naming the package" do
    login = create_login
    report = run_without_gems(
      "TINA4_SESSION_BACKEND" => "mongodb",
      "TINA4_SESSION_MONGO_URI" => "mongodb://#{address}/?authSource=#{login[:database]}",
      "TINA4_SESSION_MONGO_USERNAME" => login[:user],
      "TINA4_SESSION_MONGO_PASSWORD" => login[:password],
      "TINA4_SESSION_MONGO_DB" => login[:database]
    )
    expect(report["mongo_gem"]).to be(false), report.inspect
    expect(report["error"].to_s).to include("gem install mongo"), report.inspect
    expect(@observer.use(login[:database])[:sessions].count_documents({})).to eq(0)
  end

  # ── The built-in client ────────────────────────────────────────────────────

  it "mongo built-in client fails loudly when the server refuses a command" do
    # A space is not allowed in a database name: the server answers ok: 0.
    report = run_without_gems("TINA4_SESSION_BACKEND" => "mongodb", "TINA4_SESSION_MONGO_URI" => mongo_uri,
                              "TINA4_SESSION_MONGO_DB" => "tina4 refused")
    expect(report["mongo_gem"]).to be(false), report.inspect
    expect(report["error"].to_s).to include("Invalid namespace"), report.inspect
  end

  it "mongo built-in client still round trips without credentials" do
    database = "tina4_builtin_#{SecureRandom.hex(5)}"
    @drop << database
    report = run_without_gems("TINA4_SESSION_BACKEND" => "mongodb", "TINA4_SESSION_MONGO_URI" => mongo_uri,
                              "TINA4_SESSION_MONGO_DB" => database)
    expect(report["mongo_gem"]).to be(false), report.inspect
    expect(report["read_back"]).to eq("alice"), report.inspect
    expect(@observer.use(database)[:sessions].find(_id: report["session_id"]).first["data"]["user"]).to eq("alice")
  end

  it "mongo sweep removes expired records and keeps a zero stamp" do
    database = "tina4_sweep_#{SecureRandom.hex(5)}"
    @drop << database
    sessions = @observer.use(database)[:sessions]
    past = Time.now.to_f - 60
    sessions.insert_many([
                           { _id: "expired-1", data: {}, expires_at: past },
                           { _id: "expired-2", data: {}, expires_at: past },
                           { _id: "never-expires", data: {}, expires_at: 0 },
                           { _id: "still-live", data: {}, expires_at: Time.now.to_f + 3600 }
                         ])
    ENV["TINA4_SESSION_BACKEND"] = "mongodb"
    ENV["TINA4_SESSION_MONGO_URI"] = mongo_uri
    ENV["TINA4_SESSION_MONGO_DB"] = database
    ENV["TINA4_SESSION_STRICT"] = "true"
    Tina4::Session.new({}).gc
    expect(sessions.find.map { |doc| doc["_id"] }.sort).to eq(%w[never-expires still-live])
  end
end
