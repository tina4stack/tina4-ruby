# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"

# The process-wide bookkeeping. setup is called with trap_signals: false: an
# INT/TERM trap installed in the rspec process would turn a Ctrl+C into a real
# shutdown of this process's coordinator. The contract itself (budget, states,
# hooks, real signals) is spec/shutdown_contract_spec.rb.
RSpec.describe Tina4::Shutdown do
  describe ".setup" do
    it "initializes without error" do
      expect { Tina4::Shutdown.setup(trap_signals: false) }.not_to raise_error
    end

    it "starts in non-shutting-down state" do
      Tina4::Shutdown.setup(trap_signals: false)
      expect(Tina4::Shutdown.shutting_down?).to be false
    end
  end

  describe ".track_request" do
    before { Tina4::Shutdown.setup(trap_signals: false) }

    it "tracks in-flight requests" do
      Tina4::Shutdown.track_request do
        expect(Tina4::Shutdown.in_flight_count).to eq(1)
      end
      expect(Tina4::Shutdown.in_flight_count).to eq(0)
    end

    it "decrements count even if block raises" do
      begin
        Tina4::Shutdown.track_request { raise "test error" }
      rescue RuntimeError
        # expected
      end
      expect(Tina4::Shutdown.in_flight_count).to eq(0)
    end
  end

  describe ".shutting_down?" do
    it "returns false by default" do
      Tina4::Shutdown.setup(trap_signals: false)
      expect(Tina4::Shutdown.shutting_down?).to be false
    end
  end
end
