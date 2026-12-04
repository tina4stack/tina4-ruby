# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Session id at sign-in, the cookie name setting and the session id rule.
#
# The same cases, with the same names, exist in all four frameworks:
#
# * the documented sign-in calls regenerate: the id the browser had before
#   signing in no longer opens the signed-in session, and the new one does;
# * a TINA4_SESSION_NAME that is not an HTTP token (ADR-0068) is ignored: the
#   error is logged once and the cookie is named tina4_session, so the session
#   still resumes;
# * a session id that ends in a line break is not a well-formed id (ADR-0021).
#
# No test doubles: requests go through the real RackApp#call, the store is real
# files, the log is the real file sink, and settings are real environment
# variables, set here and restored afterwards.

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe "Session sign-in and settings" do
  SIGN_IN_SETTINGS = %w[TINA4_SESSION_PATH TINA4_SESSION_NAME TINA4_SESSION_BACKEND TINA4_SESSION_TTL].freeze

  let(:tmp_dir) { Dir.mktmpdir("tina4_sign_in_settings") }
  let(:log_dir) { File.join(tmp_dir, "logs") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }

  before(:each) do
    @saved_env = SIGN_IN_SETTINGS.to_h { |k| [k, ENV[k]] }
    SIGN_IN_SETTINGS.each { |k| ENV.delete(k) }
    ENV["TINA4_SESSION_PATH"] = File.join(tmp_dir, "sessions")
    FileUtils.mkdir_p(log_dir)
    Tina4::Log.configure(log_dir: log_dir, level: "error", output: "file")
    Tina4::Router.clear!
    Tina4::Router.get("/sign-in-settings/touch") do |request, response|
      request.session.set("seen", request.session.get("seen").to_i + 1)
      response.json({ seen: request.session.get("seen") })
    end
    Tina4::Router.post("/sign-in-settings/sign-in") do |request, response|
      # The documented sign-in: after the credentials check, a new id first,
      # then the identity.
      request.session.regenerate
      request.session.set("user_id", 42)
      request.session.set("logged_in", true)
      response.json({ ok: true })
    end.no_auth
    Tina4::Router.get("/sign-in-settings/profile") do |request, response|
      response.json({ user_id: request.session.get("user_id") })
    end
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Log.reset if Tina4::Log.respond_to?(:reset)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(tmp_dir)
  end

  def send_request(method, path, cookie: nil)
    env = {
      "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
      "REMOTE_ADDR" => "127.0.0.1", "rack.input" => StringIO.new(method == "POST" ? "{}" : ""),
      "rack.url_scheme" => "http"
    }
    if method == "POST"
      env["CONTENT_TYPE"] = "application/json"
      env["CONTENT_LENGTH"] = "2"
    end
    env["HTTP_COOKIE"] = cookie if cookie
    status, headers, body = app.call(env)
    headers = headers.transform_keys { |k| k.to_s.downcase }
    cookies = Array(headers["set-cookie"]).flat_map { |v| v.to_s.split("\n") }
    text = body.respond_to?(:each) ? body.to_enum(:each).to_a.join : body.to_s
    { status: status, cookies: cookies, body: (JSON.parse(text) rescue text) }
  end

  def session_id(response, name = "tina4_session")
    line = response[:cookies].find { |c| c.start_with?("#{name}=") }
    line && line.split(";").first[(name.length + 1)..]
  end

  def logged_count(needle)
    path = File.join(log_dir, "tina4.log")
    File.exist?(path) ? File.read(path).scan(needle).size : 0
  end

  # ── Sign-in ──────────────────────────────────────────────────────────────

  it "sign in replaces the session id the browser had before" do
    before_id = session_id(send_request("GET", "/sign-in-settings/touch"))
    expect(before_id).not_to be_nil

    signed_in = send_request("POST", "/sign-in-settings/sign-in", cookie: "tina4_session=#{before_id}")
    after_id = session_id(signed_in)
    expect(after_id).not_to be_nil, signed_in[:cookies].inspect
    expect(after_id).not_to eq(before_id)

    expect(send_request("GET", "/sign-in-settings/profile", cookie: "tina4_session=#{before_id}")[:body])
      .to eq({ "user_id" => nil })
    expect(send_request("GET", "/sign-in-settings/profile", cookie: "tina4_session=#{after_id}")[:body])
      .to eq({ "user_id" => 42 })
  end

  # ── Cookie name ──────────────────────────────────────────────────────────

  ["bad=name", "a;b", "a b", "a\nb", "naïve"].each do |name|
    it "a cookie name that is not a token falls back to the default (#{name.inspect})" do
      ENV["TINA4_SESSION_NAME"] = name
      first = send_request("GET", "/sign-in-settings/touch")
      id = session_id(first)
      expect(id).not_to be_nil, first[:cookies].inspect
      expect(send_request("GET", "/sign-in-settings/touch", cookie: "tina4_session=#{id}")[:body])
        .to eq({ "seen" => 2 })
      expect(Tina4::Session.cookie_name).to eq("tina4_session")
      expect(logged_count("Cookie name must be a valid HTTP token")).to eq(1)
    end
  end

  it "a cookie name that is a token is used" do
    ENV["TINA4_SESSION_NAME"] = "app_sid"
    id = session_id(send_request("GET", "/sign-in-settings/touch"), "app_sid")
    expect(id).not_to be_nil
    expect(send_request("GET", "/sign-in-settings/touch", cookie: "app_sid=#{id}")[:body]).to eq({ "seen" => 2 })
  end

  it "a blank cookie name means the default" do
    ENV["TINA4_SESSION_NAME"] = ""
    expect(Tina4::Session.cookie_name).to eq("tina4_session")
  end

  # ── Session id rule ──────────────────────────────────────────────────────

  it "a session id ending in a line break is not well formed" do
    expect(Tina4::Session.valid_session_id?("abcdefgh")).to be(true)
    expect(Tina4::Session.valid_session_id?("abcdefgh\n")).to be(false)
    expect(Tina4::Session.valid_session_id?("abcdefgh\r\n")).to be(false)
  end

  it "a stored session is not resumed by its id with a line break added" do
    stored = Tina4::Session.new({})
    id = stored.start
    stored.set("user", "alice")
    stored.save

    other = Tina4::Session.new({})
    expect(other.start("#{id}\n")).not_to eq("#{id}\n")
    expect(other.get("user")).to be_nil
  end
end
