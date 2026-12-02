# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "schema_split"
require_relative "../sqlite3_gem"
require_relative "../sqlite_path_resolver"
require_relative "../row_symbolizer"

module Tina4
  module Drivers
    class SqliteDriver
      # Shared SQLite path resolution — one home for both SQLite resolvers.
      extend Tina4::SqlitePathResolver

      include Tina4::DatabaseAdapter
      include Tina4::RowSymbolizer
      include SchemaSplit
      attr_reader :connection

      # Process-wide write lock — parity with Python's SQLiteAdapter._write_lock.
      #
      # DB-contract B (v3.13.37): get_next_id's atomic sequence-table increment
      # serialises the ENTIRE ensure-table + seed + increment op under this lock
      # so concurrent callers can never read the same counter and return a
      # duplicate id. Class-level (one per process) so every Database instance /
      # pooled connection contends on the same lock for the same SQLite file.
      @write_lock = Mutex.new
      class << self
        attr_reader :write_lock
      end

      # NOT bounded by TINA4_DATABASE_CONNECT_TIMEOUT, deliberately: this connect
      # opens a LOCAL FILE. There is no network peer, so there is no host and no
      # port for the contract's error message to name, and no handshake that can
      # hang. Every other driver's bound lives in its own connect; this is the
      # one that has nothing to bind.
      def connect(connection_string, username: nil, password: nil)
        Tina4.require_sqlite3!
        db_path = self.class.resolve_path(connection_string)

        @connection = SQLite3::Database.new(db_path)
        @connection.results_as_hash = true
        # Wait up to 5 s for another process's write lock instead of failing at
        # once with SQLite3::BusyException. The sqlite3 gem's default is NO wait,
        # so two processes writing the same file collided on the first overlap:
        # MEASURED on the lab, five of six processes racing a first session write
        # died with "database is locked". 5000 ms matches PHP's busyTimeout(5000)
        # and Python's sqlite3 default. Set BEFORE the WAL pragma so that write
        # waits too.
        #
        # busy_handler_timeout (sqlite3 >= 2.0) waits WITHOUT holding the GVL.
        # busy_timeout waits inside SQLite holding it, so in a threaded server
        # the thread that holds the write lock could not run to release it.
        if @connection.respond_to?(:busy_handler_timeout=)
          @connection.busy_handler_timeout = 5000
        else
          @connection.busy_timeout = 5000
        end
        @connection.execute("PRAGMA journal_mode=WAL")
        @connection.execute("PRAGMA foreign_keys=ON")
      end

      def close
        @connection&.close
      end

      def execute_query(sql, params = [])
        results = @connection.execute(sql, coerce_params(params))
        symbolize_rows(results)
      end

      def execute(sql, params = [])
        @connection.execute(sql, coerce_params(params))
      end

      # Coerce Ruby values to types the sqlite3 gem can bind. The gem RAISES
      # ("can't prepare TrueClass") on a raw boolean, so map true/false to 1/0 —
      # SQLite stores booleans as INTEGER 0/1. Time/DateTime serialise to ISO-8601
      # so a datetime field round-trips. Parity with the Python/PHP/Node adapters,
      # which coerce booleans at the same bind boundary.
      def coerce_params(params)
        return params unless params.is_a?(Array)

        params.map do |value|
          case value
          when true then 1
          when false then 0
          when Time, DateTime then value.respond_to?(:iso8601) ? value.iso8601 : value.to_s
          else value
          end
        end
      end

      def last_insert_id
        @connection.last_insert_row_id
      end

      # Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
      # Feeds Database#insert/update/delete's DatabaseResult.affected_rows (parity
      # with the Python master + PHP, which surface affectedRows on writes).
      def affected_rows
        @connection.changes
      end

      def placeholder
        "?"
      end

      def placeholders(count)
        (["?"] * count).join(", ")
      end

      # The clause goes on a NEW LINE. Appended inline it lands INSIDE a trailing
      # `-- comment` and is silently swallowed by the engine — MEASURED:
      # "SELECT * FROM t ORDER BY id -- LIMIT 5" returned all 150 rows with the
      # 100-row cap in force. That is a bug at the APPEND SITE, independent of
      # the detector (Database.has_trailing_limit?), and it needs its own test.
      def apply_limit(sql, limit, offset = 0)
        "#{sql}\nLIMIT #{limit} OFFSET #{offset}"
      end

      def begin_transaction
        @connection.execute("BEGIN TRANSACTION")
      end

      # Committing/rolling back when no transaction is open is a harmless no-op,
      # NOT a failure — SQLite raises "cannot commit - no transaction is active"
      # in that case. Swallow ONLY that specific condition so a stray commit
      # (e.g. after an autocommit standalone write) doesn't poison the
      # Database-level @last_error. A genuine commit/rollback failure (disk I/O,
      # constraint deferral, locked DB) still propagates so Database#commit can
      # FAIL LOUD per the DB-contract.
      def commit
        @connection.execute("COMMIT")
      rescue SQLite3::SQLException => e
        raise unless e.message.to_s.downcase.include?("no transaction is active")
      end

      def rollback
        @connection.execute("ROLLBACK")
      rescue SQLite3::SQLException => e
        raise unless e.message.to_s.downcase.include?("no transaction is active")
      end

      # v3.13.14 (#48): a SQLite "schema" is an ATTACH alias ("extra.widget").
      # Query that database's own sqlite_master when the prefix is a plain
      # identifier; otherwise treat the whole string as a bare table name.
      def table_exists?(name)
        schema, tbl = split_schema(name)
        master = schema && identifier?(schema) ? "#{schema}.sqlite_master" : "sqlite_master"
        rows = execute_query("SELECT 1 FROM #{master} WHERE type='table' AND name=?", [tbl])
        !rows.empty?
      end

      def tables
        rows = execute_query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        rows.map { |r| r[:name] }
      end

      def columns(table_name)
        # v3.13.14 (#48): PRAGMA accepts an attached-schema prefix.
        schema, tbl = split_schema(table_name)
        pragma = schema && identifier?(schema) && identifier?(tbl) ? "#{schema}.table_info(#{tbl})" : "table_info(#{table_name})"
        rows = execute_query("PRAGMA #{pragma}")
        rows.map do |r|
          pk = r[:pk].to_i
          {
            name: r[:name],
            type: r[:type],
            nullable: r[:notnull] == 0,
            default: r[:dflt_value],
            # PRAGMA table_info reports `pk` as the 1-BASED POSITION within the
            # primary key, not a boolean: a composite key gives pk=1, pk=2, ...
            # Testing `== 1` reported only the first column of a composite key.
            primary_key: pk.positive?,
            # ADR-0044 amendment (Feature 5 Decision 7): null for a non-key
            # column; for a composite key this IS the declared PRIMARY KEY
            # (...) order, not table-column order.
            primary_key_position: pk.positive? ? pk : nil
          }
        end
      end

      # ADR-0044 required adapter capability.
      def get_database_type
        "sqlite"
      end

      private

      # A safe-to-interpolate SQL identifier (no quoting/escaping needed).
      def identifier?(str)
        str.to_s.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
      end
    end
  end
end
