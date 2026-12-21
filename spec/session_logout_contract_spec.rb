# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "securerandom"
require "socket"
require "tmpdir"

# A save never brings back a session another process ended.
#
# A save read the record and then wrote it. A logout that landed between the two
# was undone, so a copied cookie outlived the logout for whoever kept requests in
# flight. NO MOCKS: real processes over every real store
# (fixtures/session_logout_contract.json, the same file in all four frameworks).
RSpec.describe "Session logout contract" do
  contract = JSON.parse(File.read(File.join(__dir__, "fixtures", "session_logout_contract.json")))
  worker_file = File.join(__dir__, "fixtures", "session_logout_worker.rb")
  services = { "redis" => ["REDIS", 6379], "valkey" => ["VALKEY", 6380],
               "memcached" => ["MEMCACHED", 11_211], "mongodb" => ["MONGO", 27_017] }

  around do |example|
    Dir.mktmpdir("tina4-sess-logout") do |dir|
      @dir = dir
      before = ENV.to_h
      begin
        example.run
      ensure
        ENV.replace(before)
      end
    end
  end

  # What an application would put in .env for this store.
  define_method(:use_store) do |store|
    settings = { "TINA4_SESSION_BACKEND" => store, "TINA4_SESSION_TTL" => "3600",
                 "TINA4_SESSION_PATH" => File.join(@dir, "sessions") }
    if services.key?(store)
      service, default_port = services[store]
      host = ENV["TINA4_TEST_#{service}_HOST"] || "127.0.0.1"
      port = (ENV["TINA4_TEST_#{service}_PORT"] || default_port).to_i
      begin
        Socket.tcp(host, port, connect_timeout: 2, &:close)
      rescue SystemCallError
        message = "#{store} is not reachable at #{host}:#{port}"
        raise "TINA4_REQUIRE_SERVICES is set but #{message}" if ENV["TINA4_REQUIRE_SERVICES"]

        skip(message)
      end
      settings.merge!("TINA4_SESSION_#{store.upcase}_HOST" => host, "TINA4_SESSION_#{store.upcase}_PORT" => port.to_s,
                      "TINA4_SESSION_MONGO_URI" => "mongodb://#{host}:#{port}",
                      "TINA4_SESSION_MONGO_DB" => "tina4_session_logout")
    end
    settings["TINA4_DATABASE_URL"] = "sqlite:///#{File.join(@dir, "sessions.db")}" if store == "database"
    ENV.update(settings)
  end

  define_method(:run_worker) do |*arguments|
    output, errors, status = Open3.capture3(RbConfig.ruby, worker_file, *arguments.map(&:to_s))
    raise errors + output unless status.success?

    JSON.parse(output.lines.last)
  end

  contract["stores"].each do |store|
    it "a logout holds while other processes keep saving the session (#{store})" do
      use_store(store)
      ids = run_worker("seed", contract["sessions"])
      list = ids.join(",")
      expect(run_worker("read", list)).to eq(ids) # precondition: every session is signed in

      workers = (["save"] * contract["savers"] + ["logout"]).map do |mode|
        Open3.popen2e(RbConfig.ruby, worker_file, mode, list, contract["slot_seconds"].to_s)
      end
      # A worker may log, to the same stream, before it is ready.
      workers.each do |_, output, _|
        said = []
        said << output.gets.to_s.strip until said.last == "READY" || output.eof?
        expect(said.last).to eq("READY"), said.join("\n")
      end
      start = Time.now.to_f + 0.1
      workers.each { |input, _, _| input.puts(start) }
      results = workers.map do |input, output, thread|
        text = output.read
        [input, output].each(&:close)
        raise text unless thread.value.success?

        JSON.parse(text.lines.last)
      end

      expect(results[0...-1]).to all(be_positive) # every saver saved, or nothing was raced
      expect(run_worker("read", list)).to eq([]) # no session came back after its logout
    end

    it "update writes a stored session and refuses an ended one (#{store})" do
      use_store(store)
      handler = {
        "file" => Tina4::SessionHandlers::FileHandler, "redis" => Tina4::SessionHandlers::RedisHandler,
        "valkey" => Tina4::SessionHandlers::ValkeyHandler, "memcached" => Tina4::SessionHandlers::MemcachedHandler,
        "mongodb" => Tina4::SessionHandlers::MongoHandler, "database" => Tina4::SessionHandlers::DatabaseHandler
      }.fetch(store).new
      id = SecureRandom.hex(16)
      stored = -> { handler.read(id) || {} }

      expect(handler.update(id, { "user" => "alice" }, 60)).to be(false) # nothing is stored yet
      expect(stored.call).to eq({}) # a refused update must not create the session

      handler.write(id, { "user" => "alice" }, 60)
      expect(handler.update(id, { "user" => "alice", "n" => 1 }, 60)).to be(true)
      expect(stored.call).to eq({ "user" => "alice", "n" => 1 })

      handler.destroy(id)
      expect(handler.update(id, { "user" => "alice" }, 60)).to be(false)
      expect(stored.call).to eq({})

      handler.write(id, { "user" => "bob" }, 60)
      expect(stored.call).to eq({ "user" => "bob" }) # a plain write still creates a session
      handler.destroy(id)
      handler.close if handler.respond_to?(:close)
    end
  end

  it "gc removes the marker of a session that ended long ago" do
    handler = Tina4::SessionHandlers::FileHandler.new(dir: @dir)
    markers = %w[old recent].map do |id|
      before = Dir.children(@dir)
      handler.write(id, { "user" => "alice" }, 60)
      handler.destroy(id)
      (Dir.children(@dir) - before).first
    end
    expect(Dir.children(@dir)).to match_array(markers) # one marker each and no record
    long_ago = Time.now - 7200
    File.utime(long_ago, long_ago, File.join(@dir, markers[0]))

    handler.gc

    expect(Dir.children(@dir)).to eq([markers[1]])
  end
end
