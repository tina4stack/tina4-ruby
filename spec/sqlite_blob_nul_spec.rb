# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A binary (ASCII-8BIT) String bound into a SQLite BLOB column round-trips
# byte for byte.
#
# Guard for the PHP bug where a binary string bound as TEXT came back cut at
# its first NUL: silent data loss. The sqlite3 gem binds an ASCII-8BIT String
# as a BLOB and reads a BLOB back as ASCII-8BIT, the Ruby side of the Python
# contract (bytes -> BLOB -> bytes). This spec keeps it that way through
# Database execute/fetch/fetch_one and the ORM save/find_by_id/load path.
#
# NO MOCKS: a real SQLite file in a temp dir.
require "spec_helper"
require "tmpdir"
require "securerandom"

# Top level, unique name and table (see autocrud_contract_spec.rb).
class SqliteBlobNulItem < Tina4::ORM
  table_name "blob_nul_item"
  integer_field :id, primary_key: true
  blob_field :data
end

RSpec.describe "SQLite BLOB bytes past a NUL" do
  small = "\x00\x01\xffab\x00cd\x00".b
  big = SecureRandom.random_bytes(65_536).b
  (0...big.bytesize).step(7) { |i| big.setbyte(i, 0) }
  payloads = { "nul-led 9 bytes" => small, "64 KiB with NULs" => big }

  let(:tmp_dir) { Dir.mktmpdir("tina4_blobnul") }
  let(:db) { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "blobnul.db")) }

  before do
    db.execute("CREATE TABLE blobs (id INTEGER PRIMARY KEY, data BLOB)")
    db.execute("CREATE TABLE blob_nul_item (id INTEGER PRIMARY KEY, data BLOB)")
    db.commit
  end

  after do
    db.close
    FileUtils.rm_rf(tmp_dir)
  end

  def expect_stored_as_blob(db, table, payload)
    meta = db.fetch_one("SELECT typeof(data) AS t, length(data) AS n FROM #{table} WHERE id = 1")
    expect(meta[:t]).to eq("blob")
    expect(meta[:n]).to eq(payload.bytesize)
  end

  payloads.each do |label, payload|
    it "keeps every byte through Database execute and fetch (#{label})" do
      db.execute("INSERT INTO blobs (id, data) VALUES (?, ?)", [1, payload])
      db.commit

      one = db.fetch_one("SELECT data FROM blobs WHERE id = ?", [1])
      expect(one[:data].encoding).to eq(Encoding::ASCII_8BIT)
      expect(one[:data].bytesize).to eq(payload.bytesize)
      expect(one[:data]).to eq(payload)

      rows = db.fetch("SELECT data FROM blobs WHERE id = ?", [1]).records
      expect(rows.first[:data]).to eq(payload)

      expect_stored_as_blob(db, "blobs", payload)
    end

    it "keeps every byte through ORM save and load (#{label})" do
      Tina4.bind_database(db)
      expect(SqliteBlobNulItem.new(id: 1, data: payload).save).to be_truthy

      found = SqliteBlobNulItem.find_by_id(1)
      expect(found.data.encoding).to eq(Encoding::ASCII_8BIT)
      expect(found.data.bytesize).to eq(payload.bytesize)
      expect(found.data).to eq(payload)

      loaded = SqliteBlobNulItem.new
      expect(loaded.load("id = ?", [1])).to be(true)
      expect(loaded.data).to eq(payload)

      expect_stored_as_blob(db, "blob_nul_item", payload)
    end
  end

  it "binds plain UTF-8 text as TEXT, not a BLOB" do
    db.execute("CREATE TABLE names (id INTEGER PRIMARY KEY, name TEXT)")
    db.execute("INSERT INTO names (id, name) VALUES (?, ?)", [1, "Zoë"])
    db.commit
    row = db.fetch_one("SELECT name, typeof(name) AS t FROM names WHERE name = ?", ["Zoë"])
    expect(row[:t]).to eq("text")
    expect(row[:name]).to eq("Zoë")
  end
end
