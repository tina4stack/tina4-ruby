# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Token time claims beyond the integer range, the same cases in all four
# frameworks: the number is compared as it is. A far-future nbf keeps the token
# not-yet-valid, a far-future exp keeps it valid, and a claim that is not a
# finite number is refused (401). An infinite claim used to raise
# FloatDomainError and the gate answered 500. Real HMAC tokens signed with the
# application secret, through the real Rack dispatch.
require "spec_helper"
require "base64"
require "openssl"
require "tmpdir"

RSpec.describe "Token time claims beyond the integer range" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_claims") }
  let(:no_keys_dir) { Dir.mktmpdir("tina4_claims_no_rsa") }
  let(:client) { Tina4::TestClient.new(Tina4::RackApp.new(root_dir: tmp_dir)) }

  before(:each) do
    # These tokens are HS256. Point Auth at an empty keys dir so use_hmac? is
    # true whatever an earlier spec left behind (an RSA key pair there made
    # every token here fail, at some random orders only).
    @previous_keys_dir = Tina4::Auth.instance_variable_get(:@keys_dir)
    Tina4::Auth.instance_variable_set(:@keys_dir, no_keys_dir)
    Tina4::Router.clear!
    Tina4::Router.get("/claims/secure") { |_req, res| res.json({ ok: true }) }.secure
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Auth.instance_variable_set(:@keys_dir, @previous_keys_dir)
    FileUtils.rm_rf(tmp_dir)
    FileUtils.rm_rf(no_keys_dir)
  end

  def sign(payload)
    b64 = ->(s) { Base64.urlsafe_encode64(s, padding: false) }
    head = "#{b64.call('{"alg":"HS256","typ":"JWT"}')}.#{b64.call(payload)}"
    "#{head}.#{b64.call(OpenSSL::HMAC.digest('SHA256', ENV['TINA4_SECRET'], head))}"
  end

  {
    "nbf just past the integer range" => ['{"sub":"u","exp":%<later>d,"nbf":9300000000000000000}', false],
    "nbf 1e20" => ['{"sub":"u","exp":%<later>d,"nbf":1e20}', false],
    "nbf infinite" => ['{"sub":"u","exp":%<later>d,"nbf":1e400}', false],
    "exp just past the integer range" => ['{"sub":"u","exp":9300000000000000000}', true],
    "exp 1e20" => ['{"sub":"u","exp":1e20}', true],
    "exp a 20 digit integer" => ['{"sub":"u","exp":99999999999999999999}', true],
    "exp infinite" => ['{"sub":"u","exp":1e400}', false],
    "exp negative infinite" => ['{"sub":"u","exp":-1e400}', false],
  }.each do |name, (template, accepted)|
    it "compares a time claim beyond the integer range as it is: #{name}" do
      token = sign(format(template, later: Time.now.to_i + 600))
      expect(!Tina4::Auth.valid_token(token).nil?).to be(accepted)
      status = client.get("/claims/secure", headers: { "Authorization" => "Bearer #{token}" }).status
      expect(status).to eq(accepted ? 200 : 401)
    end
  end
end
