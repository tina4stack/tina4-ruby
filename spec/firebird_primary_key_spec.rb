# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Firebird primary-key introspection (regression).
#
# columns(table) hardcoded `primary_key: false` for every column -- it never
# queried the constraint catalogue at all. So primary_key(table) always answered
# [] on Firebird, which silently breaks everything that introspects the key,
# most seriously the 3.13.94 filterless-write guard that lifts the PK out of the
# data hash when no filter is given.
#
# Found by running the Python master against a live Firebird 5.0.4 and then
# checking the other three: Python and Node carried the identical hardcoded
# false; PHP already computed it from its pkFields and was never affected.
#
# columns(table) also reported no primary_key_position (ADR-0044 amendment),
# so primary_key(table) fell back to table-column order: a composite
# PRIMARY KEY (b, a) came back as a, b.
#
# Needs a real Firebird, so it is gated -- there is no honest way to prove a
# catalogue query works without the catalogue.

require "spec_helper"

RSpec.describe "Firebird primary-key introspection", :firebird do
  before(:all) do
    @url = ENV["TINA4_TEST_FIREBIRD_URL"]
    skip "[needs:firebird] TINA4_TEST_FIREBIRD_URL not set (needs a live Firebird)" if @url.nil? || @url.empty?
  end

  let(:db) { Tina4::Database.new(@url, username: "SYSDBA", password: "masterkey") }

  around do |example|
    begin
      db.execute("DROP TABLE pk_probe")
    rescue StandardError
      nil # first run has nothing to drop
    end
    db.execute(
      "CREATE TABLE pk_probe (" \
      "  id INTEGER NOT NULL, " \
      "  code VARCHAR(10) NOT NULL, " \
      "  label VARCHAR(50), " \
      "  PRIMARY KEY (id, code)" \
      ")"
    )
    example.run
  ensure
    begin
      db.execute("DROP TABLE pk_probe")
    rescue StandardError
      nil
    end
  end

  it "flags EVERY column of a composite primary key" do
    flagged = db.columns("pk_probe").select { |c| c[:primary_key] }
                .map { |c| c[:name].to_s.strip.upcase }
    # A composite key reporting only its first column builds a WHERE that matches
    # too many rows -- the same shape as the SQLite pk-position bug.
    expect(flagged.sort).to eq(%w[CODE ID])
  end

  it "does NOT flag a non-key column" do
    label = db.columns("pk_probe").find { |c| c[:name].to_s.strip.upcase == "LABEL" }
    expect(label[:primary_key]).to be false
  end

  it "surfaces the composite key through the public primary_key helper" do
    expect(db.primary_key("pk_probe").map { |c| c.to_s.upcase }.sort).to eq(%w[CODE ID])
  end
end

RSpec.describe "Firebird primary-key position", :firebird do
  before(:all) do
    @url = ENV["TINA4_TEST_FIREBIRD_URL"]
    skip "[needs:firebird] TINA4_TEST_FIREBIRD_URL not set (needs a live Firebird)" if @url.nil? || @url.empty?
  end

  let(:db) { Tina4::Database.new(@url, username: "SYSDBA", password: "masterkey") }
  let(:tables) { %w[pk_order_probe pk_single_probe pk_table_order_probe] }

  def drop_probes
    tables.each do |table|
      db.execute("DROP TABLE #{table}")
    rescue StandardError
      nil # first run has nothing to drop
    end
  end

  around do |example|
    drop_probes
    # Key declared (b, a): the reverse of table-column order.
    db.execute(
      "CREATE TABLE pk_order_probe (" \
      "  a INTEGER NOT NULL, " \
      "  b INTEGER NOT NULL, " \
      "  val VARCHAR(20), " \
      "  PRIMARY KEY (b, a)" \
      ")"
    )
    db.execute("CREATE TABLE pk_single_probe (id INTEGER NOT NULL PRIMARY KEY, name VARCHAR(20))")
    db.execute("CREATE TABLE pk_table_order_probe (x INTEGER NOT NULL, y INTEGER NOT NULL, PRIMARY KEY (x, y))")
    example.run
  ensure
    drop_probes
    db.close
  end

  def columns_by_name(table)
    db.columns(table).to_h { |c| [c[:name].to_s.downcase, c] }
  end

  it "reports each key column's place in the declared key" do
    cols = columns_by_name("pk_order_probe")
    expect(cols.keys).to eq(%w[a b val])
    expect(cols["b"][:primary_key_position]).to eq(1)
    expect(cols["a"][:primary_key_position]).to eq(2)
    expect(cols["val"][:primary_key_position]).to be_nil
  end

  it "returns a composite key in declared order, not table-column order" do
    expect(db.primary_key("pk_order_probe").map(&:downcase)).to eq(%w[b a])
  end

  it "returns a composite key declared in table order in that order" do
    expect(db.primary_key("pk_table_order_probe").map(&:downcase)).to eq(%w[x y])
  end

  it "reports a single-column key at position 1 and a plain column at nil" do
    cols = columns_by_name("pk_single_probe")
    expect(cols["id"][:primary_key]).to be true
    expect(cols["id"][:primary_key_position]).to eq(1)
    expect(cols["name"][:primary_key]).to be false
    expect(cols["name"][:primary_key_position]).to be_nil
    expect(db.primary_key("pk_single_probe").map(&:downcase)).to eq(%w[id])
  end

  it "updates exactly the keyed row when no filter is given" do
    db.insert("pk_order_probe", { a: 1, b: 1, val: "one" })
    db.insert("pk_order_probe", { a: 1, b: 2, val: "two" })
    db.insert("pk_order_probe", { a: 2, b: 2, val: "three" })
    db.commit
    result = db.update("pk_order_probe", { a: 1, b: 2, val: "changed" })
    db.commit
    expect(result.affected_rows).to eq(1)
    rows = db.fetch("SELECT a, b, val FROM pk_order_probe ORDER BY b, a").records
    expect(rows.map { |r| [r[:val], r[:a], r[:b]] }).to eq([["one", 1, 1], ["changed", 1, 2], ["three", 2, 2]])
  end
end
