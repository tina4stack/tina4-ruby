# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# ORM ModelCollection - the runner for ormcollection_contract.json (ADR-0064).
#
# spec/fixtures/ormcollection_contract.json is a byte-for-byte copy of
# tina4-documentation/plan/v3/fixtures/ormcollection_contract.json. The table,
# the seed and every call come from it; the Python, PHP and Node runners read the
# same bytes and carry the same case names.
#
# Every case runs on a real SQLite FILE and on the real PostgreSQL named by
# TINA4_TEST_PG_URL. The table is filled with plain INSERTs, never through the
# ORM under test. NO MOCKS.
#
# Mutation-proved: making the collection total the page length turns "where
# total is outside pagination" red; dropping the soft-delete filter from where()
# turns "the live total excludes soft deleted rows" red.

require "spec_helper"
require "json"
require "tmpdir"
require "fileutils"

ORMCOLL_CONTRACT = JSON.parse(File.read(File.join(__dir__, "fixtures", "ormcollection_contract.json")))

class OrmCollItem < Tina4::ORM
  table_name ORMCOLL_CONTRACT["table"]
  self.soft_delete = true
  integer_field :id, primary_key: true
  string_field :name
  string_field :category
  integer_field :is_deleted, default: 0
end

RSpec.describe "ORM ModelCollection contract (ormcollection_contract.json)" do
  contract = ORMCOLL_CONTRACT
  calls = contract["calls"].to_h { |call| [call["name"], call] }
  pk_calls = contract["pk_calls"].to_h { |call| [call["name"], call] }
  table = contract["table"]
  scalars = %w[page per_page total_pages limit offset]

  def seed_rows(contract)
    contract["seed"].flat_map do |block|
      (block["from"]..block["to"]).map do |id|
        [id, "#{block['name_prefix']}#{id}", block["category"], block["is_deleted"]]
      end
    end
  end

  def run_call(call)
    limit = call["limit"]
    offset = call["offset"]
    case call["method"]
    when "where" then OrmCollItem.where(call["filter"], call["params"], limit: limit, offset: offset)
    when "select" then OrmCollItem.select(call["sql"], call["params"], limit: limit, offset: offset)
    when "find_filter" then OrmCollItem.find(call["filter_map"], limit: limit, offset: offset)
    when "all" then OrmCollItem.all(limit: limit, offset: offset)
    when "with_trashed" then OrmCollItem.with_trashed(call["filter"], call["params"], limit: limit, offset: offset)
    else raise "unknown method in fixture: #{call['method']}"
    end
  end

  def stringify(hash)
    hash.to_h { |key, value| [key.to_s, value] }
  end

  contract["engines"].each do |engine|
    context "on #{engine}" do
      before(:each) do
        if engine == "sqlite"
          @dir = Dir.mktmpdir("tina4-ormcoll")
          @db = Tina4::Database.new("sqlite:///" + File.join(@dir, "ormcollection.db"))
        else
          url = ENV["TINA4_TEST_PG_URL"].to_s
          skip "[needs:postgres] TINA4_TEST_PG_URL is not set" if url.empty?
          @db = Tina4::Database.new(url)
        end
        begin
          @db.execute("DROP TABLE IF EXISTS #{table}")
        rescue StandardError
          nil
        end
        @db.execute(contract["ddl"])
        @db.execute_many("INSERT INTO #{table} (id, name, category, is_deleted) VALUES (?, ?, ?, ?)", seed_rows(contract))
        Tina4.bind_database(@db)
      end

      after(:each) do
        if @db
          begin
            @db.execute("DROP TABLE IF EXISTS #{table}")
          rescue StandardError
            nil
          end
          @db.close
        end
        FileUtils.rm_rf(@dir) if @dir
      end

      check = lambda do |example, name|
        call = calls.fetch(name)
        expect_ = call["expect"]
        rows = example.run_call(call)
        example.expect(rows).to example.be_a(Tina4::ModelCollection)
        example.expect(rows).to example.be_a(Array)
        example.expect(rows.size).to example.eq(expect_["length"])
        example.expect(rows.get_total_records).to example.eq(expect_["total"])

        envelope = example.stringify(rows.to_paginate)
        example.expect(envelope.keys.sort).to example.eq(contract["envelope_keys"].sort)
        example.expect(envelope["total"]).to example.eq(expect_["total"])
        scalars.each { |key| example.expect([key, envelope[key]]).to example.eq([key, expect_[key]]) }
        example.expect(envelope["records"].size).to example.eq(expect_["length"])
        envelope["records"].each do |record|
          example.expect(record).to example.be_a(Hash)
          example.expect(record.keys.map(&:to_s).sort).to example.eq(contract["model_keys"].sort)
        end
        rows
      end

      # -------------------------------------- total is outside pagination
      it("where total is outside pagination") { check.call(self, "where total is outside pagination") }
      it("the last partial page") { check.call(self, "the last partial page") }
      it("an empty page still reports the total") { check.call(self, "an empty page still reports the total") }
      it("zero matches report a zero total") { check.call(self, "zero matches report a zero total") }

      # ----------------------------------- every reader carries the total
      it("select carries the total") { check.call(self, "select carries the total") }
      it("find with a filter carries the total") { check.call(self, "find with a filter carries the total") }
      it("all carries the live table total") { check.call(self, "all carries the live table total") }

      # ------------------------------------------------------ soft delete
      it "the live total excludes soft deleted rows" do
        rows = check.call(self, "the live total excludes soft deleted rows")
        expect(rows.map { |row| row.is_deleted.to_i }.uniq).to eq([0])
      end

      it("with trashed counts soft deleted rows") { check.call(self, "with trashed counts soft deleted rows") }

      # ----------------------------------- the envelope matches db fetch
      it "the envelope matches db fetch to paginate" do
        calls.each do |name, call|
          orm = stringify(run_call(call).to_paginate)
          raw = stringify(@db.fetch(call["fetch_sql"], call["params"] || [], limit: call["limit"], offset: call["offset"]).to_paginate)
          expect([name, orm.keys.sort]).to eq([name, raw.keys.sort])
          (["total"] + scalars).each { |key| expect([name, key, orm[key]]).to eq([name, key, raw[key]]) }
          expect([name, orm["records"].size]).to eq([name, raw["records"].size])
          orm["records"].zip(raw["records"]).each do |record, row|
            expect([name, record.keys.map(&:to_s).sort]).to eq([name, row.keys.map(&:to_s).sort])
          end
        end
      end

      # ----------------------------------------------- list compatibility
      it "the collection is list compatible" do
        rows = run_call(calls.fetch("where total is outside pagination"))
        expect(rows).to be_a(Array)
        expect(rows.size).to eq(20)
        expect(rows.count).to eq(20)
        expect(rows[0]).to be_a(OrmCollItem)
        expect(rows.each.map(&:id)).to eq(rows.map(&:id))
        expect(rows[2, 3].size).to eq(3)
        expect(rows[2, 3].first).to be_a(OrmCollItem)
        decoded = JSON.parse(JSON.generate(rows.map(&:to_h)))
        expect(decoded.size).to eq(20)
        expect(decoded.first.keys.sort).to eq(contract["model_keys"].sort)
      end

      # -------------------------------------- find(pk) stays a single model
      find_pk = lambda do |example, name|
        call = pk_calls.fetch(name)
        found = OrmCollItem.find(call["pk"])
        if call["expect"].nil?
          example.expect(found).to example.be_nil
          next
        end
        example.expect(found).to example.be_a(OrmCollItem)
        example.expect(found).not_to example.be_a(Array)
        example.expect(found.id.to_i).to example.eq(call["pk"])
        example.expect(found.name).to example.eq(call["expect"]["name"])
        example.expect(found.category).to example.eq(call["expect"]["category"])
      end

      it("find by primary key returns one model") { find_pk.call(self, "find by primary key returns one model") }
      it("find by a missing primary key returns null") { find_pk.call(self, "find by a missing primary key returns null") }
      it("find by a soft deleted primary key returns null") { find_pk.call(self, "find by a soft deleted primary key returns null") }
    end
  end
end
