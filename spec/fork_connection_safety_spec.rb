# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# A forked process never uses a database connection it inherited (ADR-0074).
#
# Puma in cluster mode with preload_app!, or any Process.fork, copies the
# parent's open connections into the child, sockets included. Without a guard
# the child's statement ran on the PARENT's server session - inside the
# parent's open transaction - and a child that exited freed its copy of the
# connection, which made the driver say goodbye (pg's terminate, mysql2's
# COM_QUIT) on the session the parent still uses.
#
# The contract: the child leaves inherited connections (never uses them, never
# lets them speak) and opens its own; the parent's transaction and session are
# untouched, before and after the child exits.
#
# NO MOCKS: spec/support/fork_probe.rb runs in its own process against a real
# PostgreSQL / MySQL. The parent opens, uses, opens a transaction and forks;
# the child writes, commits and exits; the parent rolls back and keeps working.

require "spec_helper"
require "json"
require "open3"
require "securerandom"
require "tina4"

RSpec.describe "Fork connection safety (ADR-0074)" do
  PROBE = File.expand_path("support/fork_probe.rb", __dir__)
  LIB = File.expand_path("../lib", __dir__)
  DDL = {
    "postgres" => "CREATE TABLE {t} (id SERIAL PRIMARY KEY, note VARCHAR(100) NOT NULL)",
    "mysql" => "CREATE TABLE {t} (id INT AUTO_INCREMENT PRIMARY KEY, note VARCHAR(100) NOT NULL) ENGINE=InnoDB"
  }.freeze

  before do
    skip "[needs:os=posix] Process.fork does not exist on this platform" unless Process.respond_to?(:fork)
  end

  { "postgres" => "TINA4_TEST_PG_URL", "mysql" => "TINA4_TEST_MYSQL_URL" }.each do |engine, env_key|
    %w[0 default].each do |pool|
      it "keeps a forked child off the parent's connection (#{engine}, pool #{pool})" do
        url = ENV[env_key].to_s
        skip "[needs:#{engine}] #{env_key} is not set" if url.empty?
        table = "t4fork_#{SecureRandom.hex(5)}"
        setup = Tina4::Database.new(url, pool: 0)
        setup.execute(DDL.fetch(engine).sub("{t}", table))
        out, err, status = Open3.capture3(RbConfig.ruby, PROBE, LIB, url, pool, table)
        expect(status.success?).to be(true), err[-2000, 2000]
        report = JSON.parse(out.lines.last)
        expect(report["child"]).to eq("ok")
        expect(report["rows"]).to eq(["child, committed"]),
                                  "the child's committed write and the parent's rollback must stay independent"
        expect(report["parent_after"]).to eq("ok"), "the parent's session must survive the child's exit"
      ensure
        setup&.execute("DROP TABLE IF EXISTS #{table}") if table
        setup&.close
      end
    end
  end

end
