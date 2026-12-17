# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# PAGE-DEC-01 pagination clamp + cap - feature 24 (pagination_contract.json).
#
# The audit's PAGE-NEGATIVE-OFFSET finding: `page < 1` was NOT clamped in
# Python/Ruby/Node's AutoCrud list handler, so `offset = (page - 1) * per_page`
# handed the driver a NEGATIVE offset - a hard ERROR on PostgreSQL ("OFFSET
# must not be negative") and a silent 0-offset on SQLite (still wrong: the
# envelope reported page:0). PAGE-NO-MAX-LIMIT: an oversized ?limit=/?per_page=
# was honoured verbatim - a client could request the whole table in one query.
#
# PAGE-DEC-01 (OWNER-DECISIONS.md Batch 4): clamp page >= 1 (so offset is never
# negative) and cap the per-page size at Tina4::AutoCrud::MAX_PER_PAGE (100 -
# the same row cap the ORM/DB family shares, and Node's own DEFAULT_ROW_CAP).
#
# Real SQLite (always) + real PostgreSQL :55432 tina4/tina4 (when reachable,
# TINA4_TEST_PG_* to relocate; a real skip, never `describe ..., if:`, so
# TINA4_REQUIRE_SERVICES catches a postgres that should be up but is not)
# through the REAL AutoCrud list handler via the in-process TestClient. No
# mocks. The page=0 case is the one that matters on PostgreSQL: before the fix
# it is a genuine driver ERROR, not just a wrong number.
#
# Mutation-proof (manual): revert the `page = [page, 1].max` clamp in
# lib/tina4/auto_crud.rb and "page zero clamps to page one" goes RED on
# postgres with "OFFSET must not be negative" surfaced through the response;
# restore the clamp and it is GREEN again.

require "spec_helper"
require "socket"

# Declared at TOP LEVEL, never inside RSpec.describe: a class/constant assigned
# in a describe block lands on Object (global) and clobbers other spec files.
# Unique name + unique table so it can never collide with CrudItem et al.
class PageClampWidget < Tina4::ORM
  table_name "page_clamp_widget"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :name, nullable: false
end

