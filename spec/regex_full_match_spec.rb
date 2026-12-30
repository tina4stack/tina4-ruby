# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A field's pattern must match the WHOLE value (owner ruling, 2026-12-30).
#
# Measured on 3.13.174: Ruby's match? found a match anywhere, so "abc" took
# "xabc" and "abcx", "a|b" took "ab", and because Ruby's ^ and $ are LINE
# anchors "^abc$" took "abc\nabc". Python matched from the start only. The
# same table runs in all four:
#   tina4-python/tests/test_regex_full_match.py
#   tina4-php/tests/RegexFullMatchTest.php
#   tina4-nodejs/test/regexFullMatch.test.ts
# Pure logic over the real Validator and ORM, plus a real SQLite save.

require "spec_helper"
require "tmpdir"

class FullMatchSave < Tina4::ORM
  table_name "fullmatch_save"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :code, pattern: "[A-Z]{3}"
end

RSpec.describe "a field's pattern matches the whole value" do
  # [pattern, value, matches] - the same rows, the same answers, in all four.
  # A method, not a constant: a constant in a describe block lands on Object.
  def self.table
    [
      ["abc", "abc", true], ["abc", "xabc", false], ["abc", "abcx", false],
      ["abc", "a", false], ["abc", "ab", false],
      ["^abc", "abc", true], ["^abc", "xabc", false], ["^abc", "abcx", false],
      ["^abc", "a", false], ["^abc", "ab", false],
      ["abc$", "abc", true], ["abc$", "xabc", false], ["abc$", "abcx", false],
      ["abc$", "a", false], ["abc$", "ab", false],
      ["a|b", "abc", false], ["a|b", "xabc", false], ["a|b", "abcx", false],
      ["a|b", "a", true], ["a|b", "ab", false],
      # the other branch of an alternation is whole too
      ["a|b", "b", true],
      # an already-anchored pattern still works
      ["^abc$", "abc", true],
      # a trailing newline can't slip past $
      ["abc$", "abc\n", false],
      ["^abc$", "abc\n", false],
      # nor can a second line slip past ^ and $
      ["^abc$", "abc\nabc", false]
    ]
  end

  def validator_accepts(pattern, value)
    Tina4::Validator.new({ "code" => value }).regex("code", pattern).is_valid?
  end

  def orm_accepts(pattern, value)
    model = Class.new(Tina4::ORM) do
      table_name "fullmatch_code"
      integer_field :id, primary_key: true, auto_increment: true
      string_field :code, pattern: pattern
    end
    model.new(code: value).validate.empty?
  end

  table.each do |pattern, value, matches|
    it "the validator regex rule matches the whole value: #{pattern.inspect} #{value.inspect}" do
      expect(validator_accepts(pattern, value)).to be matches
    end

    it "an orm field pattern matches the whole value: #{pattern.inspect} #{value.inspect}" do
      expect(orm_accepts(pattern, value)).to be matches
    end
  end

  it "the old partial match is still available by writing it" do
    # The CHANGELOG's upgrading note: wrap the pattern in .* to match a part.
    expect(validator_accepts(".*abc.*", "xabcx")).to be true
    expect(orm_accepts(".*abc.*", "xabcx")).to be true
  end

  it "a pattern keeps its flags" do
    expect(validator_accepts(/ABC/i, "abc")).to be true
    expect(validator_accepts(/ABC/i, "abcx")).to be false
    expect(orm_accepts(/ABC/i, "abc")).to be true
    expect(orm_accepts(/ABC/i, "xabc")).to be false
  end

  it "a Regexp's own line anchors don't let a second line through" do
    expect(validator_accepts(/^abc$/, "abc")).to be true
    expect(validator_accepts(/^abc$/, "abc\nabc")).to be false
    expect(orm_accepts(/^[0-9]+$/, "123\nabc")).to be false
  end

  it "an extended pattern ending in a comment still ends at the value" do
    pattern = /abc # three letters/x
    expect(Tina4::RegexMatch.whole?(pattern, "abc")).to be true
    expect(Tina4::RegexMatch.whole?(pattern, "abcx")).to be false
    expect(Tina4::RegexMatch.whole?(pattern, "xabc")).to be false
  end

  describe "on save" do
    let(:tmp_dir) { Dir.mktmpdir("tina4_fullmatch") }
    let(:db) { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "fullmatch.db")) }

    before(:each) do
      Tina4.bind_database(db)
      db.execute("CREATE TABLE fullmatch_save (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT)")
    end

    after(:each) do
      db.close
      FileUtils.remove_entry(tmp_dir) if File.exist?(tmp_dir)
    end

    it "a partly matching value never reaches the database" do
      expect(FullMatchSave.new(code: "ABCD").save).to be false
      expect(FullMatchSave.new(code: "ABC").save).not_to be false
      rows = db.fetch("SELECT code FROM fullmatch_save").to_a
      expect(rows.map { |r| r[:code] || r["code"] }).to eq(["ABC"])
    end
  end
end
