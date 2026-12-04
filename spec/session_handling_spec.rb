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
require "digest"

# Session cookie and store rules, through the real Rack app.
#
# The same cases, with the same names, exist in all four frameworks:
#
# * the cookie's Secure flag follows X-Forwarded-Proto only when the header
#   comes from a proxy listed in TINA4_TRUSTED_PROXIES; TINA4_SESSION_SECURE=true
#   forces it on for a TLS proxy that is not listed;
# * TINA4_SESSION_TTL=0 means never expires on both sides: the record keeps no
#   deadline and the cookie carries no Max-Age, so the browser keeps it until it
#   closes; a value that is not a whole number of zero or more is replaced by
#   the default 3600;
# * ending a session sends a cookie that tells the browser to drop it;
# * every response for a stored session sends the cookie again, so the
#   browser's copy slides with the stored deadline;
# * when the store fails to answer the read, the cookie's id is kept (not
#   rotated) but nothing is written under it and no cookie of any kind is sent
#   for that request;
# * the file store is swept whichever of its two names selected it;
# * two requests of one session that save at the same instant in one process
#   keep both changes, and the record is never left unreadable.
#
# No mocks: real Rack dispatch and real files. A failing read is a real one:
# a directory where the record's file should be.
SESSION_HANDLING_RECOVER = [] # run by /session-handling/outage-write: the store answering again

