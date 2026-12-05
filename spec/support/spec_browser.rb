# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# One browser: a cookie jar in front of the real Tina4::TestClient.
#
# Every request goes through the real front controller (RackApp#call), so a
# session exists only because a route stored something in it and the pipeline
# answered with a Set-Cookie; the jar sends that cookie back on the next
# request, exactly as a browser does. Specs use it instead of building a
# Tina4::Session by hand or injecting one into a Request.
class SpecBrowser
  attr_reader :cookies

  def initialize(client = Tina4::TestClient.new)
    @client = client
    @cookies = {}
  end

  def get(path, headers: {})
    keep(@client.get(path, headers: with_cookies(headers)))
  end

  def post(path, json: nil, body: nil, headers: {})
    keep(@client.post(path, json: json, body: body, headers: with_cookies(headers)))
  end

  def put(path, json: nil, body: nil, headers: {})
    keep(@client.put(path, json: json, body: body, headers: with_cookies(headers)))
  end

  def patch(path, json: nil, body: nil, headers: {})
    keep(@client.patch(path, json: json, body: body, headers: with_cookies(headers)))
  end

  def delete(path, headers: {})
    keep(@client.delete(path, headers: with_cookies(headers)))
  end

  # The id of the session this browser holds, read from its own cookie.
  def session_id
    @cookies[Tina4::Session.cookie_name]
  end

  private

  def with_cookies(headers)
    return headers if @cookies.empty?

    headers.merge("Cookie" => @cookies.map { |name, value| "#{name}=#{value}" }.join("; "))
  end

  def keep(response)
    response.get_all("set-cookie").each do |line|
      name, rest = line.split("=", 2)
      value = rest.to_s.split(";", 2).first.to_s
      if value.empty? || line =~ /max-age=0\b/i
        @cookies.delete(name)
      else
        @cookies[name] = value
      end
    end
    response
  end
end
