# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# How MysqlDriver connects to MySQL 8: the Python master's transport.
#
#   - a server that offers TLS gets a TLS connection (mysql-connector's default;
#     the certificate is not checked);
#   - a server without TLS still connects, in plaintext;
#   - a caching_sha2_password login without TLS is refused. The server's RSA key
#     is never fetched over plaintext, where anyone on the path could swap it.
#
# The mysql2 gem leaves this to the client library it is built against.
# libmysqlclient (what CI and most Linux builds link) does all three by default:
# SSL mode PREFERRED, and no server public key request unless asked. This spec
# pins that, so a change of library or of the driver's options cannot quietly
# change it.
#
# NO MOCKS: real MySQL servers. TINA4_TEST_MYSQL_* is the normal MySQL 8 (it has
# TLS). TINA4_TEST_MYSQL_NOTLS_URL and TINA4_TEST_MYSQL_NOTLS_SHA2_URL point at a
# second MySQL 8 started without TLS: the first account uses
# mysql_native_password, the second caching_sha2_password and must never have
# logged in (a completed full login is cached until FLUSH PRIVILEGES or a
# restart, and later logins then skip the RSA step). Parity with
# tina4-python/tests/test_mysql_transport.py.
#
# Mutations that must turn it RED: ssl_mode: :disabled in MysqlDriver#connect
# (the TLS example), and get_server_public_key: true (the caching_sha2 example).
# The refusal can also be proven by breaking its precondition: log the
# caching_sha2_password account in once over the server's socket, which caches
# it, and the plaintext login then succeeds.

require "spec_helper"

RSpec.describe "MySQL transport" do
  MTS_HOST = ENV.fetch("TINA4_TEST_MYSQL_HOST", "127.0.0.1")
  MTS_PORT = ENV.fetch("TINA4_TEST_MYSQL_PORT", "3306")
  MTS_USER = ENV.fetch("TINA4_TEST_MYSQL_USERNAME", "tina4")
  MTS_PASS = ENV.fetch("TINA4_TEST_MYSQL_PASSWORD", "tina4")
  MTS_DB = ENV.fetch("TINA4_TEST_MYSQL_DB", "tina4_test")
  MTS_CIPHER_SQL = "SELECT VARIABLE_VALUE AS v FROM performance_schema.session_status " \
                   "WHERE VARIABLE_NAME = 'Ssl_cipher'"

  def url_from(name, needs)
    url = ENV.fetch(name, "").strip
    skip "[needs:#{needs}] #{name} is not configured" if url.empty?
    url
  end

  def cipher(url, username: nil, password: nil)
    db = Tina4::Database.new(url, username: username, password: password)
    begin
      (db.fetch_one(MTS_CIPHER_SQL) || {})[:v].to_s
    ensure
      db.close
    end
  end

  it "gives a server that offers TLS a TLS connection" do
    url_from("TINA4_TEST_MYSQL_URL", "mysql")
    expect(cipher("mysql://#{MTS_HOST}:#{MTS_PORT}/#{MTS_DB}", username: MTS_USER, password: MTS_PASS)).not_to eq("")
  end

  it "still connects to a server without TLS, in plaintext" do
    expect(cipher(url_from("TINA4_TEST_MYSQL_NOTLS_URL", "mysql-notls"))).to eq("")
  end

  it "refuses a caching_sha2_password login without TLS rather than fetch the RSA key in plaintext" do
    url = url_from("TINA4_TEST_MYSQL_NOTLS_SHA2_URL", "mysql-notls")
    error = nil
    begin
      db = Tina4::Database.new(url)
      begin
        db.fetch_one("SELECT 1 AS one")
      ensure
        db.close
      end
    rescue StandardError => e
      error = e
    end
    expect(error).not_to be_nil, "connected: the RSA key was fetched in plaintext"
    expect(error.message).to match(/secure connection|Access denied|public key|restricted_auth/i)
  end
end
