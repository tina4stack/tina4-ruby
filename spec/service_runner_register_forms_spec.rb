# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "tina4/cli"
require "tmpdir"
require "stringio"

# Every case here STARTS the service on the real ServiceRunner threads and
# watches it run and stop. No doubles: the queue cases use the real file-backed
# Queue in a temp directory and the real `generate queue` scaffold.
RSpec.describe "ServiceRunner: the documented registration forms really run" do
  before(:each) { Tina4::ServiceRunner.clear! }

  after(:each) do
    Tina4::ServiceRunner.clear!
    # A case that fails leaves its thread behind; end only the threads this
    # file started, by the name the runner gave them.
    Thread.list.each do |t|
      t.kill if t != Thread.current && t.name.to_s.start_with?("tina4-service-rf-")
    end
  end

  # Wait on a real condition, bounded, instead of a fixed sleep.
  def wait_until(seconds = 5)
    deadline = Time.now + seconds
    until yield
      return false if Time.now > deadline
      sleep 0.02
    end
    true
  end

  def service_thread(name)
    Thread.list.find { |t| t.name == "tina4-service-#{name}" }
  end

  describe "register(name, **options) { |ctx| ... }" do
    it "runs the block and keeps the keywords as the options" do
      ran = Queue.new
      Tina4::ServiceRunner.register("rf-kw", daemon: true) do |ctx|
        ran << ctx.name
        sleep 0.01 while ctx.running
      end

      entry = Tina4::ServiceRunner.list.find { |s| s[:name] == "rf-kw" }
      expect(entry[:options]).to eq(daemon: true)

      Tina4::ServiceRunner.start("rf-kw")
      expect(wait_until { !ran.empty? }).to be(true), "the block never ran"
      expect(ran.pop).to eq("rf-kw")
      expect(Tina4::ServiceRunner.is_running("rf-kw")).to be true

      Tina4::ServiceRunner.stop("rf-kw")
      expect(wait_until { service_thread("rf-kw").nil? || !service_thread("rf-kw").alive? }).to be true
      expect(Tina4::ServiceRunner.list.find { |s| s[:name] == "rf-kw" }[:error_count]).to eq(0)
    end

    it "takes a callable with keyword options, and an options Hash in the handler slot" do
      calls = Queue.new
      Tina4::ServiceRunner.register("rf-callable", ->(ctx) { calls << [:callable, ctx.name] }, daemon: true)
      Tina4::ServiceRunner.register("rf-hash", { daemon: true }) { |ctx| calls << [:hash, ctx.name] }

      expect(Tina4::ServiceRunner.list.map { |s| s[:options] }).to all(eq(daemon: true))

      Tina4::ServiceRunner.start
      expect(wait_until { calls.size == 2 }).to be true
      got = [calls.pop, calls.pop].sort
      expect(got).to eq([[:callable, "rf-callable"], [:hash, "rf-hash"]])
    end

    it "refuses keyword options with no handler, and a handler plus a block" do
      expect { Tina4::ServiceRunner.register("rf-none", daemon: true) }
        .to raise_error(ArgumentError, /provide a handler or block/)
      expect { Tina4::ServiceRunner.register("rf-both", ->(_c) {}, daemon: true) { |_c| } }
        .to raise_error(ArgumentError, /not both/)
      expect { Tina4::ServiceRunner.register("rf-junk", 42, daemon: true) }
        .to raise_error(ArgumentError, /must respond to #call/)
      expect(Tina4::ServiceRunner.list).to be_empty
    end
  end

  describe "register_service with a Tina4::Service" do
    let(:worker_class) do
      Class.new(Tina4::Service) do
        attr_reader :ticks

        def initialize
          super
          @ticks = 0
        end

        def run
          until should_stop?
            @ticks += 1
            sleep 0.01
          end
        end
      end
    end

    it "starts the service, runs its loop, and stops it" do
      worker = worker_class.new
      Tina4::ServiceRunner.register_service("rf-class", worker)
      Tina4::ServiceRunner.start("rf-class")

      expect(wait_until { worker.ticks >= 3 }).to be(true), "#run never looped"
      expect(Tina4::ServiceRunner.is_running("rf-class")).to be true
      expect(Tina4::ServiceRunner.list.find { |s| s[:name] == "rf-class" }[:error_count]).to eq(0)

      Tina4::ServiceRunner.stop("rf-class")
      expect(worker.should_stop?).to be true
      expect(service_thread("rf-class")).to be_nil.or(satisfy { |t| !t.alive? })
      ticks = worker.ticks
      sleep 0.05
      expect(worker.ticks).to eq(ticks), "#run kept looping after stop"
    end

    it "runs a Service passed straight to register, and through &service" do
      direct = worker_class.new
      via_block = worker_class.new
      Tina4::ServiceRunner.register("rf-direct", direct, daemon: true)
      Tina4::ServiceRunner.register("rf-block", daemon: true, &via_block)
      Tina4::ServiceRunner.start

      expect(wait_until { direct.ticks >= 3 && via_block.ticks >= 3 }).to be true
      direct.stop
      via_block.stop
      Tina4::ServiceRunner.stop
      expect(Tina4::ServiceRunner.list.map { |s| s[:error_count] }).to all(eq(0))
    end
  end

  describe "the `generate queue` consumer" do
    let(:cli) { Tina4::CLI.new }

    around(:each) do |example|
      Dir.mktmpdir("tina4_rf_queue") do |dir|
        @dir = dir
        Dir.chdir(dir) { example.run }
      end
    end

    def generate(*argv)
      out, err = StringIO.new, StringIO.new
      $stdout, $stderr = out, err
      cli.run(["generate", *argv])
      out.string + err.string
    ensure
      $stdout, $stderr = STDOUT, STDERR
    end

    it "names the topic, not the file slug, in the worker and stats steps" do
      printed = generate("queue", "send-email")
      expect(printed).to include("tina4ruby queue work send-email")
      expect(printed).to include("tina4ruby queue stats send-email")
      expect(printed).not_to include("queue work send_email")
      expect(File.exist?(File.join(@dir, "src", "services", "send_email_consumer.rb"))).to be true
    end

    it "processes a pushed job, then stops when the service stops" do
      generate("queue", "send-email")
      path = File.join(@dir, "src", "services", "send_email_consumer.rb")
      src = File.read(path, encoding: "UTF-8")
      stub = src[/^\s*raise NotImplementedError, .*$/]
      expect(stub).not_to be_nil
      # Fill the AI-FILL body the way a developer does: edit the generated file.
      File.write(path, src.sub(stub, "  $tina4_rf_seen << payload"))

      $tina4_rf_seen = Queue.new
      load path
      Tina4::Queue.new(topic: "send-email").push({ "to" => "a@b.c" })

      Tina4::ServiceRunner.start("send-email-consumer")
      expect(wait_until { !$tina4_rf_seen.empty? }).to be(true), "the consumer never handled the job"
      expect($tina4_rf_seen.pop).to include("to" => "a@b.c")
      expect(Tina4::Queue.new(topic: "send-email").size).to eq(0)

      thread = service_thread("send-email-consumer")
      expect(thread&.alive?).to be true

      started = Time.now
      Tina4::ServiceRunner.stop("send-email-consumer")
      expect(thread.alive?).to be(false), "the consumer kept polling after ServiceRunner.stop"
      expect(Time.now - started).to be < 2.0
    ensure
      thread&.kill if thread&.alive?
    end
  end
end