RSpec.describe "Session handling" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_session_handling") }
  let(:store) { File.join(tmp_dir, "sessions") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }

  SESSION_HANDLING_ENV_NAMES = %w[TINA4_SESSION_PATH TINA4_TRUSTED_PROXIES TINA4_SESSION_SECURE TINA4_SESSION_SAMESITE
                 TINA4_SESSION_TTL TINA4_SESSION_BACKEND TINA4_SESSION_NAME TINA4_SESSION_STRICT].freeze

  before(:each) do
    @saved_env = SESSION_HANDLING_ENV_NAMES.to_h { |k| [k, ENV[k]] }
    SESSION_HANDLING_ENV_NAMES.each { |k| ENV.delete(k) }
    ENV["TINA4_SESSION_PATH"] = store
    Tina4::Router.clear!
    Tina4::Router.get("/session-handling/touch") do |request, response|
      request.session.set("seen", request.session.get("seen").to_i + 1)
      response.json({ seen: request.session.get("seen") })
    end
    Tina4::Router.get("/session-handling/read") do |request, response|
      response.json({ seen: request.session.get("seen") })
    end
    Tina4::Router.get("/session-handling/logout") do |request, response|
      request.session.destroy
      response.json({ logged_out: true })
    end
    Tina4::Router.get("/session-handling/ended-elsewhere") do |request, response|
      # Another request logs this session out while this one is in flight.
      Tina4::Session.new({ "HTTP_COOKIE" => "tina4_session=#{request.session.id}" }).destroy
      request.session.set("late", 1)
      response.json({ ok: true })
    end
    Tina4::Router.get("/session-handling/fresh-logout") do |request, response|
      request.session.set("x", 1)
      request.session.destroy
      response.json({ ok: true })
    end
    Tina4::Router.get("/session-handling/own-cookie") do |request, response|
      request.session.set("seen", 1)
      response.cookie("theme", "dark")
      response.json({ ok: true })
    end
  end

  after(:each) do
    Tina4::Router.clear!
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(tmp_dir)
  end

  # One request through the real Rack app, from +peer+.
  def send_request(path, peer: "203.0.113.9", headers: {}, scheme: "http")
    env = {
      "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
      "REMOTE_ADDR" => peer, "rack.input" => StringIO.new(""), "rack.url_scheme" => scheme
    }
    headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }
    status, response_headers, body_parts = app.call(env)
    response_headers = response_headers.transform_keys { |k| k.to_s.downcase }
    cookies = Array(response_headers["set-cookie"]).flat_map { |v| v.to_s.split("\n") }
    text = body_parts.respond_to?(:each) ? body_parts.to_enum(:each).to_a.join : body_parts.to_s
    { status: status, cookies: cookies, body: (JSON.parse(text) rescue text) }
  end

  def session_cookie(reply)
    reply[:cookies].find { |line| line.start_with?("tina4_session=") }
  end

  def attrs(line)
    line.split(";")[1..].map(&:strip)
  end

  def pair(line)
    line.split(";").first
  end

  # ── Secure flag and forwarded headers ────────────────────────────────────

  it "forwarded proto from an unlisted peer does not make the cookie secure" do
    line = session_cookie(send_request("/session-handling/touch", headers: { "X-Forwarded-Proto" => "https" }))
    expect(line).not_to be_nil
    expect(attrs(line)).not_to include("Secure")
  end

  it "forwarded proto from an unlisted peer does not take secure off a real https request" do
    line = session_cookie(send_request("/session-handling/touch", headers: { "X-Forwarded-Proto" => "http" },
                                                                  scheme: "https"))
    expect(line).not_to be_nil
    expect(attrs(line)).to include("Secure")
  end

  it "forwarded proto from a listed proxy makes the cookie secure" do
    ENV["TINA4_TRUSTED_PROXIES"] = "127.0.0.1"
    line = session_cookie(send_request("/session-handling/touch", peer: "127.0.0.1",
                                                                  headers: { "X-Forwarded-Proto" => "https" }))
    expect(attrs(line)).to include("Secure")
  end

  it "session secure setting forces secure behind an unlisted proxy" do
    ENV["TINA4_SESSION_SECURE"] = "true"
    line = session_cookie(send_request("/session-handling/touch", peer: "127.0.0.1",
                                                                  headers: { "X-Forwarded-Proto" => "https" }))
    expect(attrs(line)).to include("Secure")
  end

  # ── TINA4_SESSION_TTL values ─────────────────────────────────────────────

  it "ttl zero keeps the record and sends a cookie the browser keeps" do
    ENV["TINA4_SESSION_TTL"] = "0"
    line = session_cookie(send_request("/session-handling/touch"))
    expect(line).not_to be_nil
    expect(attrs(line).map(&:downcase).grep(/\A(max-age|expires)/)).to eq([])
    stored = Dir.glob(File.join(store, "sess_*")).map { |f| JSON.parse(File.read(f))["_expires"] }
    expect(stored).to eq([0.0])
    expect(send_request("/session-handling/read", headers: { "Cookie" => pair(line) })[:body]).to eq({ "seen" => 1 })
  end

  ["-1", "abc", "1e3", "12.5", " "].each do |value|
    it "ttl that is not a whole number uses the default (#{value.inspect})" do
      ENV["TINA4_SESSION_TTL"] = value
      first = send_request("/session-handling/touch")
      expect(first[:body]).to eq({ "seen" => 1 })
      line = session_cookie(first)
      expect(line).not_to be_nil
      expect(attrs(line)).to include("Max-Age=3600")
      expect(send_request("/session-handling/read", headers: { "Cookie" => pair(line) })[:body]).to eq({ "seen" => 1 })
    end
  end

  # ── Ending a session ─────────────────────────────────────────────────────

  it "destroy sends a cookie that ends the session in the browser" do
    line = session_cookie(send_request("/session-handling/touch"))
    logout = send_request("/session-handling/logout", headers: { "Cookie" => pair(line) })
    cleared = session_cookie(logout)
    expect(cleared).not_to be_nil, logout[:cookies].inspect
    expect(pair(cleared)).to eq("tina4_session=")
    expect(attrs(cleared)).to include("Max-Age=0")
  end

  it "a session ended by another request is forgotten with no cookie" do
    line = session_cookie(send_request("/session-handling/touch"))
    reply = send_request("/session-handling/ended-elsewhere", headers: { "Cookie" => pair(line) })
    expect(reply[:cookies]).to eq([])
    expect(Dir.glob(File.join(store, "sess_*"))).to eq([])
  end

  it "destroy of a session the browser never held sends no cookie" do
    expect(session_cookie(send_request("/session-handling/fresh-logout"))).to be_nil
  end

  # ── Sliding expiry ───────────────────────────────────────────────────────

  it "every response for a stored session sends the cookie again" do
    line = session_cookie(send_request("/session-handling/touch"))
    again = session_cookie(send_request("/session-handling/read", headers: { "Cookie" => pair(line) }))
    expect(again).not_to be_nil
    expect(pair(again)).to eq(pair(line))
    expect(attrs(again)).to include("Max-Age=3600")
  end

  it "the session cookie and the route's own cookie both reach the client" do
    reply = send_request("/session-handling/own-cookie")
    expect(session_cookie(reply)).not_to be_nil
    expect(reply[:cookies].map { |c| c.split("=").first }).to include("theme")
  end

  # ── A store whose read fails ─────────────────────────────────────────────

  def record_path(sid)
    File.join(store, "sess_#{Digest::SHA256.hexdigest(sid)}.json")
  end

  def session_for(sid)
    Tina4::Session.new(sid ? { "HTTP_COOKIE" => "tina4_session=#{sid}" } : {})
  end

  it "a failed read keeps the cookie id and writes nothing under it" do
    chosen = "ClientChosenSessionId0001"
    FileUtils.mkdir_p(record_path(chosen)) # the store cannot read this record
    session = session_for(chosen)
    expect(session.id).to eq(chosen) # not rotated (ADR-0021 s6)
    expect(session.unconfirmed?).to be(true)
    session.set("user", "alice")
    FileUtils.rm_rf(record_path(chosen)) # the store answers again
    expect(session.save).to be(false)
    expect(session.stored?).to be(false) # so no cookie goes out
    expect(File.exist?(record_path(chosen))).to be(false)
    expect(session_for(chosen).id).not_to eq(chosen) # the store never issued it
  end

  it "a failed read leaves the user's real session untouched" do
    real = session_for(nil)
    real.set("user", "alice")
    real.save
    sid = real.id

    restore = block(sid)
    blip = session_for(sid)
    expect(blip.id).to eq(sid)
    blip.set("theme", "dark")
    restore.call # the store answers again
    expect(blip.save).to be(false)
    # The browser's cookie is unchanged: no Set-Cookie for this session.
    expect(blip.stored?).to be(false)
    expect(blip.unconfirmed?).to be(true)

    after = session_for(sid)
    expect(after.id).to eq(sid)
    expect(after.all).to eq({ "user" => "alice" })
  end

  # Through the real pipeline, with a real failing read: a directory where the
  # record's file should be. Removing it mid-request is the store answering.
  def block(sid)
    path = record_path(sid)
    aside = "#{path}.aside"
    FileUtils.mv(path, aside) if File.file?(path)
    FileUtils.mkdir_p(path)
    lambda do
      FileUtils.rm_rf(path) if File.directory?(path)
      FileUtils.mv(aside, path) if File.file?(aside)
    end
  end

  def register_outage_routes
    Tina4::Router.get("/session-handling/outage-write") do |request, response|
      request.session.set("theme", "dark")
      SESSION_HANDLING_RECOVER.each(&:call)
      response.json({ id: request.session.id })
    end
    Tina4::Router.get("/session-handling/outage-logout") do |request, response|
      kept = request.session.id
      request.session.destroy
      response.json({ id: kept })
    end
  end

  def first_sid
    pair(session_cookie(send_request("/session-handling/touch"))).split("=", 2).last
  end

  %w[fails works].each do |write|
    it "a failed read request neither saves nor sends a cookie (write #{write})" do
      register_outage_routes
      sid = first_sid
      restore = block(sid)
      SESSION_HANDLING_RECOVER << restore if write == "works"
      begin
        reply = send_request("/session-handling/outage-write", headers: { "Cookie" => "tina4_session=#{sid}" })
      ensure
        SESSION_HANDLING_RECOVER.clear
        restore.call
      end
      expect(reply[:body]).to eq({ "id" => sid })
      expect(reply[:cookies]).to eq([])
      expect(JSON.parse(File.read(record_path(sid)))["_data"]).to eq({ "seen" => 1 })
    end

    it "a failed read request stores nothing under a client chosen id (write #{write})" do
      register_outage_routes
      chosen = "ClientChosenSessionId0001"
      FileUtils.mkdir_p(store)
      restore = block(chosen)
      SESSION_HANDLING_RECOVER << restore if write == "works"
      begin
        reply = send_request("/session-handling/outage-write", headers: { "Cookie" => "tina4_session=#{chosen}" })
      ensure
        SESSION_HANDLING_RECOVER.clear
        restore.call
      end
      expect(reply[:cookies]).to eq([])
      expect(File.exist?(record_path(chosen))).to be(false)
    end
  end

  it "a logout during a failed read sends no cookie" do
    register_outage_routes
    sid = first_sid
    restore = block(sid)
    begin
      reply = send_request("/session-handling/outage-logout", headers: { "Cookie" => "tina4_session=#{sid}" })
    ensure
      restore.call
    end
    expect(reply[:body]).to eq({ "id" => sid })
    expect(reply[:cookies]).to eq([])
  end

  # ── The file store's two names ───────────────────────────────────────────

  %w[file filesystem].each do |name|
    it "expired file records are swept whichever name selected the store (#{name})" do
      ENV["TINA4_SESSION_BACKEND"] = name
      ENV["TINA4_SESSION_TTL"] = "1"
      5.times do |n|
        session = session_for(nil)
        session.set("n", n)
        session.save
      end
      expect(Dir.glob(File.join(store, "sess_*")).size).to eq(5)
      sleep 2.2
      session_for(nil).gc
      expect(Dir.glob(File.join(store, "sess_*"))).to eq([])
    end
  end

  # ── Two saves of one session at the same instant ────────────────────────

  it "two saves of one session at the same instant keep both changes" do
    outcomes = Array.new(60) do
      first = session_for(nil)
      first.set("base", 1)
      first.save
      sid = first.id

      a = session_for(sid)
      b = session_for(sid)
      a.set("cart", ["book"] * 2000)
      b.set("theme", "dark")
      gate = Queue.new
      threads = [a, b].map { |s| Thread.new { gate.pop; s.save } }
      sleep 0.01
      2.times { gate << :go }
      threads.each(&:join)

      session_for(sid).all.keys.sort
    end
    expect(outcomes.uniq).to eq([%w[base cart theme]]), outcomes.tally.inspect
  end

  it "a request starting while another saves always finds the session" do
    first = session_for(nil)
    first.set("base", 1)
    first.save
    sid = first.id

    stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
    running = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop }
    missed = 0
    writer = Thread.new do
      n = 0
      while running.call
        s = session_for(sid)
        s.set("cart", ["book#{n}"] * 2000)
        s.save
        n += 1
      end
    end
    reader = Thread.new do
      while running.call
        missed += 1 if session_for(sid).id != sid
      end
    end
    [writer, reader].each(&:join)
    expect(missed).to eq(0), "#{missed} requests found the session gone while it was being saved"
  end
end