RSpec.describe "Pagination clamp + cap (feature 24, PAGE-DEC-01)" do
  # Unique-suffixed constants: a bare constant inside an RSpec.describe leaks
  # onto Object, so name them so they cannot collide with another spec's.
  PGCLAMP_HOST = ENV.fetch("TINA4_TEST_PG_HOST", "127.0.0.1")
  PGCLAMP_PORT = ENV.fetch("TINA4_TEST_PG_PORT", "55432").to_i
  PGCLAMP_USER = ENV.fetch("TINA4_TEST_PG_USERNAME", "tina4")
  PGCLAMP_PASS = ENV.fetch("TINA4_TEST_PG_PASSWORD", "tina4")
  PGCLAMP_DB   = ENV.fetch("TINA4_TEST_PG_DB", "tina4_rb")
  # The offset ceiling, 2^53-1 - the same in all four frameworks.
  PGCLAMP_MAX_OFFSET = 9_007_199_254_740_991

  def self.pgclamp_reachable?(host, port)
    Socket.tcp(host, port, connect_timeout: 2) { true }
  rescue StandardError
    false
  end

  PGCLAMP_REACHABLE = pgclamp_reachable?(PGCLAMP_HOST, PGCLAMP_PORT)

  let(:client) { Tina4::TestClient.new }

  def pgclamp_url
    "postgres://#{PGCLAMP_HOST}:#{PGCLAMP_PORT}/#{PGCLAMP_DB}"
  end

  def sqlite_db(tmp_dir)
    Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "pageclamp.db"))
  end

  def pg_db
    Tina4::Database.new(pgclamp_url, username: PGCLAMP_USER, password: PGCLAMP_PASS)
  end

  def seed(db, engine)
    db.execute("DROP TABLE IF EXISTS page_clamp_widget")
    ddl = if engine == :postgres
      "CREATE TABLE page_clamp_widget (id SERIAL PRIMARY KEY, name TEXT NOT NULL)"
    else
      "CREATE TABLE page_clamp_widget (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)"
    end
    db.execute(ddl)
    5.times { |i| db.execute("INSERT INTO page_clamp_widget (name) VALUES (?)", ["w#{i}"]) }
  end

  # Top the seeded five rows up to `total` (w5, w6, ...).
  def add_rows(total)
    (5...total).each { |i| @db.execute("INSERT INTO page_clamp_widget (name) VALUES (?)", ["w#{i}"]) }
  end

  def register(db)
    Tina4.bind_database(db)
    Tina4::Router.clear!
    Tina4::AutoCrud.clear!
    Tina4::AutoCrud.generate_routes_for(PageClampWidget)
  end

  # Slug the release audit greps for: page_zero_clamps_to_page_one
  shared_examples "page zero clamps to page one" do
    it "page zero clamps to page one" do
      %w[0 -3].each do |bad_page|
        response = client.get("/api/page_clamp_widget?page=#{bad_page}&per_page=10")
        expect(response.status).to eq(200), "page=#{bad_page} must not error (got #{response.status}): #{response.body}"

        body = response.json
        expect(body["page"]).to eq(1), "page=#{bad_page} -> envelope page #{body['page']}, want 1"
        expect(body["offset"]).to eq(0), "page=#{bad_page} -> envelope offset #{body['offset']}, want 0"
        expect(body["records"].length).to eq(5)
      end
    end
  end

  # Slug the release audit greps for: oversized_per_page_is_capped
  shared_examples "oversized per page is capped" do
    it "oversized per page is capped" do
      response = client.get("/api/page_clamp_widget?per_page=1000000")
      expect(response.status).to eq(200)
      body = response.json
      expect(body["per_page"]).to eq(100)
      expect(body["limit"]).to eq(100)

      # The alternate ?limit= spelling (no ?page=) takes the same cap.
      response2 = client.get("/api/page_clamp_widget?limit=999999")
      body2 = response2.json
      expect(body2["limit"]).to eq(100)
      expect(body2["per_page"]).to eq(100)
    end
  end

  # Slug the release audit greps for: negative_offset_clamps_to_zero
  shared_examples "negative offset clamps to zero" do
    it "negative offset clamps to zero" do
      %w[-5 -100].each do |bad_offset|
        response = client.get("/api/page_clamp_widget?offset=#{bad_offset}&limit=10")
        expect(response.status).to eq(200), "offset=#{bad_offset} must not error (got #{response.status}): #{response.body}"

        body = response.json
        expect(body["offset"]).to eq(0), "offset=#{bad_offset} -> envelope offset #{body['offset']}, want 0"
        expect(body["page"]).to eq(1), "offset=#{bad_offset} -> envelope page #{body['page']}, want 1"
        expect(body["records"].length).to eq(5)
      end
    end
  end

  # Slug the release audit greps for: zero_or_negative_limit_clamps_to_one
  shared_examples "zero or negative limit clamps to one" do
    it "zero or negative limit clamps to one" do
      %w[0 -5].each do |bad_limit|
        response = client.get("/api/page_clamp_widget?limit=#{bad_limit}")
        expect(response.status).to eq(200), "limit=#{bad_limit} must not error (got #{response.status}): #{response.body}"

        body = response.json
        expect(body["limit"]).to eq(1), "limit=#{bad_limit} -> envelope limit #{body['limit']}, want 1"
        expect(body["per_page"]).to eq(1), "limit=#{bad_limit} -> envelope per_page #{body['per_page']}, want 1"
        expect(body["records"].length).to eq(1), "limit=#{bad_limit} -> expected 1 row"
        expect(body["total"]).to eq(5), "limit=#{bad_limit} -> total must stay the true count, got #{body['total']}"
      end
    end
  end

  # Slug the release audit greps for: per_page_zero_on_page_path_clamps_to_one
  shared_examples "per page zero on page path clamps to one" do
    it "per page zero on page path clamps to one" do
      # The page path has its own floor: ?page=2&per_page=0 is page 2 of a
      # one-row page (the second row); a negative per_page never derives a
      # negative offset.
      %w[0 -5].each do |bad|
        response = client.get("/api/page_clamp_widget?page=2&per_page=#{bad}&sort=id")
        expect(response.status).to eq(200), "per_page=#{bad} must not error (got #{response.status}): #{response.body}"

        body = response.json
        expect(body["per_page"]).to eq(1), "per_page=#{bad} -> per_page #{body['per_page']}"
        expect(body["limit"]).to eq(1), "per_page=#{bad} -> limit #{body['limit']}"
        expect(body["page"]).to eq(2), "per_page=#{bad} -> page #{body['page']}"
        expect(body["offset"]).to eq(1), "per_page=#{bad} -> offset #{body['offset']}"
        expect(body["records"].map { |r| r["name"] }).to eq(["w1"])
        expect(body["total"]).to eq(5)
      end
    end
  end

  # Slug the release audit greps for: offset_with_zero_limit_is_not_an_error
  shared_examples "offset with zero limit is not an error" do
    it "offset with zero limit is not an error" do
      add_rows(10)
      response = client.get("/api/page_clamp_widget?offset=7&limit=0&sort=id")
      expect(response.status).to eq(200), "offset=7&limit=0 must not error (got #{response.status}): #{response.body}"

      body = response.json
      expect(body["limit"]).to eq(1)
      expect(body["offset"]).to eq(7)
      expect(body["page"]).to eq(8)
      expect(body["records"].map { |r| r["name"] }).to eq(["w7"])
      expect(body["total"]).to eq(10)
    end
  end

  # Slug the release audit greps for: non_numeric_limit_falls_back_to_default
  shared_examples "non numeric limit falls back to default" do
    it "non numeric limit falls back to default" do
      # ?limit=abc is the default page of 10, as in Python ("abc".to_i is 0,
      # which used to floor to a one-row page).
      add_rows(12)
      response = client.get("/api/page_clamp_widget?limit=abc")
      expect(response.status).to eq(200), "limit=abc must not error (got #{response.status}): #{response.body}"

      body = response.json
      expect(body["limit"]).to eq(10)
      expect(body["per_page"]).to eq(10)
      expect(body["offset"]).to eq(0)
      expect(body["records"].length).to eq(10)
      expect(body["total"]).to eq(12)
    end
  end

  # Slug the release audit greps for: huge_offset_clamps
  shared_examples "huge offset clamps" do
    it "huge offset clamps" do
      # An offset past 2^53-1, sent directly or derived from a huge ?page=, is
      # clamped to 9007199254740991 instead of reaching the driver.
      %w[offset page].each do |param|
        query = "#{param}=99999999999999999999&limit=10"
        response = client.get("/api/page_clamp_widget?#{query}")
        expect(response.status).to eq(200), "#{query} must not error (got #{response.status}): #{response.body}"

        body = response.json
        expect(body["offset"]).to eq(PGCLAMP_MAX_OFFSET), "#{query} -> offset #{body['offset']}"
        expect(body["limit"]).to eq(10)
        expect(body["page"]).to eq((PGCLAMP_MAX_OFFSET / 10) + 1), "#{query} -> page #{body['page']}"
        expect(body["records"]).to eq([])
        expect(body["total"]).to eq(5)
      end
    end
  end

  # Slug the release audit greps for: huge_offset_with_limit_one_reports_a_representable_page
  shared_examples "huge offset with limit one reports a representable page" do
    it "huge offset with limit one reports a representable page" do
      # With the offset at 2^53-1 and a one-row page, offset / limit + 1 is 2^53,
      # which the strict JSON encoder refuses. PAGE-DEC-01 (clamp, never
      # refuse): the reported page is capped at 2^53-1 too.
      %w[offset page].each do |param|
        query = "#{param}=99999999999999999999&limit=1"
        response = client.get("/api/page_clamp_widget?#{query}")
        expect(response.status).to eq(200), "#{query} must not error (got #{response.status}): #{response.body}"

        body = response.json
        expect(body["offset"]).to eq(PGCLAMP_MAX_OFFSET), "#{query} -> offset #{body['offset']}"
        expect(body["limit"]).to eq(1)
        expect(body["page"]).to eq(PGCLAMP_MAX_OFFSET), "#{query} -> page #{body['page']}"
        expect(body["records"]).to eq([])
        expect(body["total"]).to eq(5)
      end
    end
  end

  # Both envelope producers - DatabaseResult (fetch) and ModelCollection (the
  # ORM reads) - cap the page for a direct caller too.
  shared_examples "to paginate caps a huge page" do
    it "to paginate caps a huge page" do
      fetched = @db.fetch("SELECT * FROM page_clamp_widget", [], limit: 1, offset: PGCLAMP_MAX_OFFSET).to_paginate
      expect(fetched[:page]).to eq(PGCLAMP_MAX_OFFSET), "DatabaseResult page #{fetched[:page]}"
      expect(fetched[:offset]).to eq(PGCLAMP_MAX_OFFSET)

      collected = PageClampWidget.all(limit: 1, offset: PGCLAMP_MAX_OFFSET).to_paginate
      expect(collected[:page]).to eq(PGCLAMP_MAX_OFFSET), "ModelCollection page #{collected[:page]}"
      expect(collected[:offset]).to eq(PGCLAMP_MAX_OFFSET)
    end
  end

  context "sqlite" do
    around do |example|
      Dir.mktmpdir("tina4_pageclamp") do |tmp_dir|
        @db = sqlite_db(tmp_dir)
        seed(@db, :sqlite)
        register(@db)
        example.run
        @db.close
      end
    end

    include_examples "page zero clamps to page one"
    include_examples "oversized per page is capped"
    include_examples "negative offset clamps to zero"
    include_examples "zero or negative limit clamps to one"
    include_examples "per page zero on page path clamps to one"
    include_examples "offset with zero limit is not an error"
    include_examples "non numeric limit falls back to default"
    include_examples "huge offset clamps"
    include_examples "huge offset with limit one reports a representable page"
    include_examples "to paginate caps a huge page"
  end

  context "postgres" do
    before do
      skip "no reachable postgres at #{PGCLAMP_HOST}:#{PGCLAMP_PORT} (set TINA4_TEST_PG_*)" unless PGCLAMP_REACHABLE
      @db = pg_db
      seed(@db, :postgres)
      register(@db)
    end

    after do
      @db.execute("DROP TABLE IF EXISTS page_clamp_widget")
      @db.close
    rescue StandardError
      nil
    end

    include_examples "page zero clamps to page one"
    include_examples "oversized per page is capped"
    include_examples "negative offset clamps to zero"
    include_examples "zero or negative limit clamps to one"
    include_examples "per page zero on page path clamps to one"
    include_examples "offset with zero limit is not an error"
    include_examples "non numeric limit falls back to default"
    include_examples "huge offset clamps"
    include_examples "huge offset with limit one reports a representable page"
    include_examples "to paginate caps a huge page"
  end
end
