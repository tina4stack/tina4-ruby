# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "schema_split"

module Tina4
  module Drivers
    class MssqlDriver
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

      # The URL query options SQL Server honours here (ADR-0113). tiny_tds sits
      # on FreeTDS, which has no per-connection TLS setting (tiny_tds 3.4 takes
      # none) and never verifies a server certificate without a configured CA:
      # encrypt=false and either trustServerCertificate value describe what it
      # does; encrypt=true would connect in plain text, so it is refused.
      URL_OPTIONS = {
        "encrypt" => %w[true false],
        "trustServerCertificate" => %w[true false]
      }.freeze

      def connect(connection_string, username: nil, password: nil)
        url_options = Tina4::DatabaseUrl.driver_options!(connection_string, "mssql", URL_OPTIONS)
        if url_options["encrypt"] == "true"
          raise ArgumentError.new("DatabaseUrl: option 'encrypt=true' is not supported by the tiny_tds "                                   "driver: it cannot require TLS per connection"), cause: nil
        end
        begin
          require "tiny_tds"
        rescue LoadError
          raise LoadError,
                "The 'tiny_tds' gem is required for MSSQL connections. Install one of:\n" \
                "    bundle add tiny_tds     # if your project uses Bundler\n" \
                "    gem install tiny_tds    # bare driver"
        end
        uri = parse_connection(connection_string)
        options = {
          host: uri[:host],
          port: uri[:port] || 1433,
          username: username || uri[:username],
          password: password || uri[:password],
          database: uri[:database]
        }
        # FreeTDS's OWN login_timeout, in whole seconds - the bound on reaching
        # and logging in to the server. MEASURED: 3.01s ("TDS server connection
        # timed out") against a TCPServer that accepts and never replies, where
        # the same connect with no bound sat past 20s and needed SIGKILL. The
        # separate :timeout (per-query, tiny_tds default 5s) is untouched.
        seconds = Tina4::DatabaseAdapter.connect_timeout_whole_seconds
        options[:login_timeout] = seconds if seconds
        Tina4::DatabaseAdapter.bounding_connect(options[:host], options[:port]) do
          # The socket FreeTDS opened, for #leave_after_fork! (ADR-0074).
          @inherited_sockets = Tina4::InheritedSockets.opened_by(options[:host], options[:port]) do
            @connection = TinyTds::Client.new(**options)
          end
        end
        # FreeTDS caps a (MAX) / text / image value at TEXTSIZE, 4096 bytes by
        # default, and tiny_tds has no option for it: a 64 KiB VARBINARY(MAX)
        # read back as its first 4096 bytes, silently. pymssql (the Python
        # master) sets the same maximum when it connects.
        @connection.execute("SET TEXTSIZE 2147483647").do
        # A column declared without NULL / NOT NULL is NULLABLE, as the SQL
        # standard and every other engine read it. A FreeTDS session starts with
        # ANSI_NULL_DFLT_ON off, so every such column - each nullable column
        # ORM.create_table or a migration writes - came out NOT NULL here, and an
        # ON DELETE SET NULL foreign key could not even be created. pymssql (the
        # Python master) turns it on when it connects; so does ODBC.
        @connection.execute("SET ANSI_NULL_DFLT_ON ON").do
        @connection
      end

      def close
        @connection&.close
      ensure
        @inherited_sockets = []
      end

      # A forked child must never speak on the parent's session (ADR-0074).
      # tiny_tds hides its socket, so point the one this connection opened at
      # /dev/null: whatever freeing the client sends in the child goes nowhere.
      def leave_after_fork!
        Tina4::InheritedSockets.leave!(@inherited_sockets)
      end

      def execute_query(sql, params = [])
        effective_sql = interpolate_params(sql, params)
        result = @connection.execute(effective_sql)
        rows = result.each(symbolize_keys: true).to_a
        result.cancel if result.respond_to?(:cancel)
        rows
      end

      # Translate SQLite-canonical SQL to T-SQL at APPLY time, mirroring the
      # Python master's mssql.py _translate_sql: AUTOINCREMENT -> IDENTITY(1,1),
      # bare TRUE/FALSE -> 1/0 (MSSQL has BIT, not a boolean type; a TRUE/FALSE
      # INSIDE a string literal is data and is left untouched), strip CREATE TABLE
      # IF NOT EXISTS (not T-SQL) and map TIMESTAMP -> DATETIME2 (MSSQL's TIMESTAMP
      # is a rowversion). Every helper only touches DDL keywords or bare boolean
      # tokens, so a plain INSERT/UPDATE/DELETE/SELECT is returned untouched.
      def translate_sql(sql)
        sql = Tina4::SQLTranslator.auto_increment_syntax(sql, "mssql")
        sql = Tina4::SQLTranslator.boolean_to_int(sql)
        Tina4::SQLTranslator.ddl_types(sql, "mssql")
      end

      def execute(sql, params = [])
        sql = translate_sql(sql)
        effective_sql = interpolate_params(sql, params)

        # Capture the generated IDENTITY AT WRITE TIME — mirror of the Python
        # master (mssql.py execute(): SELECT SCOPE_IDENTITY() runs straight after
        # the INSERT on the SAME cursor). tiny_tds runs each #execute as its OWN
        # T-SQL batch, and SCOPE_IDENTITY() is batch-scoped: read in a separate
        # later batch it is always NULL — which is why both insert(...).last_id
        # and db.get_last_id came back nil (issue #262). So for an INSERT we run
        # the INSERT and SELECT SCOPE_IDENTITY() in ONE batch (a single
        # @connection.execute), read the id from the SAME batch, and cache it.
        if sql.to_s.lstrip[0, 6].casecmp?("INSERT")
          # @@ROWCOUNT rides along in the SAME batch for the same reason
          # SCOPE_IDENTITY() does: it reports the row count of the immediately
          # preceding statement (the INSERT), and read in a later batch it would
          # describe something else entirely.
          result = @connection.execute(
            "#{effective_sql}; SELECT SCOPE_IDENTITY() AS id, @@ROWCOUNT AS affected"
          )
          rows = result.each(symbolize_keys: true).to_a
          result.cancel if result.respond_to?(:cancel)
          row = rows.last
          @last_insert_id = row && row[:id] ? row[:id].to_i : nil
          @affected_rows = row && row[:affected] ? row[:affected].to_i : 1
          return true
        end

        result = @connection.execute(effective_sql)
        # TinyTds::Result#do runs the statement and RETURNS the number of rows
        # it affected. That count was computed and thrown away: the driver
        # exposed no #affected_rows, so Database#write_affected fell through to
        # its default of 0 and an UPDATE that really changed a row reported
        # affected_rows = 0 — indistinguishable from "matched nothing".
        @affected_rows = result.do
      end

      def last_insert_id
        @last_insert_id
      end

      # Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
      # Parity with SQLite (connection.changes), MySQL (stmt.affected_rows),
      # PostgreSQL (cmd_tuples) and the Python master (cursor.rowcount).
      def affected_rows
        @affected_rows.to_i
      end

      def placeholder
        "?"
      end

      def placeholders(count)
        (["?"] * count).join(", ")
      end

      def apply_limit(sql, limit, offset = 0)
        # SQL Server's OFFSET/FETCH paging REQUIRES an ORDER BY. A query with
        # none (a fetch_one aggregate like "SELECT COUNT(*)" / "SELECT MAX(id)",
        # or any unordered SELECT given a limit) otherwise raises "Incorrect
        # syntax near '0'" at the OFFSET. Append a no-op ORDER BY (SELECT NULL)
        # when the SQL has no ORDER BY, mirroring the Python master (mssql.py).
        #
        # Both appends go on a NEW LINE: inline they land inside a trailing
        # `-- comment` and are silently swallowed (see the note on
        # Drivers::SqliteDriver#apply_limit). The ORDER BY probe reads the
        # SCRUBBED SQL for the same reason — an ORDER BY that only appears
        # inside a comment or a string literal is not an ORDER BY.
        has_order = Tina4::Database.scrub_sql_text(sql) =~ /\bORDER\s+BY\b/i
        ordered = has_order ? sql : "#{sql}\nORDER BY (SELECT NULL)"
        "#{ordered}\nOFFSET #{offset} ROWS FETCH NEXT #{limit} ROWS ONLY"
      end

      def begin_transaction
        @connection.execute("BEGIN TRANSACTION").do
      end

      # COMMIT / ROLLBACK only when a transaction is open. SQL Server refuses a
      # bare COMMIT with none ("no corresponding BEGIN TRANSACTION"), and the
      # facade commits after every standalone (autocommitted) write, so that
      # refusal landed in get_error and a warning after a write that succeeded.
      # With nothing open this is a no-op, as it is for pymssql in the Python
      # master and for every other Tina4 driver.
      def commit
        @connection.execute("IF @@TRANCOUNT > 0 COMMIT").do
      end

      def rollback
        @connection.execute("IF @@TRANCOUNT > 0 ROLLBACK").do
      end

      # v3.13.14 (#48): honour a schema-qualified name ("dbo.widget"); a bare
      # name matches in any schema (NULL guard skips the schema filter).
      def table_exists?(name)
        schema, tbl = split_schema(name)
        sql = "SELECT 1 FROM INFORMATION_SCHEMA.TABLES " \
              "WHERE TABLE_TYPE = 'BASE TABLE' AND TABLE_NAME = ? " \
              "AND (? IS NULL OR TABLE_SCHEMA = ?)"
        rows = execute_query(sql, [tbl, schema, schema])
        !rows.empty?
      end

      # ADR-0044 required adapter capability.
      def get_database_type
        'mssql'
      end

      def tables
        rows = execute_query("SELECT TABLE_NAME FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_TYPE = 'BASE TABLE'")
        rows.map { |r| r[:TABLE_NAME] || r[:table_name] }
      end

      def columns(table_name)
        # v3.13.14 (#48): honour a schema-qualified name; bare names match any schema.
        schema, tbl = split_schema(table_name)
        # Same hole PostgreSQL had: :primary_key hardcoded false meant
        # Database#primary_key introspected NOTHING on SQL Server, so the
        # feature-4 filterless-write guard rejected every PK-keyed update.
        # Ported from the Python master; the subquery yields every column of the
        # PK, so a COMPOSITE key reports true on each of its columns.
        sql = <<~SQL
          SELECT c.COLUMN_NAME, c.DATA_TYPE, c.IS_NULLABLE, c.COLUMN_DEFAULT,
                 CASE WHEN pk.COLUMN_NAME IS NOT NULL THEN 1 ELSE 0 END AS is_primary
          FROM INFORMATION_SCHEMA.COLUMNS c
          LEFT JOIN (
            SELECT ku.COLUMN_NAME
            FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc
            JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE ku
              ON tc.CONSTRAINT_NAME = ku.CONSTRAINT_NAME
            WHERE tc.TABLE_NAME = ? AND (? IS NULL OR tc.TABLE_SCHEMA = ?)
              AND tc.CONSTRAINT_TYPE = 'PRIMARY KEY'
          ) pk ON c.COLUMN_NAME = pk.COLUMN_NAME
          WHERE c.TABLE_NAME = ? AND (? IS NULL OR c.TABLE_SCHEMA = ?)
          ORDER BY c.ORDINAL_POSITION
        SQL
        rows = execute_query(sql, [tbl, schema, schema, tbl, schema, schema])
        rows.map do |r|
          {
            name: r[:COLUMN_NAME] || r[:column_name],
            type: r[:DATA_TYPE] || r[:data_type],
            nullable: (r[:IS_NULLABLE] || r[:is_nullable]) == "YES",
            default: r[:COLUMN_DEFAULT] || r[:column_default],
            primary_key: (r[:is_primary] || r[:IS_PRIMARY]).to_i == 1
          }
        end
      end

      private

      def parse_connection(str)
        # Format: mssql://user:pass@host:port/database
        # Possessive quantifiers (++): every quantified class is bounded by a
        # delimiter it cannot itself match (\w++ by ':', [^@]++ by '@', [^:/]++
        # by ':'/'/' , \d++ by ')'), so possessive changes nothing but what the
        # engine tries on failure -- it kills the backtracking CodeQL flags as
        # polynomial-redos without altering a single successful parse.
        match = str.match(%r{(?:mssql|sqlserver)://(?:(\w++):([^@]++)@)?([^:/]++)(?::(\d++))?/(.+)})
        if match
          # The query is connection OPTIONS (ADR-0113), never part of the
          # database name: `.../sales?encrypt=false` connects to `sales`.
          { username: match[1], password: match[2], host: match[3],
            port: match[4]&.to_i, database: match[5].sub(/[?#].*\z/m, "") }
        else
          { host: "localhost", database: str }
        end
      end

      # tiny_tds has no parameter binding, so each PLACEHOLDER `?` is replaced by
      # its escaped value in ONE pass over the SQL (python #138). This used to
      # `sub` the first `?` once per param, so a `?` inside a string literal, a
      # [bracketed] or "quoted" identifier or a comment took a value, and so did
      # a `?` inside a value spliced in by the previous param ("a?b" then 2 gave
      # 'a2b' and left a placeholder behind). A `?` beyond the params is left as
      # it was.
      def interpolate_params(sql, params)
        return sql if params.empty?

        Tina4::SQLTranslator.replace_placeholders(sql, brackets: true) do |index|
          index < params.length ? sql_literal(params[index]) : "?"
        end
      end

      # One parameter as a T-SQL literal.
      def sql_literal(param)
        if param.nil?
          "NULL"
        elsif param == true
          # SQL Server has no boolean literal — BIT stores 0/1. A raw `true`
          # would interpolate as the bareword `true` ("Invalid column name
          # 'true'"). Coerce at the bind boundary, parity with the SQLite
          # driver's coerce_params and the Python/PHP/Node bind contract.
          "1"
        elsif param == false
          "0"
        elsif param.is_a?(Time) || param.is_a?(DateTime)
          "'#{(param.respond_to?(:iso8601) ? param.iso8601 : param.to_s).gsub("'", "''")}'"
        elsif param.is_a?(String)
          interpolate_string(param)
        elsif param.is_a?(Integer)
          param.to_s
        elsif param.is_a?(Float)
          # A finite Float is a valid numeric literal; NaN/Infinity are not
          # representable in T-SQL and would stringify to a bareword.
          raise ArgumentError, "MssqlDriver cannot bind a non-finite Float (#{param})" unless param.finite?

          param.to_s
        elsif param.is_a?(Numeric)
          # BigDecimal / Rational -> a plain decimal literal.
          param.to_s
        else
          # MSSQL-INTERP-RUBY: the old `else param.to_s` emitted a BAREWORD for
          # any unrecognised type (a Symbol became `WHERE x = active`, invalid
          # or unintended SQL - a breakage / injection vector). Refuse it loudly
          # instead of splicing an arbitrary object's #to_s into the statement.
          raise ArgumentError,
                "MssqlDriver cannot safely bind a #{param.class} parameter to MSSQL " \
                "(#{param.inspect}); pass nil, true/false, a Time, a String " \
                "(text, or ASCII-8BIT bytes), or a Numeric - never a bareword"
        end
      end

      # Bind a String parameter. Binary bytes (ASCII-8BIT, or not valid in their
      # encoding: Tina4::DatabaseAdapter.binary_string?) become a T-SQL
      # varbinary literal `0x...`, NOT a quoted string: FreeTDS (tiny_tds) cannot
      # carry raw binary through a quoted literal - a NUL byte breaks the TDS
      # stream / truncates the value - whereas a `0x` literal round-trips
      # byte-for-byte (MEASURED against real SQL Server). A text String keeps the
      # quote-doubled literal (correct T-SQL escaping).
      def interpolate_string(param)
        if Tina4::DatabaseAdapter.binary_string?(param)
          param.empty? ? "0x" : "0x#{param.unpack1('H*')}"
        else
          "'#{param.gsub("'", "''")}'"
        end
      end
    end
  end
end
