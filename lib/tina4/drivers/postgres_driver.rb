# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "schema_split"

module Tina4
  module Drivers
    class PostgresDriver
      # Postgres, MySQL, MSSQL and ODBC all REQUIRE a name for a derived
      # table, so the COUNT probe in Database#count_probe wraps as
      # `FROM (sql) AS _count_query`. SQLite and Firebird do not define
      # this and get no alias - Firebird rejects `AS` in that position.
      def count_subquery_alias
        "_count_query"
      end

      include Tina4::DatabaseAdapter
      include SchemaSplit
      attr_reader :connection

      # The URL handed to libpq, with the separately-passed credentials in its
      # userinfo. They are percent-encoded: URI#password= REFUSES "/", "@", "%"
      # and a space (URI::InvalidComponentError), so such a password could never
      # connect - even spelled percent-encoded in the URL, because Tina4 decodes
      # it and passes the decoded value here. libpq decodes the userinfo.
      def self.connection_url(connection_string, username, password)
        return connection_string unless username || password

        uri = URI.parse(connection_string)
        uri.user = Tina4::DatabaseUrl.encode_credential(username) if username
        uri.password = Tina4::DatabaseUrl.encode_credential(password) if password
        uri.to_s
      end

      def connect(connection_string, username: nil, password: nil)
        @connect_args = [connection_string, username, password]
        # ADR-0113: the URL's query reaches libpq as connection keywords (libpq
        # refuses an unknown one itself); Tina4 refuses a repeated key and the
        # endpoint/credential keywords, which belong in the URL itself.
        Tina4::DatabaseUrl.postgres_options!(connection_string)
        begin
          require "pg"
        rescue LoadError
          raise LoadError,
                "The 'pg' gem is required for PostgreSQL connections. Install one of:\n" \
                "    bundle add pg     # if your project uses Bundler\n" \
                "    gem install pg    # bare driver"
        end
        url = self.class.connection_url(connection_string, username, password)
        # libpq's OWN connect_timeout, in whole seconds. MEASURED: it bounds the
        # entire connect INCLUDING the startup handshake - 3.01s against a
        # TCPServer that accepts and never replies, where the same connect with
        # no bound sat past 20s and needed SIGKILL. An operator who spelled
        # connect_timeout in the URL themselves keeps their value.
        seconds = Tina4::DatabaseAdapter.connect_timeout_whole_seconds
        seconds = nil if url.include?("connect_timeout=")
        # Host/port for the timeout message only. A libpq keyword/value conninfo
        # string is not a URL and simply yields nil here, which is fine.
        target = begin
          URI.parse(url)
        rescue URI::Error
          nil
        end
        Tina4::DatabaseAdapter.bounding_connect(target&.host, target&.port || 5432) do
          @connection = seconds ? PG.connect(url, connect_timeout: seconds) : PG.connect(url)
        end
        apply_result_type_map(@connection)
        @connection
      end

      def close
        @connection&.close
      end

      # The ADR-0046 readiness probe, bounded by the driver itself: the
      # statement goes out with libpq's non-blocking send_query and the answer
      # is waited for on the socket only until +deadline+. A link that died is
      # reopened first, and that connect is capped at the same deadline
      # (DatabaseAdapter.connect_timeout_seconds). At the deadline the
      # connection is abandoned - closed and forgotten, so the next statement
      # reconnects - rather than left mid-query, where it would block forever
      # against a blackholed server and be handed to the next borrower busy.
      def readiness_probe(deadline = nil)
        reconnect if connection_dead?
        conn = @connection
        conn.send_query(READINESS_SQL)
        await_readiness_answer(conn, deadline)
        while (result = conn.get_result)
          result.check
        end
        true
      rescue Exception # rubocop:disable Lint/RescueException -- abandon the link, then re-raise
        abandon_connection
        raise
      end

      # A forked child must never speak on the parent's session (ADR-0074):
      # point this copy of the socket at /dev/null, so freeing the connection
      # sends its terminate message nowhere.
      def leave_after_fork!
        @connection&.socket_io&.reopen(IO::NULL)
      end

      # ── Reconnect after a dropped link (parity with the Python master #236/#242; #244) ──
      # The pg gem does not reconnect itself: once the server drops the link
      # (failover, idle reap, pg_terminate_backend) every exec raises until it is
      # rebuilt. exec_with_reconnect heals a dead link BEFORE running, and on a
      # connection error (not a real SQL error) reconnects and retries once when
      # no explicit transaction owns the link. A reconnect that itself fails
      # leaves @connection nil, so the NEXT statement rebuilds and recovers once
      # a reachable server returns.
      def connection_dead?
        @connection.nil? || @connection.status == PG::CONNECTION_BAD
      end

      # The owning Database's connect hooks (one shared Array), replayed on a
      # connection this driver re-opens after the server dropped it (ADR-0110).
      attr_writer :connect_hooks

      def reconnect
        begin
          @connection&.close
        rescue StandardError
          # already gone
        end
        @connection = nil
        @hooks_owed = true
        cs, user, pass = @connect_args
        connect(cs, username: user, password: pass)
        Tina4::Log.warning("PostgreSQL connection was closed by the server - reconnected.")
        replay_connect_hooks
      end

      # Run the connect hooks on a connection a reconnect just opened, before
      # any statement runs on it: session state (SET, set_config) does not
      # survive a reconnect otherwise (ADR-0110, tina4-python#337). A hook that
      # fails closes the new connection again, so the next statement reconnects
      # and replays them afresh instead of running on a session without its
      # state.
      def replay_connect_hooks
        return unless @hooks_owed

        begin
          (@connect_hooks || []).each { |hook| hook.call(self) }
        rescue StandardError
          begin
            @connection&.close
          rescue StandardError
            nil
          end
          @connection = nil
          raise
        end
        @hooks_owed = false
      end

      # The SERVER's transaction status from the last ReadyForQuery - a local
      # read, no round trip. A transaction opened with raw SQL ("BEGIN")
      # leaves @in_transaction false but is not idle here.
      # Wait for the probe's answer until +deadline+ (monotonic), or raise.
      def await_readiness_answer(conn, deadline)
        loop do
          conn.consume_input
          return unless conn.is_busy

          left = deadline && (deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC))
          if left && (left <= 0 || conn.socket_io.wait_readable(left).nil?)
            raise Tina4::DatabaseConnectionError, "PostgreSQL did not answer the readiness probe in time"
          end
        end
      end

      def abandon_connection
        @connection&.close
      rescue StandardError
        nil
      ensure
        @connection = nil
      end

      def connection_idle?
        !@connection.nil? && @connection.transaction_status == PG::PQTRANS_IDLE
      end

      def exec_with_reconnect
        reconnect if !@in_transaction && connection_dead?
        # Read before the statement: once the link is gone it is unknown.
        idle = connection_idle?
        begin
          yield
        rescue PG::Error => e
          # A real SQL error leaves the link OK; only a dropped link outside an
          # explicit transaction is reconnected and retried once.
          raise e if @in_transaction || !connection_dead?

          unless idle && Tina4::DatabaseAdapter.reconnect_retry?
            # Uncommitted work went down with the old link (a raw BEGIN), or
            # TINA4_DB_RECONNECT_RETRY=false: heal the link now, but the
            # caller sees the error - nothing is re-run on its own (ADR-0110).
            begin
              reconnect
            rescue StandardError
              # the next statement's pre-check retries the reconnect
            end
            raise e
          end

          reconnect
          yield
        end
      end

      def execute_query(sql, params = [])
        result = exec_with_reconnect { run_statement(sql, params) }
        track_affected(result)
        symbolize_result(result)
      end

      def execute(sql, params = [])
        # Issue #256: a bare INSERT run through execute() (not #insert, so no
        # RETURNING captured) must NOT let a previously-captured RETURNING id
        # leak into a later last_insert_id() — that would surface a stale id
        # (e.g. a UUID string from an earlier db.insert) for this new write.
        # Clear the cache so last_insert_id falls back to the lastval() probe,
        # which is the correct source for a sequence-backed bare INSERT.
        @last_returning_id = nil if sql.lstrip[0, 6].upcase == "INSERT"
        sql = translate_ddl(sql)
        result = exec_with_reconnect { run_statement(sql, params) }
        track_affected(result)
        result
      end

      # Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
      #
      # Feeds Database#update/delete's DatabaseResult.affected_rows. The driver
      # exposed NO such method, so write_affected fell through to its default of
      # 0 and an UPDATE that really changed a row reported affected_rows = 0 —
      # indistinguishable from "matched nothing". Parity with SQLite
      # (connection.changes), MySQL (stmt.affected_rows) and the Python master
      # (cursor.rowcount).
      def affected_rows
        @affected_rows.to_i
      end

      # Issue #256: surface the ACTUAL primary key value an INSERT wrote —
      # including a server-generated UUID — instead of guessing it from a
      # session sequence after the fact.
      #
      # Before this, Database#insert ran a bare INSERT and then probed
      # ``last_insert_id`` (``SELECT lastval()``). For a UUID PK
      # (``id uuid PRIMARY KEY DEFAULT gen_random_uuid()``) there is no
      # session sequence, so the probe returned nil — or, worse, a STALE
      # integer left over from an unrelated SERIAL table's nextval() earlier
      # in the same session (a silently WRONG id). The SERIAL integer path was
      # correct only by luck of lastval() pointing at the right sequence.
      #
      # Fix (mirrors the Python master's ``INSERT ... RETURNING *`` and the
      # Node adapter): append ``RETURNING *`` and read the generated ``id``
      # back from the returned row. The value is normalised so the SERIAL path
      # keeps returning an Integer while a UUID PK surfaces its real 36-char
      # string. No lastval() probe, so the issue-#38 transaction-abort can't
      # happen on this path at all.
      #
      # Returns { success: true, last_id: <id-or-nil> }. last_id is nil only
      # when the table truly has no ``id`` column.
      def insert(table, data)
        columns = data.keys.map(&:to_s)
        placeholders = placeholders(columns.length)
        sql = "INSERT INTO #{table} (#{columns.join(', ')}) VALUES (#{placeholders}) RETURNING *"
        result = execute_query(sql, data.values)
        row = result.is_a?(Array) ? result.first : nil
        id = normalize_returned_id(row)
        id = sequence_value_in(row) if id.nil? && row.is_a?(Hash)
        # Remember the real id so a follow-up #last_insert_id / db.get_last_id
        # surfaces THIS value (incl. a UUID string) instead of re-probing
        # lastval(), which has no sequence for a UUID PK and would return a
        # stale wrong integer from an unrelated table.
        @last_returning_id = id
        { success: true, last_id: id }
      end

      def last_insert_id
        # Issue #256: if the most recent write surfaced its real primary key
        # through ``RETURNING *`` (the #insert path), return that — it is the
        # actual id written (a UUID string stays a string, a SERIAL stays an
        # integer), not a guess. Only fall back to the lastval() probe below
        # when nothing has been captured yet (e.g. a bare
        # ``execute("INSERT ...")`` with no RETURNING).
        return @last_returning_id unless @last_returning_id.nil?

        # Issue #38: ``SELECT lastval()`` raises on tables with no sequence
        # (UUID, ULID, hash PKs etc.). The exception itself isn't fatal,
        # but the pg gem marks the whole transaction as aborted, so every
        # subsequent statement on this connection fails with
        # ``PG::InFailedSqlTransaction`` — far away from the real cause.
        #
        # Fix: wrap the probe in a SAVEPOINT. If ``lastval()`` raises, we
        # ROLLBACK TO SAVEPOINT and the outer transaction stays usable;
        # ``last_insert_id`` just returns ``nil`` (same as before for
        # tables without a sequence). On success we RELEASE SAVEPOINT.
        begin
          @connection.exec("SAVEPOINT _t4_lastval_probe")
        rescue PG::Error
          # No active transaction (autocommit/idle) — fall back to a plain
          # probe; psycopg2-style transaction abort can't happen here.
          begin
            result = @connection.exec("SELECT lastval()")
            return result.first["lastval"].to_i
          rescue PG::Error
            return nil
          end
        end

        begin
          result = @connection.exec("SELECT lastval()")
          @connection.exec("RELEASE SAVEPOINT _t4_lastval_probe")
          result.first["lastval"].to_i
        rescue PG::Error
          begin
            @connection.exec("ROLLBACK TO SAVEPOINT _t4_lastval_probe")
            @connection.exec("RELEASE SAVEPOINT _t4_lastval_probe")
          rescue PG::Error
            # If even the rollback fails, there's nothing we can do — the
            # connection is in a state we can't recover. Surface nil so
            # callers don't get a half-set last_id.
          end
          nil
        end
      end

      def placeholder
        "?"
      end

      def placeholders(count)
        (1..count).map { |i| "$#{i}" }.join(", ")
      end

      # NEW LINE, not a space — appended inline the clause lands inside a
      # trailing `-- comment` and the engine ignores it (see the note on
      # Drivers::SqliteDriver#apply_limit).
      def apply_limit(sql, limit, offset = 0)
        "#{sql}\nLIMIT #{limit} OFFSET #{offset}"
      end

      def begin_transaction
        @connection.exec("BEGIN")
        @in_transaction = true # only after BEGIN actually opened the transaction
      end

      def commit
        @connection.exec("COMMIT")
      ensure
        # The transaction is over whether COMMIT succeeded or the link died.
        # Clearing in `ensure` stops a COMMIT/ROLLBACK that raises on a dropped
        # link from leaving the flag set and wedging every later reconnect (#244).
        @in_transaction = false
      end

      def rollback
        @connection.exec("ROLLBACK")
      ensure
        @in_transaction = false
      end

      # v3.13.14 (#48): to_regclass resolves a (possibly schema-qualified)
      # relation name and search_path like a FROM clause; nil if absent.
      def table_exists?(name)
        rows = execute_query("SELECT to_regclass($1) AS oid", [name.to_s])
        !rows.empty? && !rows[0][:oid].nil?
      end

      # ADR-0044 required adapter capability.
      def get_database_type
        "postgres"
      end

      def tables
        # v3.13.14 (#48): list every user schema; public tables stay bare,
        # others are returned schema-qualified.
        sql = "SELECT schemaname, tablename FROM pg_tables " \
              "WHERE schemaname NOT IN ('pg_catalog', 'information_schema') " \
              "ORDER BY schemaname, tablename"
        rows = execute_query(sql)
        rows.map { |r| r[:schemaname] == "public" ? r[:tablename] : "#{r[:schemaname]}.#{r[:tablename]}" }
      end

      def columns(table_name)
        # v3.13.14 (#48): honour a schema-qualified name; default to public.
        schema, tbl = split_schema(table_name)
        schema ||= "public"
        # :primary_key was hardcoded false, so Database#primary_key introspected
        # NOTHING on PostgreSQL. The filterless-write guard (feature 4) reads it,
        # so `update(table, data)` keyed on the primary key in `data` raised
        # "update requires a filter or the complete primary key in the data"
        # against every PostgreSQL table. Port the Python master's LEFT JOIN so
        # the cross-engine columns() contract (#48) actually holds here — the
        # subquery yields every column of the PK, so a COMPOSITE key reports
        # true on each of its columns, not just the first.
        sql = <<~SQL
          SELECT c.column_name, c.data_type, c.is_nullable, c.column_default,
                 CASE WHEN pk.column_name IS NOT NULL THEN true ELSE false END AS is_primary
          FROM information_schema.columns c
          LEFT JOIN (
            SELECT ku.column_name
            FROM information_schema.table_constraints tc
            JOIN information_schema.key_column_usage ku
              ON tc.constraint_name = ku.constraint_name
             AND tc.table_schema = ku.table_schema
            WHERE tc.table_name = $1 AND tc.table_schema = $2
              AND tc.constraint_type = 'PRIMARY KEY'
          ) pk ON c.column_name = pk.column_name
          WHERE c.table_name = $3 AND c.table_schema = $4
          ORDER BY c.ordinal_position
        SQL
        rows = execute_query(sql, [tbl, schema, tbl, schema])
        rows.map do |r|
          {
            name: r[:column_name],
            type: r[:data_type],
            nullable: r[:is_nullable] == "YES",
            default: r[:column_default],
            # The result type map decodes bool to true/false, but stay tolerant
            # of the raw "t"/"f" text form if the map could not be built.
            primary_key: r[:is_primary] == true || r[:is_primary] == "t"
          }
        end
      end

      private

      # Translate the SQLite-canonical id keyword in a CREATE/ALTER TABLE:
      # INTEGER PRIMARY KEY AUTOINCREMENT -> SERIAL PRIMARY KEY. Every generated
      # migration (`tina4ruby generate model`) writes the canonical form, and the
      # MySQL, MSSQL and Firebird drivers already translate it at apply time; on
      # PostgreSQL it reached the server raw and failed with a syntax error at
      # AUTOINCREMENT. Parity with the Python master's postgres adapter. Gated
      # to table DDL so a query that mentions the word is never rewritten.
      def translate_ddl(sql)
        head = sql.sub(/\A(?:\s*--[^\n]*\n)+/, "")
        return sql unless head =~ /\A\s*(?:CREATE|ALTER)\s+TABLE\b/i

        Tina4::SQLTranslator.auto_increment_syntax(sql, "postgresql")
      end

      # bytea's type OID in pg_type: a binary parameter is sent typed, so the
      # server reads its bytes as bytea whatever column it meets.
      BYTEA_OID = 17

      def run_statement(sql, params)
        return @connection.exec(sql) if params.empty? # no params: sent exactly as written

        @connection.exec_params(convert_placeholders(sql), bind_params(params))
      end

      # Binary data goes as a binary bytea parameter, text stays text.
      #
      # libpq cannot carry a NUL in a text parameter, so the pg gem refused any
      # bytes with one ("string contains null byte") and NUL-bearing data could
      # never reach a bytea column through a bound parameter. An ASCII-8BIT (or
      # invalid-encoding) String is Ruby's `bytes`: sent in binary format it
      # arrives byte for byte, the way psycopg2 sends Python bytes. bytea comes
      # back through the result type map as raw ASCII-8BIT bytes.
      def bind_params(params)
        params.map do |param|
          next param unless Tina4::DatabaseAdapter.binary_string?(param)

          { value: param, type: BYTEA_OID, format: 1 }
        end
      end

      # Record the row count of a WRITE so #affected_rows can report it.
      #
      # Gated on the command tag rather than recorded for every statement: a
      # SELECT's cmd_tuples is its ROW COUNT, so tracking it unconditionally
      # would let an ordinary read overwrite the count of the write before it.
      # SQLite's connection.changes has exactly this "last write wins, reads
      # don't touch it" semantic, and Database#write_affected reads the count
      # immediately after the write, so the two agree.
      def track_affected(result)
        tag = result.cmd_status.to_s
        return unless tag.start_with?("INSERT", "UPDATE", "DELETE", "MERGE")

        @affected_rows = result.cmd_tuples.to_i
      rescue PG::Error, NoMethodError
        # A result that cannot report its status leaves the previous count
        # alone rather than zeroing a real one.
        nil
      end

      # Issue #256: normalise the ``id`` of an ``INSERT ... RETURNING *`` row.
      #
      # The result-type map already decodes a SERIAL/int8 ``id`` to an Integer
      # and a ``uuid`` ``id`` to a String, so the value usually arrives in the
      # right shape. We still coerce defensively (mirrors the Node adapter's
      # ``normalizeId``): a numeric String becomes an Integer so the SERIAL path
      # always returns the integer id, while a non-numeric String — the UUID PK
      # case — is preserved verbatim. A row with no ``id`` column (or a
      # blank/nil id) yields nil.
      def normalize_returned_id(row)
        return nil unless row

        value = row_id_value(row)
        case value
        when Integer
          value
        when Numeric
          value
        when String
          stripped = value.strip
          return nil if stripped.empty?
          # A purely numeric string is a SERIAL id surfaced as text — coerce
          # to Integer. Anything else (a UUID, a ULID, a composite key) stays
          # the string it is.
          stripped.match?(/\A-?\d+\z/) ? stripped.to_i : value
        else
          value.nil? ? nil : value
        end
      end

      # A key column not named ``id`` (``person_id SERIAL``) is invisible to
      # row_id_value, so ask the sequence. lastval() is session-wide: on a table
      # with no sequence it is a value from some EARLIER insert, so it is only
      # trusted when the row this INSERT returned actually holds it.
      def sequence_value_in(row)
        @last_returning_id = nil
        value = last_insert_id
        return nil if value.nil?

        row.values.any? { |column_value| column_value.to_s == value.to_s } ? value : nil
      end

      # Read the ``id`` column from a RETURNING row regardless of key style
      # (symbol/string, any case) — execute_query symbolizes keys, but stay
      # tolerant.
      def row_id_value(row)
        return nil unless row.is_a?(Hash)

        row[:id] || row["id"] || row[:ID] || row["ID"]
      end

      # Decode result columns to native Ruby types (parity with SQLite, and
      # with Python psycopg2 / Node node-postgres which both return native
      # types). Without this the pg gem hands back EVERY column as a String —
      # ``id: "1"``, ``active: "t"``, timestamps as strings — so an app
      # written on SQLite silently changes behaviour on PostgreSQL.
      #
      # PG::BasicTypeMapForResults decodes by column OID:
      #   int2/int4/int8/serial -> Integer
      #   bool                  -> true / false
      #   float4/float8         -> Float
      #   numeric               -> BigDecimal
      #   timestamp/timestamptz -> Time
      #   date                  -> Date
      #   text/varchar          -> String (unchanged)
      #
      # The map is set on the *connection*, so it applies uniformly to both
      # ``exec`` and ``exec_params`` and therefore to every fetch / fetch_one /
      # columns path that flows through execute_query.
      #
      # uuid / json / jsonb / regclass have no built-in coder; left alone the
      # map prints a noisy "no type cast defined" warning to stderr and falls
      # back to a raw string anyway. We register explicit text decoders for them
      # so they stay plain strings (the documented behaviour) without the
      # warning — regclass matters because table_exists? selects to_regclass().
      # bytea is already handled by the map as an ASCII-8BIT binary string,
      # which is what decode_blobs expects.
      def apply_result_type_map(conn)
        type_map = PG::BasicTypeMapForResults.new(conn)
        register_text_decoders(conn, type_map, %w[uuid json jsonb regclass])
        conn.type_map_for_results = type_map
      rescue PG::Error, NameError
        # If the type map can't be built (e.g. a minimal pg build without
        # BasicTypeMapForResults, or a connection that can't resolve OIDs),
        # leave results as strings rather than breaking the connection.
        nil
      end

      # Register a plain-text decoder for each named PostgreSQL type so the
      # result map returns it unchanged as a String instead of warning that no
      # cast is defined. Unknown type names are skipped silently.
      def register_text_decoders(conn, type_map, type_names)
        type_names.each do |name|
          oid = conn.exec_params("SELECT $1::regtype::oid", [name]).getvalue(0, 0).to_i
          type_map.add_coder(PG::TextDecoder::String.new(oid: oid, name: name, format: 0))
        rescue PG::Error
          next
        end
      end

      # ? -> $1, $2 ... for every PLACEHOLDER only: a `?` inside a string
      # literal (incl. E'...' and $$...$$), a quoted identifier or a comment is
      # left alone (python #138). This was a plain gsub, so
      # SELECT 'why?', ? became SELECT 'why$1', $2 and failed.
      #
      # Called ONLY when there are parameters to bind. SQL with no parameters is
      # sent exactly as written (the cross-framework contract), so the jsonb
      # operators ?, ?| and ?& work in a parameterless query.
      # tina4: with parameters, use jsonb_exists(), jsonb_exists_any() or
      # jsonb_exists_all() instead of ?, ?| or ?& - here every bare `?` is a
      # placeholder.
      def convert_placeholders(sql)
        Tina4::SQLTranslator.replace_placeholders(sql) { |index| "$#{index + 1}" }
      end

      # Hydrate a PG::Result into an array of symbol-keyed row hashes.
      #
      # The old path did `result.map { |row| decode_blobs(symbolize_keys(row)) }`,
      # which made the pg gem build a string-keyed Hash PER ROW and then rebuilt
      # each as symbol-keyed with a per-cell `k.to_sym` -- two hashes per row plus
      # N symbol conversions per row. This reads directly from `each_row` (the gem
      # yields positional String arrays, no per-row Hash) against the field names
      # symbolised ONCE for the whole result. Measured on real PostgreSQL 16.14,
      # a 5,000-row x 7-column fetch went 13.84ms -> 7.55ms (-45%) with
      # byte-identical output (values are the same String forms `map` produced,
      # e.g. "t" for a boolean, nil for NULL). Duplicate column names from a JOIN
      # collapse last-wins, exactly as the gem's own row Hash did.
      #
      # decode_blobs stays per-row: it inspects values, not keys, so it cannot be
      # hoisted. It is currently a documented no-op (pg returns bytea as raw
      # ASCII-8BIT strings); keeping the call preserves the seam.
      def symbolize_result(result)
        fields = result.fields.map(&:to_sym)
        count = fields.length
        rows = []
        result.each_row do |values|
          row = {}
          i = 0
          while i < count
            row[fields[i]] = values[i]
            i += 1
          end
          rows << decode_blobs(row)
        end
        rows
      end

      # Ensure binary (bytea) columns are proper byte strings.
      # PostgreSQL's pg gem returns bytea as ASCII-8BIT encoded strings —
      # they're already raw bytes, just tag them so Ruby treats them right.
      def decode_blobs(row)
        # No conversion needed — pg gem returns bytea as ASCII-8BIT strings
        # which are raw bytes. Users can .force_encoding("UTF-8") for text
        # BLOBs or use the bytes directly for binary data.
        row
      end
    end
  end
end
