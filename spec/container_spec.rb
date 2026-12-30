# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"

RSpec.describe Tina4::Container do
  after(:each) { described_class.reset }

  describe ".register and .get" do
    it "registers and resolves a concrete instance" do
      obj = { name: "test service" }
      described_class.register(:svc, obj)
      expect(described_class.get(:svc)).to equal(obj)
    end

    it "registers and resolves a lazy factory" do
      call_count = 0
      described_class.register(:lazy) { call_count += 1; "created" }
      expect(described_class.get(:lazy)).to eq("created")
      expect(call_count).to eq(1)
    end

    it "calls the factory on every get (transient)" do
      call_count = 0
      described_class.register(:transient) { call_count += 1; Object.new }

      first = described_class.get(:transient)
      second = described_class.get(:transient)

      expect(first).not_to equal(second)
      expect(call_count).to eq(2)
    end

    it "raises KeyError for unregistered services" do
      expect { described_class.get(:missing) }.to raise_error(KeyError, /missing/)
    end

    it "raises ArgumentError when given both instance and block" do
      expect {
        described_class.register(:bad, "value") { "also value" }
      }.to raise_error(ArgumentError, /not both/)
    end

    it "raises ArgumentError when given neither instance nor block" do
      expect {
        described_class.register(:empty)
      }.to raise_error(ArgumentError, /provide/)
    end

    it "allows overriding a registration" do
      described_class.register(:svc, "original")
      described_class.register(:svc, "replaced")
      expect(described_class.get(:svc)).to eq("replaced")
    end

    it "accepts string names and normalizes to symbols" do
      described_class.register("my_service", "value")
      expect(described_class.get(:my_service)).to eq("value")
      expect(described_class.get("my_service")).to eq("value")
    end
  end

  describe ".singleton" do
    it "memoizes the factory result" do
      call_count = 0
      described_class.singleton(:memo) { call_count += 1; Object.new }

      first = described_class.get(:memo)
      second = described_class.get(:memo)

      expect(first).to equal(second)
      expect(call_count).to eq(1)
    end

    it "raises ArgumentError without a block" do
      expect {
        described_class.singleton(:bad)
      }.to raise_error(ArgumentError, /requires a block/)
    end

    it "can be resolved via Tina4 DSL" do
      Tina4.singleton(:db) { Object.new }
      first = Tina4.resolve(:db)
      second = Tina4.resolve(:db)
      expect(first).to equal(second)
    end
  end

  describe ".has?" do
    it "returns true for registered services" do
      described_class.register(:present, "here")
      expect(described_class.has?(:present)).to be true
    end

    it "returns false for unregistered services" do
      expect(described_class.has?(:absent)).to be false
    end
  end

  describe ".reset" do
    it "removes all registrations" do
      described_class.register(:a, 1)
      described_class.register(:b, 2)
      described_class.reset
      expect(described_class.has?(:a)).to be false
      expect(described_class.has?(:b)).to be false
    end
  end

  describe "Tina4 DSL shortcuts" do
    it "delegates register and get to Container" do
      Tina4.register(:greeter, "hello")
      expect(Tina4.resolve(:greeter)).to eq("hello")
    end

    it "works with transient factories via DSL" do
      call_count = 0
      Tina4.register(:counter) { call_count += 1; Object.new }
      first = Tina4.resolve(:counter)
      second = Tina4.resolve(:counter)
      expect(first).not_to equal(second)
      expect(call_count).to eq(2)
    end
  end

  describe "test isolation pattern" do
    it "allows swapping services for test doubles" do
      real_service = "production mailer"
      fake_service = "test mailer"

      Tina4.register(:mailer, real_service)
      expect(Tina4.resolve(:mailer)).to eq("production mailer")

      # Swap for testing
      Tina4.register(:mailer, fake_service)
      expect(Tina4.resolve(:mailer)).to eq("test mailer")
    end
  end

  # Real threads, no doubles. A singleton built without a lock ran its factory
  # once per racing thread and handed each one a different object.
  describe "concurrent and nested resolution" do
    # Run the block on a real thread; a hang shows up as an unfinished join.
    def resolve_on_thread(timeout = 5, &block)
      outcome = {}
      worker = Thread.new do
        outcome[:value] = block.call
      rescue Exception => e # SystemStackError is what a cycle raises
        outcome[:error] = e
      end
      finished = !worker.join(timeout).nil?
      worker.kill unless finished
      [finished, outcome[:value], outcome[:error]]
    end

    it "builds a slow singleton once when threads race for it" do
      builds = Queue.new
      described_class.singleton(:db) do
        builds << Thread.current
        sleep 0.2 # wide window: an unguarded build runs once per thread
        Object.new
      end

      start = Queue.new
      racers = 8.times.map { Thread.new { start.pop; described_class.get(:db) } }
      8.times { start << :go }
      results = racers.map(&:value)

      expect(builds.size).to eq(1)
      expect(results.map(&:object_id).uniq.size).to eq(1)
    end

    it "lets a factory resolve its own dependency" do
      described_class.singleton(:config) { { dsn: "sqlite:///app.db" } }
      described_class.singleton(:db) { { dsn: described_class.get(:config)[:dsn] } }
      described_class.register(:repo) { { db: described_class.get(:db) } }

      finished, repo, error = resolve_on_thread { described_class.get(:repo) }

      expect(finished).to be(true)
      expect(error).to be_nil
      expect(repo[:db]).to equal(described_class.get(:db))
      expect(repo[:db][:dsn]).to eq("sqlite:///app.db")
    end

    it "raises on a circular dependency instead of hanging" do
      described_class.singleton(:a) { { b: described_class.get(:b) } }
      described_class.singleton(:b) { { a: described_class.get(:a) } }

      finished, _, error = resolve_on_thread { described_class.get(:a) }

      expect(finished).to be(true)
      expect(error).to be_a(SystemStackError)
      # The failed build left nothing half-made: break the cycle and it resolves.
      described_class.singleton(:b) { "b" }
      expect(described_class.get(:a)).to eq({ b: "b" })
    end
  end
end
