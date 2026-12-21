# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# One process of spec/session_logout_contract_spec.rb. The store comes from the
# environment, as it does for an application.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "tina4"
require "json"

$stdout.sync = true
mode = ARGV[0]

if mode == "seed"
  ids = Array.new(ARGV[1].to_i) do
    session = Tina4::Session.new({})
    session.start
    session.set("user", "alice")
    abort "the session was not stored" unless session.save
    session.get_session_id
  end
  puts JSON.generate(ids)
  exit
end

ids = ARGV[1].split(",")
resume = lambda do |session_id|
  session = Tina4::Session.new({})
  session.start(session_id)
  session if session.get("user") == "alice"
end

if mode == "read"
  puts JSON.generate(ids.select { |session_id| resume.call(session_id) })
  exit
end

slot = ARGV[2].to_f
wait_until = ->(moment) { sleep([moment - Time.now.to_f, 0].max) }
resume.call("0" * 32) # load everything before the clock starts
puts "READY"
start = $stdin.gets.to_f
saves = 0
ids.each_with_index do |session_id, index|
  begins = start + (index * slot)
  if mode == "logout"
    wait_until.call(begins + (slot / 2))
    resume.call(session_id)&.destroy
    next
  end
  wait_until.call(begins)
  while Time.now.to_f < begins + slot
    session = resume.call(session_id)
    break unless session

    saves += 1
    session.set("saves", saves)
    session.save
  end
end
puts JSON.generate(saves)
