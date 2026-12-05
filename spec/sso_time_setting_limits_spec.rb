# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# TINA4_SSO_CLOCK_SKEW and TINA4_SSO_JWKS_MAX_AGE, the same rule in all four
# frameworks: plain ASCII digits (surrounding blanks allowed), at most 300 and
# 86400 seconds. Anything else fails configuration with an error naming the
# variable. A huge leeway used to be accepted and switched the ID token's expiry
# check off. Configuration only: nothing here contacts a provider.
require "spec_helper"

RSpec.describe "SSO time setting limits" do
  base = { issuer: "http://127.0.0.1:9", client_id: "app", client_secret: "s",
           redirect_uri: "http://127.0.0.1:7148/auth/callback" }
  settings = { "TINA4_SSO_CLOCK_SKEW" => [:clock_skew, 300], "TINA4_SSO_JWKS_MAX_AGE" => [:jwks_max_age, 86_400] }

  around(:each) do |example|
    saved = settings.keys.to_h { |name| [name, ENV.delete(name)] }
    example.run
  ensure
    saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  it "has ceilings of 300 and 86400" do
    expect([Tina4::Sso::MAX_CLOCK_SKEW, Tina4::Sso::MAX_JWKS_MAX_AGE]).to eq([300, 86_400])
  end

  settings.each do |name, (option, ceiling)|
    [(ceiling + 1).to_s, "99999999999999999999", "-1", "+60", "6_0", "60s", "1e3",
     "６０", "٦٠", "", " 60", "60 ", " 45 "].each do |value|
      it "fails configuration for #{name}=#{value.inspect}" do
        ENV[name] = value
        expect { Tina4::Sso.new(base) }.to raise_error(Tina4::SsoError, /#{name}/)
        ENV.delete(name)
        expect { Tina4::Sso.new(base.merge(option => value)) }.to raise_error(Tina4::SsoError, /#{name}/)
      end
    end

    it "fails configuration for an argument above the ceiling of #{name}" do
      expect { Tina4::Sso.new(base.merge(option => ceiling + 1)) }.to raise_error(Tina4::SsoError, /#{name}/)
    end

    it "accepts plain digits within the ceiling of #{name}" do
      { "0" => 0, "45" => 45, ceiling.to_s => ceiling }.each do |text, expected|
        ENV[name] = text
        expect(Tina4::Sso.new(base).instance_variable_get(:"@#{option}")).to eq(expected)
        ENV.delete(name)
        expect(Tina4::Sso.new(base.merge(option => expected)).instance_variable_get(:"@#{option}")).to eq(expected)
      end
    end
  end

  it "keeps the defaults" do
    sso = Tina4::Sso.new(base)
    expect([sso.clock_skew, sso.jwks_max_age]).to eq([60, 3600])
  end
end
