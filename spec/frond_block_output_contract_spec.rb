# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "json"
require "tmpdir"

# Block output is text, never template code
# (fixtures/frond_block_output_contract.json, the same file in all four
# frameworks). Real engine, real template files.
RSpec.describe "Frond block output contract" do
  contract = JSON.parse(File.read(File.join(__dir__, "fixtures", "frond_block_output_contract.json"), encoding: "UTF-8"))

  contract["cases"].each do |example_case|
    it "block output is text, never template code: #{example_case["name"]}" do
      Dir.mktmpdir("tina4-frond-blocks") do |dir|
        example_case["templates"].each { |name, source| File.write(File.join(dir, name), source) }
        engine = Tina4::Frond.new(template_dir: dir)
        2.times do # the second render comes from the template cache
          output = engine.render(example_case["render"], example_case["data"])
          matcher = example_case.key?("expected") ? eq(example_case["expected"]) : include(example_case["contains"])
          expect(output).to matcher
        end
        refresh = example_case["refresh"]
        next unless refresh

        expect(Tina4::Frond.render_live(refresh["fragment"], refresh["data"])).to eq(refresh["expected"])
      end
    end
  end
end
