# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# AC-1 of shapes (feature 143, ADR-0124, case SHP-01): an app that declares no
# shape answers byte for byte as it did before shapes existed.
#
# spec/fixtures/shapes_no_shape_recording.json was recorded by THIS file on the
# release before shapes (v3 at 2ed702f, 3.13.173), by running it there with
# TINA4_SHAPES_RECORD set to the recording's path. Here it replays the same
# requests from shapes_contract.json against the same app on the built-in
# server and compares the status, every header line in order and the body
# bytes. Only the values that change per request are blanked: the Date header
# and the Content-Security-Policy nonce. Each request sends a fixed
# X-Request-ID, which the framework honours, so the request id is compared too.
#
# Nothing here touches Tina4::Shape, so the same file runs on the release
# before shapes. A real child server and a real socket; nothing mocked.

require "spec_helper"
require_relative "support/shapes_wire"

RSpec.describe "Shapes AC-1: an app that declares no shape", :slow do
  fixtures = File.join(__dir__, "fixtures")
  contract = JSON.parse(File.read(File.join(fixtures, "shapes_contract.json"), encoding: "UTF-8"))
  case_spec = contract["invariants"].flat_map { |inv| inv["cases"] }.find { |c| c["id"] == "SHP-01" }
  recording_path = File.join(fixtures, "shapes_no_shape_recording.json")
  volatile = %w[date].freeze
  request_id = "shapes-ac1"
  nonce = /'nonce-[^']+'/

  routes = <<~RUBY
    Tina4.get("/plain/hello") { |_request, response| response.json({ hello: "world" }) }
    Tina4::Router.post("/plain/echo") { |request, response| response.json({ body: request.body }) }.no_auth
  RUBY

  before(:all) do
    @server = ShapesWire.boot(routes, ready_path: "/plain/hello", prefix: "shapes-rb-ac1",
                                      env: { "TINA4_SWAGGER_ENABLED" => "true",
                                             "TINA4_SWAGGER_SERVERS" => "http://127.0.0.1" })
  end

  after(:all) { @server&.destroy! }

  def answer_for(spec, request_id, volatile, nonce)
    path = spec["path"].start_with?("the app's OpenAPI") ? "/swagger/openapi.json" : spec["path"]
    answer = ShapesWire.send_request(@server.port, spec["method"], path, spec,
                                     headers: { "X-Request-ID" => request_id })
    body = answer[:body].dup.force_encoding(Encoding::UTF_8)
    raise "a body that is not UTF-8 for #{spec.inspect}" unless body.valid_encoding?

    {
      "request" => spec,
      "status" => answer[:status],
      "headers" => answer[:headers].reject { |name, _| volatile.include?(name) }
                                   .map { |name, value| [name, value.gsub(nonce, "'nonce-*'")] },
      "body" => body
    }
  end

  it "answers every recorded request byte for byte as the release before shapes did" do
    answers = case_spec["then"]["recorded_requests"].map { |spec| answer_for(spec, request_id, volatile, nonce) }

    if (target = ENV["TINA4_SHAPES_RECORD"]) && !target.empty?
      # Run on the release before shapes to make the recording, never in CI.
      File.binwrite(target, "#{JSON.pretty_generate({ "builtin" => answers }, ascii_only: true)}\n")
    end

    recorded = JSON.parse(File.read(recording_path, encoding: "UTF-8"))["builtin"]
    expect(answers.length).to eq(recorded.length)
    answers.zip(recorded).each do |now, before|
      expect(now).to eq(before), "#{now['request'].inspect} answered differently:\n" \
                                 "now:    #{now.inspect[0, 2000]}\nbefore: #{before.inspect[0, 2000]}"
    end
  end
end
