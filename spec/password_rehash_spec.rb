# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Tina4::Auth.needs_rehash: after check_password accepts a password, a stored
# hash that is not in the current pbkdf2_sha256$iterations$salt$hash form, or
# that uses fewer iterations than new hashes, is replaced with hash_password.
# Real PBKDF2, no test doubles. Case names match tina4-python, tina4-php and
# tina4-nodejs.
require "spec_helper"

RSpec.describe "Password rehash" do
  it "a new hash uses the dollar form" do
    hashed = Tina4::Auth.hash_password("secret12")
    expect(hashed).to start_with("pbkdf2_sha256$260000$")
    expect(hashed).not_to include(":")
  end

  it "a current hash needs no rehash" do
    expect(Tina4::Auth.needs_rehash(Tina4::Auth.hash_password("secret12"))).to be(false)
  end

  it "a hash with fewer iterations needs a rehash" do
    weaker = Tina4::Auth.hash_password("secret12", nil, 1000)
    expect(Tina4::Auth.check_password("secret12", weaker)).to be(true)
    expect(Tina4::Auth.needs_rehash(weaker)).to be(true)
    expect(Tina4::Auth.needs_rehash(weaker, 1000)).to be(false)
  end

  it "a hash that is not in the current form needs a rehash" do
    current = Tina4::Auth.hash_password("secret12")
    [current.tr("$", ":"), "", "plain-text", "md5$1$a$b",
     "pbkdf2_sha256$x$salt$hash", "pbkdf2_sha256$260000$$hash"].each do |stored|
      expect(Tina4::Auth.needs_rehash(stored)).to be(true), stored
    end
  end
end
