# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Fail a CI leg whose rspec run left anything pending, or ran nothing.
#
# rspec exits 0 when every example is pending, and when it runs none at all, so
# a green exit code is not evidence a leg exercised anything. Every CI leg writes
# rspec's JSON report and hands it here:
#
#   ruby scripts/assert_no_pending.rb LABEL REPORT.json [MIN_EXAMPLES]
#
# The leg fails when the report is missing or unreadable, when any example is
# pending (skip, pending, xit), when any failed, or when fewer than MIN_EXAMPLES
# ran (default 1). An example that cannot run in a job is excluded there with a
# tag (--tag ~firebird, ~graph_live, ~oidc, ~ultipa_lab) and run by the job that
# provides what it needs; it is never left pending.

require "json"

label, report, min = ARGV
abort("usage: ruby scripts/assert_no_pending.rb LABEL REPORT.json [MIN_EXAMPLES]") unless label && report
min = Integer(min || 1)

begin
  data = JSON.parse(File.read(report))
rescue Errno::ENOENT, JSON::ParserError => e
  puts "::error::#{label}: no readable rspec JSON report at #{report} (#{e.class}) - the leg proved nothing"
  exit 1
end

summary = data.fetch("summary")
examples = summary.fetch("example_count")
failures = summary.fetch("failure_count")
pending = summary.fetch("pending_count")
outside = summary.fetch("errors_outside_of_examples_count", 0)
problems = []
problems << "#{failures} failed" if failures.positive?
problems << "#{outside} errors outside of examples (a spec file failed to load)" if outside.positive?
if pending.positive?
  problems << "#{pending} pending"
  data.fetch("examples").select { |e| e["status"] == "pending" }.each do |e|
    puts "  pending: #{e['full_description']} (#{e['file_path']}:#{e['line_number']}): #{e['pending_message']}"
  end
end
problems << "only #{examples} examples ran (expected at least #{min})" if examples < min

if problems.empty?
  puts "#{label}: #{examples} examples, 0 failures, 0 pending"
  exit 0
end

puts "::error::#{label}: #{problems.join(', ')}. Provision what the example needs, or exclude it here " \
     "with a tag and run it in the job that has it."
exit 1
