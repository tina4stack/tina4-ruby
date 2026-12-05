# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Stored password hashes: the iteration count, the same rule in all four
# frameworks (real PBKDF2, no doubles):
#
#   * The count is plain ASCII digits and a whole number from 1 to
#     Tina4::Auth::MAX_PASSWORD_ITERATIONS (5,000,000). Anything else - a sign,
#     a blank, an underscore, other scripts' digits, trailing text, a count
#     above the ceiling - is refused before any hashing work, so a stored value
#     can never make one check run for minutes.
#   * hash_password refuses to write a count outside the same range.
#
# The spelling list is the shared one: the Python, PHP and Node suites carry
# the same values.
require "spec_helper"
require "openssl"

RSpec.describe "Password hash iteration limits" do
  password = "secret123"
  salt = "abcd"
  ceiling = 5_000_000

  # A stored hash whose count field reads count_text and whose digest is the
  # real PBKDF2 of the password at `iterations` (OpenSSL directly, not the code
  # under test).
  stored = lambda do |count_text, iterations|
    digest = OpenSSL::KDF.pbkdf2_hmac(password, salt: salt, iterations: iterations, length: 32, hash: "sha256").unpack1("H*")
    "pbkdf2_sha256$#{count_text}$#{salt}$#{digest}"
  end

  it "has a ceiling of five million" do
    expect(Tina4::Auth::MAX_PASSWORD_ITERATIONS).to eq(ceiling)
  end

  ["+1000", " 1000", "1000 ", "1000\n", "1_000",
   "１０００", "١٠٠٠",
   "1000abc", "0x3e8", "1e3", "0", "-5", "abc", "",
   "2147483647", "99999999999999999999"].each do |spelling|
    it "refuses an iteration count of #{spelling.inspect}" do
      expect(Tina4::Auth.check_password(password, stored.call(spelling, 1000))).to be(false)
    end
  end

  %w[1000 01000].each do |spelling|
    it "still verifies a plain digit count of #{spelling.inspect}" do
      expect(Tina4::Auth.check_password(password, stored.call(spelling, 1000))).to be(true)
    end
  end

  it "still verifies a count at the ceiling" do
    expect(Tina4::Auth.check_password(password, stored.call(ceiling.to_s, ceiling))).to be(true)
  end

  it "refuses a count above the ceiling even with the right digest" do
    expect(Tina4::Auth.check_password(password, stored.call((ceiling + 1).to_s, ceiling + 1))).to be(false)
  end

  [0, -1, ceiling + 1].each do |iterations|
    it "refuses to hash with an iteration count of #{iterations}" do
      expect { Tina4::Auth.hash_password(password, salt, iterations) }
        .to raise_error(ArgumentError, "iterations must be a whole number from 1 to 5000000")
    end
  end

  it "still writes the default count" do
    hashed = Tina4::Auth.hash_password(password)
    expect(hashed.split("$")[1]).to eq("260000")
    expect(Tina4::Auth.check_password(password, hashed)).to be(true)
  end
end
