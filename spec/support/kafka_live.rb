# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "socket"

# One gate for the live Kafka specs (kafka_integration, kafka_durable_offset,
# kafka_tombstone), so all three read the broker from the canonical
# TINA4_TEST_KAFKA_URL (ADR-0038) instead of a hard-coded localhost:9092, and
# every skip carries a machine-readable [needs:...] tag for the
# TINA4_REQUIRE_SERVICES gate (spec/spec_helper.rb):
#
#   [needs:kafka]         the broker or the rdkafka gem is missing. kafka is an
#                         always-provisioned service, so under the gate this
#                         FAILS the run (the gem is skippable with
#                         BUNDLE_WITHOUT=kafka, the specs never vanish).
#   [needs:posix-rdkafka] Windows: rdkafka compiles librdkafka with mklove,
#                         which does not run there, and the gem's FFI bindings
#                         assume a Unix libc (u_int8_t, malloc in the current
#                         process). A genuine platform limit; the Linux CI job
#                         is the pass that runs these.
module KafkaLive
  module_function

  # "host:port[,host:port]" for bootstrap.servers, from TINA4_TEST_KAFKA_URL
  # (a scheme such as kafka:// is tolerated), else CI's localhost:9092.
  def brokers
    url = ENV["TINA4_TEST_KAFKA_URL"].to_s.strip
    return "localhost:9092" if url.empty?

    url.sub(%r{\A[a-z][a-z0-9+.-]*://}i, "").split("/").first
  end

  def client_loadable?
    require "rdkafka"
    true
  rescue LoadError, StandardError, NotImplementedError
    false
  end

  def reachable?
    host, _, port = brokers.split(",").first.rpartition(":")
    Socket.tcp(host, Integer(port), connect_timeout: 1) { true }
  rescue StandardError
    false
  end

  # nil when the live specs can run, else the tagged skip reason.
  def skip_reason
    if Gem.win_platform? && !client_loadable?
      "[needs:posix-rdkafka] the rdkafka gem (librdkafka) does not build or load on Windows; " \
        "the Linux CI job runs the live Kafka specs"
    elsif ENV["TINA4_TEST_KAFKA_URL"].to_s.strip.empty?
      "[needs:kafka] TINA4_TEST_KAFKA_URL not set"
    elsif !client_loadable?
      "[needs:kafka] rdkafka gem not installed (is the :kafka bundle group excluded?)"
    elsif !reachable?
      "[needs:kafka] Kafka not reachable at #{brokers}"
    end
  end
end
