# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Validator#integer follows the shapes conversion table (ADR-0124 decision 11).
#
# On 3.13.173 the four Validator.integer checks disagreed on 1.5, true, "0x1A",
# "1_000" and "1e3". Ruby accepted 1.5, "0x1A" and "1_000", because Integer()
# reads all three. Every row of the whole-number table in shapes_contract.json
# (case SHP-16) now gets the same answer from the Validator as from a shape,
# with the same message. Pure logic over the fixture's rows; nothing mocked.

require "spec_helper"

RSpec.describe "Validator#integer follows the shapes conversion table" do
  fixture = JSON.parse(File.read(File.join(__dir__, "fixtures", "shapes_contract.json"), encoding: "UTF-8"))
  table = fixture["invariants"].flat_map { |inv| inv["cases"] }.find { |c| c["id"] == "SHP-16" }["given"]

  def errors_for(value)
    Tina4::Validator.new({ "value" => value }).integer("value").errors
  end

  it "passes every whole number the table accepts" do
    table["accepted"].each { |row| expect(errors_for(row["in"])).to eq([]), row.inspect }
  end

  it "refuses every value the table refuses, in the table's words" do
    table["refused"].each do |row|
      expect(errors_for(row["in"])).to eq([{ field: "value", message: row["problem"] }]), row.inspect
    end
  end

  it "refuses the values the frameworks disagreed on, and the ones Integer() reads" do
    [1.5, true, "0x1A", "1_000", "1e3", "0b11", "0o17", " 12"].each do |value|
      expect(errors_for(value)).to eq([{ field: "value", message: "value must be an integer" }]), value.inspect
    end
  end

  it "still refuses empty text, which only a shape reads as not given" do
    table["not_given"].each do |row|
      expect(errors_for(row["in"])).to eq([{ field: "value", message: row["converter_refuses"] }]), row.inspect
    end
  end

  it "still skips a field that is not there" do
    expect(Tina4::Validator.new({}).integer("value").errors).to eq([])
  end
end
