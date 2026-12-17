# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# The MongoDB readiness probe (ADR-0046 decision B), on the driver itself.
#
# spec/health_contract_spec.rb proves the endpoint answers at the readiness
# deadline. It cannot prove the PROBE stops there: the endpoint answers on time
# whether or not the driver call underneath gives up, and a ping that ignores
# the deadline leaves its thread waiting out server selection, joined by every
# later probe. This drives Tina4::Drivers::MongodbReadiness directly against the
# real lab MongoDB and a real closed port, so a probe that drops timeout_ms is
# seen waiting.

require "spec_helper"
require "socket"

RSpec.describe Tina4::Drivers::MongodbReadiness do
  def mongo_uri = ENV.fetch("TINA4_TEST_MONGO_URI", "")

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def closed_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1].tap { server.close }
  end

  def driver_for(uri)
    Tina4::Drivers::MongodbDriver.new.tap { |driver| driver.connect(uri) }
  end

  before do
    skip("[needs:mongodb] TINA4_TEST_MONGO_URI is not set") if mongo_uri.empty?
    require "mongo"
    Mongo::Logger.logger.level = Logger::FATAL
  end

  after { @driver&.close }

  it "a reachable mongodb answers the ping inside the deadline" do
    @driver = driver_for("#{mongo_uri.chomp('/')}/tina4_readiness")
    expect(@driver.readiness_probe(monotonic + 5)).to be(true)
    # Outside a readiness request there is no deadline, and no bound is set.
    expect(@driver.readiness_probe).to be(true)
  end

  it "an unreachable mongodb gives up at the readiness deadline" do
    @driver = driver_for("mongodb://127.0.0.1:#{closed_port}/gone")
    started = monotonic
    expect { @driver.readiness_probe(started + 1.0) }.to raise_error(Mongo::Error)
    # Bounded by what was left of the deadline, not by server selection's own
    # timeout (30 s by default, or the connect timeout).
    expect(monotonic - started).to be < 3.0
  end
end
