# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A line break in a mail field never leaves its header
# (mail_line_break_contract.json). Every send goes through the real Messenger to a
# real local SMTP listener that records each byte it is sent.

require "spec_helper"
require "json"
require "socket"

RSpec.describe "Mail line-break contract" do
  fixture = JSON.parse(File.read(File.join(__dir__, "fixtures", "mail_line_break_contract.json"), encoding: "UTF-8"))

  before do
    @saved = %w[TINA4_DEBUG TINA4_MAIL_REDIRECT_TO TINA4_MAIL_HOST].to_h { |k| [k, ENV.delete(k)] }
    @received = +""
    @server = TCPServer.new("127.0.0.1", 0)
    @acceptor = Thread.new do
      loop { Thread.new(@server.accept) { |client| serve(client) } }
    rescue IOError, SystemCallError
      nil
    end
  end

  after do
    @server.close
    @acceptor.kill
    @saved.each { |k, v| ENV[k] = v }
  end

  def serve(client)
    in_data = false
    client.write("220 ready\r\n")
    while (line = client.gets)
      @received << line
      if in_data
        next unless line == ".\r\n"

        in_data = false
        client.write("250 queued\r\n")
      elsif line.upcase.start_with?("DATA")
        in_data = true
        client.write("354 go\r\n")
      elsif line.upcase.start_with?("QUIT")
        client.write("221 bye\r\n")
        break
      else
        client.write("250 ok\r\n")
      end
    end
  rescue IOError, SystemCallError
    nil
  ensure
    client.close
  end

  def deliver(field = nil, value = nil, attachments: [])
    mailer = { from_address: "a@b.test", from_name: "Shop" }
    message = { to: "v@x.test", subject: "Hello", body: "the body", attachments: attachments }
    case field
    when "from_address", "from_name" then mailer[field.to_sym] = value
    when "header_value" then message[:headers] = { "X-Note" => value }
    when "header_name" then message[:headers] = { value => "one" }
    when String then message[field.to_sym] = value
    end
    Tina4::Messenger.new(host: "127.0.0.1", port: @server.addr[1], encryption: "none", **mailer).send(**message)
  end

  it "a line break in any field refuses the send before connecting" do
    fixture["refused"].each do |kase|
      fixture["breaks"].each do |line_break|
        answer = deliver(kase["field"], "#{kase["value"]}#{line_break}X-Injected: 1")
        where = "#{kase["field"]} #{line_break.inspect} #{answer}"
        expect(answer[:success]).to be(false), where
        expect(answer[:message]).to include(kase["refusal"]), where
        expect(answer[:message]).to include("line break"), where
      end
    end
    expect(@received).to eq("")
  end

  it "an attachment name with a line break is refused" do
    answer = deliver(attachments: [{ filename: "a.txt\r\nX-Injected: 1", content: "x", mime_type: "text/plain" }])
    expect(answer[:success]).to be(false)
    expect(answer[:message]).to include("an attachment file name or type")
    expect(@received).to eq("")
  end

  it "a folded header value and plain values still send" do
    fixture["accepted"].each do |kase|
      answer = deliver("header_value", kase["header_value"])
      expect(answer[:success]).to be(true), answer.to_s
      expect(@received.split("\r\n")).to include(*kase["wire"])
    end
  end
end
