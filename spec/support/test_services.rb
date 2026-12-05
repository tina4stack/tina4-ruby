# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "uri"

# Where a live test service is, read from the canonical TINA4_TEST_* names
# (ADR-0038, spec/fixtures/test_env_contract.json) with CI's default port as
# the fallback only. A spec that dials a default port directly reaches
# whatever happens to listen there (on a shared box: another project's
# service), and never the lab's, which runs on non-default ports on purpose.
module TestServices
  module_function

  # [host, port] for SERVICE (e.g. "REDIS", "VALKEY", "MEMCACHED", "MONGO"):
  # TINA4_TEST_<SERVICE>_HOST / _PORT first, then the host/port of
  # TINA4_TEST_<SERVICE>_URL (or _URI), then the defaults.
  def endpoint(service, default_port, default_host = "127.0.0.1")
    host = ENV["TINA4_TEST_#{service}_HOST"].to_s.strip
    port = ENV["TINA4_TEST_#{service}_PORT"].to_s.strip
    url = (ENV["TINA4_TEST_#{service}_URL"] || ENV["TINA4_TEST_#{service}_URI"]).to_s.strip
    unless url.empty?
      parsed = parse(url)
      host = parsed.host.to_s if host.empty? && parsed&.host
      port = parsed.port.to_s if port.empty? && parsed&.port
    end
    [host.empty? ? default_host : host, port.empty? ? default_port.to_i : port.to_i]
  end

  # The db index a Redis/Valkey TINA4_TEST_<SERVICE>_URL names in its path
  # ("redis://host:6379/3" -> 3), else *default*. The lab gives each framework
  # its own index; _HOST/_PORT carry none.
  def db_index(service, default)
    path = parse(ENV["TINA4_TEST_#{service}_URL"].to_s.strip)&.path.to_s.delete("/")
    path.match?(/\A\d+\z/) ? path.to_i : default
  end

  # CI exports one RUNTIME name globally, TINA4_MONGO_URI, beside the canonical
  # TINA4_TEST_MONGO_URI, and specs read it. A run that sets only the canonical
  # set (the lab) derives it here, so the coordinate has one source. Never
  # overrides a value the run already set.
  def derive_runtime_env!(env = ENV)
    mongo = env["TINA4_TEST_MONGO_URI"].to_s.strip
    env["TINA4_MONGO_URI"] = mongo if !mongo.empty? && env["TINA4_MONGO_URI"].to_s.strip.empty?
  end

  def parse(url)
    URI(url.include?("://") ? url : "tcp://#{url}")
  rescue URI::InvalidURIError
    nil
  end
end
