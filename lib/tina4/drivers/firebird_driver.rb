# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "set"
# frozen_string_literal: true

module Tina4
  module Drivers
    class FirebirdDriver
      include Tina4::DatabaseAdapter
      attr_reader :connection

      # Firebird has no FROM-less SELECT (the ADR-0046 readiness probe).
      READINESS_SQL = "SELECT 1 AS ready FROM RDB$DATABASE"

      # Raised when a statement that returns values from a WRITE
      # (INSERT/UPDATE/DELETE ... RETURNING, or EXECUTE PROCEDURE with outputs)
      # is read through fetch/fetch_one. See #execute_query.
      class ReturningNotSupported < StandardError; end

      # The `fb` gem's error for a fetch from a cursor Firebird never opened
      # (SQLCODE -504) - what a singleton RETURNING result produces.
      CURSOR_NOT_OPEN_MARKERS = ["cursor is not open", "unknown cursor"].freeze

      # Substring markers (lowercased) that identify a dead-socket Firebird
      # error worth reconnecting for. Idle Firebird connections die silently
      # behind NAT timeouts, server-side ConnectionIdleTimeout, or Docker
      # network rotation; without this the next prepare crashes the request.
      DEAD_CONN_MARKERS = [
        "error writing data to the connection",
        "error reading data from the connection",
        "connection shutdown",
        "connection lost",
        "network error",
        "connection is not active",
        "broken pipe"
      ].freeze

      # Detects a Windows drive-letter prefix like "C:/" or "C:\". The leading-slash
      # variant ("/C:/...") shows up after URI.parse strips one slash off
      # "firebird://host:port/C:/...".
      WIN_DRIVE_RE = %r{\A/?[A-Za-z]:[/\\]}.freeze

      # Turn the URL path component into a Firebird database identifier.
      #
      # Firebird is the awkward one — it needs either an absolute file path
      # on the server, a Windows drive-letter path, or an alias name. The
      # classic URI form uses a double-slash to keep the leading "/" of an
      # absolute path through URI.parse:
      #
      #     firebird://host:port//firebird/data/app.fdb   →  /firebird/data/app.fdb
      #
      # But that double slash is unintuitive to anyone used to the way
      # postgres / mysql / mssql encode the database name. We accept five
      # equivalent forms and normalise all of them:
      #
      # * "//abs/path/db.fdb"    → "/abs/path/db.fdb"    (classic double-slash)
      # * "/abs/path/db.fdb"     → "/abs/path/db.fdb"    (single-slash, what most people type)
      # * "/C:/Data/db.fdb"      → "C:/Data/db.fdb"      (Windows, leading URL slash dropped)
      # * "/C%3A/Data/db.fdb"    → "C:/Data/db.fdb"      (Windows with URL-encoded colon)
      # * "/employee"            → "employee"            (alias — single token)
      #
      # Aliases are detected as the leftover case: a single token with no
      # slashes. Anything path-like is kept as a path.
      def self.normalize_db_identifier(raw_path)
        require "uri"
        return "" if raw_path.nil? || raw_path.empty?

        decoded = URI.decode_www_form_component(raw_path)

        # Classic double-slash form: //abs/path → /abs/path
        decoded = decoded[1..] if decoded.start_with?("//")

        # Windows drive-letter — drop the URL-introduced leading slash.
        # /C:/Data/db.fdb → C:/Data/db.fdb
        if WIN_DRIVE_RE.match?(decoded)
          decoded = decoded[1..] if decoded.start_with?("/")
          return decoded
        end

        # Look at the content after stripping the leading slash. If it's a
        # single token with no separators, it's a Firebird alias — return
        # WITHOUT the leading slash (the alias name itself is the identifier).
        body = decoded.start_with?("/") ? decoded[1..] : decoded
        if !body.empty? && !body.include?("/") && !body.include?("\\")
          return body
        end

        # Otherwise it's a file path. If it already has a leading slash,
        # keep it. If it's a relative-looking path (slash-separated but no
        # leading "/") promote it to absolute — Firebird needs absolute paths
        # and we don't know the server's CWD anyway.
        decoded.start_with?("/") ? decoded : "/#{decoded}"
      end

      # Resolve the Firebird connection charset (#160, mirrors php #160 /
      # the Python master's _resolve_firebird_charset).
      #
      # The driver used to pass NO charset to the `fb` gem, leaving it to the
      # gem's own (non-UTF8) default — which double-encodes UTF-8 bytes stored
      # under a legacy NONE database and diverges from the other frameworks.
      # The charset is now resolved from, in precedence order:
      #
      #   1. the connection URL query — firebird://host:port/path?charset=NONE
      #   2. an explicit charset: kwarg passed to #connect
      #   3. the TINA4_DATABASE_CHARSET environment variable
      #   4. the UTF8 default (canonical across all four frameworks)
      #
      # Pure config resolution over its inputs (URL string, kwarg, env) — it
      # opens NO connection, so it is unit-testable without a live server. A
      # blank value at any level is treated as absent (matching the Python
      # master's falsy-string semantics) so `?charset=` / an empty env var falls
      # through rather than connecting with an empty charset.
      def self.resolve_charset(connection_string, kwarg_charset = nil)
        require "uri"
        url_charset = nil
        query = begin
          URI.parse(connection_string.to_s).query
        rescue URI::InvalidURIError
          nil
        end
        if query && !query.empty?
          pair = URI.decode_www_form(query).find { |k, _| k == "charset" }
          url_charset = pair[1] if pair && !pair[1].to_s.empty?
        end
        kwarg = kwarg_charset.to_s.empty? ? nil : kwarg_charset
        env = ENV["TINA4_DATABASE_CHARSET"].to_s.empty? ? nil : ENV["TINA4_DATABASE_CHARSET"]
        url_charset || kwarg || env || "UTF8"
      end

      # Bound the REACH to a Firebird server before libfbclient is handed the
      # attach. Raises the shared connect-timeout error when the host does not
      # answer within TINA4_DATABASE_CONNECT_TIMEOUT.
      #
      # Why a socket probe and not a timeout around the attach - MEASURED on
      # Ruby 3.2.3 / Ubuntu 24.04.4 / fb 0.10.0 against a REAL TCPServer that
      # accepts the connection and then never replies:
      #
      #   fb attach, no bound          WEDGED past 20s, SIGKILL needed
      #   fb attach, Timeout.timeout(3) WEDGED past 20s - the timeout NEVER fired
      #   fb attach, Thread#join(3)     WEDGED past 20s - join never returned
      #
      # The gem calls isc_attach_database (fb.c:3002) WITHOUT releasing the GVL
      # and without an unblocking function, so no Ruby thread runs to deliver
      # the interrupt - `timeout`'s SIGTERM could not even be delivered. It also
      # builds its DPB from a fixed four-item set (user, password, lc_ctype,
      # role) with no connect-timeout item. There is therefore NO in-process way
      # to bound the attach itself, and a Timeout.timeout here would be WORSE
      # than nothing because it would look like protection and silently not fire.
      #
      # What IS boundable is reaching the host at all, which is the hang
      # operators actually hit: a dead or firewalled server swallows the SYN and
      # the process sits there. A plain stdlib socket bounds that exactly.
      #
      # RESIDUAL GAP, stated plainly so this is not mistaken for full cover: if
      # the TCP handshake SUCCEEDS and the server then never speaks the Firebird
      # protocol, the attach is still UNBOUNDED. Ruby cannot fix that from
      # inside this process - it needs a connect timeout in the fb gem itself.
      #
      # ONLY a timeout is converted. A refused connection, an unknown host or
      # any other socket error is swallowed so libfbclient still produces its
      # own (better) diagnosis: this probe adds a bound, it does not take over
      # error reporting.
      def self.bound_reachability!(host, port)
        seconds = Tina4::DatabaseAdapter.connect_timeout_seconds
        return if seconds.nil? || host.to_s.empty?

        require "socket"
        begin
          Tina4::DatabaseAdapter.bounding_connect(host, port) do
            Socket.tcp(host, port, connect_timeout: seconds, &:close)
          end
        rescue Tina4::DatabaseConnectionError
          raise
        rescue StandardError
          nil
        end
      end

      # The URL query options Firebird honours (ADR-0113); anything else is
      # refused. (PHP's `driver` option picks between its two Firebird drivers;
      # Ruby has one, so it is refused here like any unknown key.)
      URL_OPTIONS = { "charset" => nil }.freeze

      def connect(connection_string, username: nil, password: nil, charset: nil)
        Tina4::DatabaseUrl.driver_options!(connection_string, "firebird", URL_OPTIONS)
        require "fb"
        require "uri"
        uri = URI.parse(connection_string)
        host = uri.host
        port = uri.port || 3050
        db_user = username || uri.user
        db_pass = password || uri.password

        # Firebird database identifier resolution — two layers:
        #
        # 1. TINA4_DATABASE_FIREBIRD_PATH env override wins if set.
        #    Useful for Windows users with raw backslash paths (no URL
        #    encoding required) and for ops setups that keep server URL
        #    and DB location in separate config layers.
        # 2. Otherwise normalise the URL path component — accepts every
        #    sensible variant (single/double slash, drive letter, alias).
        env_override = ENV["TINA4_DATABASE_FIREBIRD_PATH"].to_s
        db_path = if !env_override.empty?
                    env_override
                  else
                    self.class.normalize_db_identifier(uri.path.to_s)
                  end

        database = if host
                     "#{host}/#{port}:#{db_path}"
                   else
                     # No host → fall back to the raw identifier (or, for
                     # totally non-URL inputs, strip the scheme prefix).
                     return_path = db_path
                     return_path = connection_string.sub(/^firebird:\/\//, "") if return_path.empty?
                     return_path
                   end

        # Cache for transparent reconnect — never logged, lives only in
        # driver memory alongside the connection it owns.
        @connect_opts = { database: database }
        @connect_opts[:username] = db_user if db_user
        @connect_opts[:password] = db_pass if db_pass
        # #160: honour ?charset= in the URL, an explicit charset: kwarg, and
        # TINA4_DATABASE_CHARSET so a legacy NONE database isn't force-connected
        # with the gem's default charset (double-encoding). Defaults to UTF8.
        @connect_opts[:charset] = self.class.resolve_charset(connection_string, charset)

        # The server this connection's socket talks to (ADR-0074, #open_connection).
        @socket_peer = [host, port]
        self.class.bound_reachability!(host, port)
        open_connection
      rescue LoadError
        raise LoadError,
              "The 'fb' gem is required for Firebird connections. Install one of:\n" \
              "    bundle add fb     # if your project uses Bundler\n" \
              "    gem install fb    # bare driver"
      end

      def close
        @connection&.close
      ensure
        @inherited_sockets = []
      end

      # A forked child must never speak on the parent's session (ADR-0074).
      # The fb gem hides its socket, and freeing its objects talks to the
      # server: every statement a failed execute leaked is freed with
      # isc_dsql_free_statement, and exit detaches the attachment. Point the
      # sockets this connection opened at /dev/null, so none of that reaches
      # the parent's attachment.
      def leave_after_fork!
        Tina4::InheritedSockets.leave!(@inherited_sockets)
      end

      # Run a statement that returns rows and hydrate them.
      #
      # The cursor is driven HERE rather than through Connection#query so that a
      # failed fetch can be cleaned up. Connection#query (and #execute) start an
      # AUTOMATIC transaction when none is open and end it only when the cursor
      # is closed after a SUCCESSFUL fetch - and closing it COMMITS. A fetch that
      # raised used to skip all of that: the automatic transaction, holding any
      # write the statement made, stayed open on the connection, every later
      # statement ran inside it, and DDL on the table blocked ("object in use").
      #
      # The one statement that always fails that way is a write that returns
      # values - INSERT/UPDATE/DELETE ... RETURNING. Firebird runs it as an
      # EXECUTE PROCEDURE-type statement whose values come back only through
      # isc_dsql_execute2's OUTPUT sqlda, which the `fb` gem never passes: it
      # opens no cursor and the first fetch raises "Cursor is not open" (-504).
      # There is no other call in the gem that returns them (measured, fb 0.10.0
      # on Firebird 5), so it is refused with a clear ReturningNotSupported.
      #
      # On ANY fetch failure: outside an explicit transaction the automatic one
      # is ROLLED BACK first (nothing is written, nothing stays locked, and the
      # cursor's close can no longer commit it); inside an explicit transaction
      # it is left for the caller's own rollback. The cursor is then dropped so
      # its prepared statement does not hold the table.
      def execute_query(sql, params = [])
        params = coerce_params(params)
        cursor = with_reconnect do
          run_statement(sql, params)
        end
        # A statement with no result set: execute already ran (and, outside a
        # transaction, committed) it and returned a count.
        return [] unless cursor.respond_to?(:fetchall)

        rows = begin
          cursor.fetchall(:hash)
        rescue StandardError => e
          abandon_cursor(cursor)
          raise returning_not_supported if cursor_not_open?(e)
          raise
        end
        cursor.close
        rows.map { |row| decode_blobs(symbolize_keys(row)) }
      end

      # Translate SQLite-canonical SQL to Firebird at APPLY time, mirroring the
      # Python master's firebird.py _translate_sql: strip AUTOINCREMENT (Firebird
      # uses generators), bare TRUE/FALSE -> 1/0 (Firebird has no boolean type; a
      # TRUE/FALSE INSIDE a string literal is data and is left untouched), rewrite
      # the types Firebird rejects -- TEXT -> BLOB SUB_TYPE TEXT (-607), REAL ->
      # DOUBLE PRECISION -- and drop CREATE TABLE IF NOT EXISTS. Every helper only
      # touches DDL keywords or bare boolean tokens, so a plain
      # INSERT/UPDATE/DELETE/SELECT is returned untouched. This is what lets a
      # REALLY-generated migration (id INTEGER PRIMARY KEY AUTOINCREMENT,
      # bio TEXT, price REAL) apply on Firebird instead of raising -607/-104.
      def translate_sql(sql)
        sql = Tina4::SQLTranslator.auto_increment_syntax(sql, "firebird")
        sql = Tina4::SQLTranslator.boolean_to_int(sql)
        Tina4::SQLTranslator.ddl_types(sql, "firebird")
      end

      def execute(sql, params = [])
        sql = translate_sql(sql)
        params = coerce_params(params)
        result = with_reconnect { run_statement(sql, params) }
        # The fb gem's Connection#execute RETURNS the affected row count as an
        # Integer for DML, so capture it for #affected_rows (FB-AFFECTED-FAB --
        # the facade used to default it). Remember an INSERT's target table so
        # #last_insert_id can read its GEN_<TABLE>_ID generator (FB-LASTID-GAP);
        # a non-INSERT clears it so last_insert_id is nil there.
        @affected_rows = result.is_a?(Integer) ? result : 0
        @last_insert_table = insert_target_table(sql)
        result
      end

      # Public so specs (and curious operators) can verify the matcher
      # behaviour without poking private methods.
      def self.dead_connection?(error_or_message)
        msg = error_or_message.respond_to?(:message) ? error_or_message.message : error_or_message.to_s
        return false if msg.nil? || msg.empty?
        lower = msg.downcase
        DEAD_CONN_MARKERS.any? { |m| lower.include?(m) }
      end

      # Firebird has no generic last-insert-id, so read the GEN_<TABLE>_ID
      # generator the row's BEFORE INSERT trigger drew from (FB-LASTID-GAP). The
      # generator read is COLUMN-NAME-INDEPENDENT, so it is correct even for a
      # non-`id` primary key. Returns nil when the last write was not an INSERT
      # or the table has no such generator (GEN_ID then raises -> rescued).
      def last_insert_id
        table = @last_insert_table
        return nil if table.nil? || table.empty?
        generator = "GEN_#{table.gsub('"', '').upcase}_ID"
        row = execute_query("SELECT GEN_ID(#{generator}, 0) AS LID FROM RDB\$DATABASE").first
        row && (row[:lid] || row[:LID])
      rescue StandardError
        nil
      end

      # Rows affected by the most recent write, read from the fb gem's execute()
      # return (an Integer for DML). Best-effort 0 for DDL / a non-count return.
      # The facade's write_affected reads this when the driver implements it.
      def affected_rows
        @affected_rows || 0
      end

      def placeholder
        "?"
      end

      def placeholders(count)
        (["?"] * count).join(", ")
      end

      # The closing paren goes on a NEW LINE. Inline, a trailing `-- comment` in
      # the caller's SQL comments the paren out and the whole wrapped statement
      # is a syntax error (the same class of bug as the LIMIT append site — see
      # the note on Drivers::SqliteDriver#apply_limit).
      def apply_limit(sql, limit, offset = 0)
        "SELECT FIRST #{limit} SKIP #{offset} * FROM (#{sql}\n)"
      end

      # Transaction handling — mirrors the Python master's connection-level
      # contract (tina4_python firebird.py: start_transaction sets a flag,
      # commit/rollback act on the connection).
      #
      # In the `fb` gem the transaction lives ON the connection:
      # `Fb::Connection#transaction` (no block) STARTS a transaction and returns
      # `true` (a boolean — NOT a transaction object), and
      # `Fb::Connection#commit` / `#rollback` end it. The old code stored that
      # boolean in `@transaction` and called `@transaction&.commit` /
      # `&.rollback`, i.e. `true.commit` / `true.rollback` — a NoMethodError that
      # broke every explicit-transaction commit AND rollback (a rolled-back write
      # was never undone). We now start the transaction on the connection and
      # commit/rollback the CONNECTION, tracking open-ness with an
      # `@in_transaction` boolean (parity with Python's `_in_transaction`).
      #
      # A standalone write auto-commits inside the gem's own `execute`, so the
      # framework's autocommit_standalone_write then calls #commit with no txn
      # open — `Fb::Connection#commit` is a harmless no-op there (returns nil, no
      # raise), so standalone-autocommit is preserved.
      def begin_transaction
        @connection.transaction
        @in_transaction = true
      end

      # Guarded on the CONNECTION only, deliberately - no active-transaction check
      # is needed here.
      #
      # Python's adapter has the same shape and it IS a bug there: firebird-driver
      # delegates Connection#commit to main_transaction, whose handle is nil until
      # a statement opens one, so committing with nothing open raises
      # "AttributeError: 'NoneType' object has no attribute 'commit'". Measured
      # 2026-08-04 against the lab's real Firebird 5.0.4, the `fb` gem does NOT
      # behave that way: both #commit and #rollback on a fresh connection with no
      # open transaction return cleanly, because the driver opens one implicitly.
      #
      # So do not "port" Python's is_active? guard here on the strength of the
      # shape matching - it would be dead code guarding a condition this driver
      # cannot reach.
      def commit
        @connection&.commit
        @in_transaction = false
      end

      def rollback
        @connection&.rollback
        @in_transaction = false
      end

      # ADR-0044 required adapter capability.
      def get_database_type
        'firebird'
      end

      def tables
        sql = "SELECT RDB\$RELATION_NAME FROM RDB\$RELATIONS WHERE RDB\$SYSTEM_FLAG = 0 AND RDB\$VIEW_BLR IS NULL"
        rows = execute_query(sql)
        rows.map { |r| (r[:"RDB\$RELATION_NAME"] || r[:"rdb\$relation_name"] || "").strip }
      end

      def columns(table_name)
        sql = "SELECT RF.RDB\$FIELD_NAME, F.RDB\$FIELD_TYPE, RF.RDB\$NULL_FLAG, RF.RDB\$DEFAULT_SOURCE " \
              "FROM RDB\$RELATION_FIELDS RF " \
              "JOIN RDB\$FIELDS F ON RF.RDB\$FIELD_SOURCE = F.RDB\$FIELD_NAME " \
              "WHERE RF.RDB\$RELATION_NAME = ? " \
              "ORDER BY RF.RDB\$FIELD_POSITION"
        rows = execute_query(sql, [table_name.upcase])

        # The primary key comes from the constraint catalogue. This used to be
        # hardcoded `false` for every column, so primary_key(table) always
        # answered [] on Firebird -- which silently breaks anything that
        # introspects the key, including the filterless-write guard that lifts
        # the PK out of `data`. Same bug the Python master carried.
        #
        # Each key column also carries its 1-based place in the declared key
        # (primary_key_position, ADR-0044 amendment), so PRIMARY KEY (b, a)
        # sorts b, a. RDB$FIELD_POSITION in an index segment counts from 0.
        # Row keys arrive folded by column_name, so the all-caps catalogue
        # names are read in lowercase.
        pk_sql = "SELECT SG.RDB\$FIELD_NAME, SG.RDB\$FIELD_POSITION FROM RDB\$INDEX_SEGMENTS SG " \
                 "JOIN RDB\$RELATION_CONSTRAINTS RC ON SG.RDB\$INDEX_NAME = RC.RDB\$INDEX_NAME " \
                 "WHERE RC.RDB\$CONSTRAINT_TYPE = 'PRIMARY KEY' AND RC.RDB\$RELATION_NAME = ?"
        pk_positions = begin
          execute_query(pk_sql, [table_name.upcase]).to_h do |r|
            [r[:"rdb\$field_name"].to_s.strip.upcase, r[:"rdb\$field_position"].to_i + 1]
          end
        rescue StandardError
          # A table with no primary key is not an error.
          {}
        end

        rows.map do |r|
          field_name = r[:"rdb\$field_name"].to_s.strip
          position = pk_positions[field_name.upcase]
          {
            name: field_name,
            type: r[:"rdb\$field_type"],
            nullable: r[:"rdb\$null_flag"].nil?,
            default: r[:"rdb\$default_source"],
            primary_key: !position.nil?,
            primary_key_position: position
          }
        end
      end

      private

      # Opens the attachment and records the socket it opened, for
      # #leave_after_fork!. A reconnect records its new socket the same way.
      def open_connection
        host, port = @socket_peer
        @inherited_sockets = Tina4::InheritedSockets.opened_by(host, port || 3050) do
          @connection = Fb::Database.new(**@connect_opts).connect
        end
        @connection
      end

      # Force-close a stale handle and reopen using cached opts. Idempotent —
      # safe to call when the connection is already gone.
      def reconnect!
        begin
          @connection&.close
        rescue StandardError
          # connection already gone — nothing to clean up
        end
        @connection = nil
        @in_transaction = false
        open_connection
      end

      # Run a block; if it raises with a dead-connection signature, reconnect
      # once and retry. Skipped inside an explicit transaction — atomicity
      # beats resilience there; the caller handles rollback.
      def with_reconnect
        yield
      rescue StandardError => e
        raise unless self.class.dead_connection?(e) && !@in_transaction
        reconnect!
        yield
      end

      # Clean up after a fetch that raised: roll back the AUTOMATIC transaction
      # (never an explicit one - that is the caller's) BEFORE the cursor is
      # released, then free the cursor's prepared statement.
      #
      # Cursor#close, not #drop: #drop raises on the DSQL_close of a cursor
      # Firebird never opened and so never reaches DSQL_drop, leaving the
      # statement - and the table - held until GC ("object in use" on DDL).
      # #close only warns on that step and always drops. It commits only the
      # cursor's OWN automatic transaction, which is already rolled back here
      # (the handle no longer matches), and never an explicit one.
      # Connection#execute, dropping the cursor it leaks when it raises.
      #
      # The fb gem (0.10.0) makes a cursor with a prepared statement for every
      # execute and, when the statement fails, unwinds without dropping it.
      # Nothing references it, so the statement is freed only when the GC
      # finalizes the cursor, at an arbitrary moment. In a forked child that
      # free went over the parent's socket (ADR-0074); with the socket pointed
      # at /dev/null, a child exiting with such a cursor freed crashed the VM
      # (measured: the Firebird 4.0.6 client, a segfault in free() at exit).
      # So the failed execute's cursor is found and dropped here, at once.
      def run_statement(sql, params)
        params.empty? ? @connection.execute(sql) : @connection.execute(sql, *params)
      rescue StandardError
        drop_leaked_cursors
        raise
      end

      # Drop every cursor of this connection that is still allocated. A
      # driver is leased to one thread and never keeps a cursor between calls,
      # so the only ones left are the leaked: the gem marks the connection
      # from its cursors, which is how they are told apart from other drivers'.
      def drop_leaked_cursors
        require "objspace"
        connection = @connection
        ObjectSpace.each_object(Fb::Cursor) do |cursor|
          next unless ObjectSpace.reachable_objects_from(cursor).any? { |obj| obj.equal?(connection) }

          begin
            cursor.drop
          rescue StandardError
            nil # closed or dropped already
          end
        end
      rescue StandardError
        nil # the statement's own error is the one worth reporting
      end

      def abandon_cursor(cursor)
        begin
          @connection.rollback if !@in_transaction && @connection.transaction_started
        rescue StandardError
          nil # the original error is the one worth reporting
        end
        begin
          cursor.close
        rescue StandardError
          nil
        end
      end

      def cursor_not_open?(error)
        message = error.message.to_s.downcase
        CURSOR_NOT_OPEN_MARKERS.any? { |marker| message.include?(marker) }
      end

      def returning_not_supported
        outcome = if @in_transaction
                    "It ran inside your explicit transaction, which is still open: roll it back."
                  else
                    "The statement was rolled back: nothing was written and no transaction is left open."
                  end
        ReturningNotSupported.new(
          "Firebird: a write that returns values (INSERT/UPDATE/DELETE ... RETURNING, or " \
          "EXECUTE PROCEDURE with outputs) cannot be read back through the `fb` gem - it never " \
          "opens a cursor for a singleton result. #{outcome} Run the write without RETURNING " \
          "and read the row back with a SELECT, use db.insert(...), or write it as " \
          "INSERT ... SELECT ... RETURNING, which Firebird returns as a real cursor."
        )
      end

      # Hydrate a raw fb-gem row into a SYMBOL-keyed Hash — parity with the
      # sqlite/postgres/mssql drivers (SqliteDriver#symbolize_rows,
      # PostgresDriver#symbolize_result, MssqlDriver's `symbolize_keys: true`),
      # all three of which hand back symbol keys. This used to build a
      # STRING-keyed row (hence the old name `stringify_keys`), the one
      # Firebird-only divergence in the whole row-hydration contract:
      # `db.fetch(...).first[:name]` worked on every engine except Firebird,
      # where only `row["name"]` did. column_name's casing fold-back is
      # unchanged — only the key TYPE changes here.
      def symbolize_keys(hash)
        hash.each_with_object({}) { |(k, v), h| h[column_name(k.to_s).to_sym] = v }
      end

      # Firebird stores a boolean_field as INTEGER 0/1, and the fb gem binds an
      # INTEGER parameter with to_i, so a raw true/false raised NoMethodError.
      # Map them at the bind boundary, as the SQLite driver's coerce_params and
      # the MSSQL driver's sql_literal do. A boolean field reads back as
      # true/false, so a model loaded from Firebird must be able to save it.
      def coerce_params(params)
        return params unless params.is_a?(Array)

        params.map do |value|
          case value
          when true then 1
          when false then 0
          else value
          end
        end
      end

      # The target table of an INSERT (so last_insert_id can read its
      # GEN_<TABLE>_ID generator), or nil for any other statement.
      def insert_target_table(sql)
        match = sql.to_s.match(/\AINSERT\s+INTO\s+([^\s(]+)/i)
        match && match[1]
      end

      # Firebird's stored column name, folded back only when it was folded.
      #
      # Firebird's identifier folding is ASYMMETRIC. An unquoted `AS x` is
      # stored UPPERCASE, so the driver hands back "X" where every other engine
      # Tina4 supports gives "x" -- PostgreSQL folds to lower, and MySQL, SQLite
      # and MSSQL preserve what you wrote. Portable code reading row[:x] broke
      # on Firebird alone; the live URL examples in this repo asserted row[:x]
      # and could never have passed once they actually reached a server.
      #
      # A QUOTED `AS "MyCol"` is stored exactly as written, and that case is
      # deliberate -- the caller asked for it -- so it is left alone. Folding
      # unconditionally makes a mixed-case key unreachable, the same asymmetric
      # trap that made table_exists? miss quoted tables.
      #
      # So: fold back only a name carrying no lowercase letter, the only thing
      # unquoted folding can produce. A quoted ALL-CAPS name is genuinely
      # indistinguishable from a folded one and is lowercased too; that
      # ambiguity is Firebird's, and it is the one spelling this cannot
      # round-trip.
      def column_name(raw)
        name = raw.strip
        name == name.upcase ? name.downcase : name
      end

      # Ensure Firebird BLOB columns are proper byte strings.
      # The Fb gem may return BLOBs as resource handles or IO objects —
      # read them into strings if needed.
      def decode_blobs(row)
        row.each do |key, value|
          if value.respond_to?(:read)
            row[key] = value.read
            value.close if value.respond_to?(:close)
          end
        end
        row
      end
    end
  end
end
