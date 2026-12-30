# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "schema_split"
require_relative "../sql_translator"

module Tina4
  module Drivers
    class MysqlDriver
      # Postgres, MySQL, MSSQL and ODBC all REQUIRE a name for a derived
      # table, so the COUNT probe in Database#count_probe wraps as
      # `FROM (sql) AS _count_query`. SQLite and Firebird do not define
      # this and get no alias - Firebird rejects `AS` in that position.
      def count_subquery_alias
        "_count_query"
      end

      # First SIX characters of the statements whose row count #affected_rows
      # reports. "REPLAC" is REPLACE truncated to the same width.
      WRITE_VERBS = %w[INSERT UPDATE DELETE REPLAC].freeze

      include Tina4::DatabaseAdapter
      include SchemaSplit
      attr_reader :connection

      # The URL query options MySQL honours (ADR-0113); anything else is refused.
      URL_OPTIONS = { "charset" => nil }.freeze

      # The checked URL options as mysql2 settings: ?charset=<name> is the
      # connection character set (mysql2 :encoding).
      def self.url_driver_options(url_options)
        url_options.key?("charset") ? { encoding: url_options["charset"] } : {}
      end

      def connect(connection_string, username: nil, password: nil)
        url_options = Tina4::DatabaseUrl.driver_options!(connection_string, "mysql", URL_OPTIONS)
        begin
          require "mysql2"
        rescue LoadError
          raise LoadError,
                "The 'mysql2' gem is required for MySQL connections. Install one of:\n" \
                "    bundle add mysql2     # if your project uses Bundler\n" \
                "    gem install mysql2    # bare driver"
        end
        uri = URI.parse(connection_string)
        # libmysqlclient connects over a UNIX socket whenever host is "localhost"
        # (its historical convention) and silently ignores the port. A URL that
        # names a port clearly intends TCP, so rewrite "localhost" to "127.0.0.1"
        # in that case to force the TCP path — without it a Docker/TCP-only MySQL
        # fails with "Can't connect ... through socket '/tmp/mysql.sock'". A
        # port-less "localhost" keeps the socket path so socket deployments still
        # work. Parity with PHP's MySQLAdapter::rewriteHostForTcp (mysqli has the
        # identical socket trap).
        host = uri.host || "127.0.0.1"
        host = "127.0.0.1" if host == "localhost" && uri.port
        options = {
          host: host,
          port: uri.port || 3306,
          username: username || uri.user,
          password: password || uri.password,
          database: uri.path&.sub("/", "")
        }
        # mysql2's OWN connect_timeout, in whole seconds. MEASURED: it bounds the
        # handshake read too, not just the TCP connect - 3.01s with "Lost
        # connection ... waiting for initial communication packet" against a
        # TCPServer that accepts and never replies, where the same connect with
        # no bound sat past 20s and needed SIGKILL.
        seconds = Tina4::DatabaseAdapter.connect_timeout_whole_seconds
        options[:connect_timeout] = seconds if seconds
        options.merge!(self.class.url_driver_options(url_options))
        Tina4::DatabaseAdapter.bounding_connect(options[:host], options[:port]) do
          @connection = self.class.open_client(options)
        end
      end

      # MariaDB Connector/C 3.4 (the client library RubyInstaller's mysql2 links
      # on Windows) insists on TLS and ignores mysql2's :ssl_mode, so a server
      # without TLS refuses every connection with this message. libmysqlclient
      # (Linux, macOS) prefers TLS and falls back by itself, and never says it.
      TLS_UNSUPPORTED = "but the server does not support it"

      # The options file for the plaintext retry. MEASURED on Connector/C
      # 3.4.12 against MySQL 8.4 with --tls-version= : ssl-verify-server-cert=0
      # alone lets a caching_sha2_password login fetch the server's RSA key in
      # plaintext, which a man in the middle can swap (GHSA-f763-mv98-7rv9's
      # class). restricted-auth leaves only the plugins that send no password
      # or key in the clear, and default-auth starts the handshake on one of
      # them so the server's own default plugin isn't refused before the
      # account's plugin is known. No secrets in it.
      PLAINTEXT_OPTIONS = "[client]\n" \
                          "ssl-verify-server-cert=0\n" \
                          "default-auth=mysql_native_password\n" \
                          "restricted-auth=mysql_native_password,client_ed25519,parsec\n"

      # TLS when the server offers it, plaintext when it doesn't - the same
      # transport the Python, PHP and Node adapters give. The retry happens
      # only on Connector/C's own "server does not support it" refusal.
      def self.open_client(options)
        Mysql2::Client.new(**options)
      rescue Mysql2::Error => e
        raise unless e.message.include?(TLS_UNSUPPORTED)

        Mysql2::Client.new(**options, default_file: plaintext_options_file, default_group: "client")
      end

      # Tempfile opens a fresh random name exclusively, so nothing planted in a
      # shared temp dir is followed; the object is held so the file lives as
      # long as the process.
      def self.plaintext_options_file
        @plaintext_options_file ||= begin
          require "tempfile"
          file = Tempfile.new(["tina4-mysql-plaintext", ".cnf"])
          file.binmode
          file.write(PLAINTEXT_OPTIONS)
          file.close
          file
        end
        @plaintext_options_file.path
      end

      def close
        @connection&.close
      end

      # A forked child must never speak on the parent's session (ADR-0074).
      # Point this copy of the socket at /dev/null: freeing the client (its
      # COM_QUIT) or a prepared statement it made (COM_STMT_CLOSE) then writes
      # nowhere - measured: one freed statement broke the parent's connection.
      def leave_after_fork!
        return unless @connection

        @connection.automatic_close = false if @connection.respond_to?(:automatic_close=)
        fd = @connection.socket
        IO.for_fd(fd, autoclose: false).reopen(IO::NULL) if fd.is_a?(Integer) && fd >= 0
      end

      # Apply the MySQL dialect rewrites the translator owns: +||+ -> CONCAT and
      # ILIKE -> LOWER() LIKE LOWER() (both literal-safe). MySQL reads a bare +||+
      # as logical OR and has no ILIKE, so portable canonical SQL must be rewritten
      # before it reaches the driver. A statement with neither token short-circuits
      # unchanged, so ordinary queries are untouched. (SQLTRANS-DEC-02: this is the
      # wiring that makes the previously-dead concat/ilike helpers live in Ruby.)
      def translate_dialect(sql)
        sql = Tina4::SQLTranslator.concat_pipes_to_func(sql)
        sql = Tina4::SQLTranslator.ilike_to_like(sql)
        # Complete the DDL dialect translation at APPLY time, mirroring the Python
        # master's mysql.py _translate_sql: AUTOINCREMENT -> AUTO_INCREMENT, then
        # map a datetime column's TIMESTAMP -> DATETIME (MySQL's TIMESTAMP carries
        # auto-update + 2038 surprises). Both helpers only touch DDL keywords, so a
        # SELECT/INSERT is returned untouched -- this is what lets a
        # REALLY-generated migration apply on MySQL.
        sql = Tina4::SQLTranslator.auto_increment_syntax(sql, "mysql")
        Tina4::SQLTranslator.ddl_types(sql, "mysql")
      end

      def execute_query(sql, params = [])
        sql = translate_dialect(sql)
        if params.empty?
          results = @connection.query(sql, symbolize_keys: true)
        else
          stmt = @connection.prepare(sql)
          results = stmt.execute(*params, symbolize_keys: true)
        end
        results.to_a
      end

      def execute(sql, params = [])
        sql = translate_dialect(sql)
        stmt = nil
        result =
          if params.empty?
            @connection.query(sql)
          else
            stmt = @connection.prepare(sql)
            stmt.execute(*params)
          end
        # Capture the generated id AT WRITE TIME — mirrors the Python master
        # (mysql.py execute(): `last_id = cursor.lastrowid` is read straight after
        # the statement, never re-read later). mysql2's @connection.last_id reflects
        # the LAST statement on this connection, so a follow-up autocommit COMMIT
        # (a separate query) clobbers it to 0 — that is exactly why db.get_last_id
        # returned 0 after an insert (issue #262). Snapshot it for every INSERT so
        # last_insert_id keeps the id of the last insert regardless of any
        # subsequent COMMIT / SELECT on the connection.
        # MySQL reports the FIRST generated id of a MULTI-ROW INSERT, not the
        # last (verified live: a 3-row insert into a fresh table reports 1 while
        # MAX(id) is 3). Every other engine reports the last, and callers -
        # get_last_id, ORM#save, the batch DatabaseResult - all expect the last.
        # The ids in one statement are consecutive, so normalise here, where both
        # the first id and the row count are known; doing it further up would
        # leave get_last_id disagreeing with the returned result.
        # The row count MUST come from the STATEMENT, not the connection.
        # mysql2's client.affected_rows is unreliable after a prepared
        # execute - measured live, it reported 3 (stale, from the previous
        # query) for a 1-row prepared insert, and 0 for a 3-row one. Using it
        # would shift last_id by a wrong offset. stmt.affected_rows is exact.
        #
        # Hoisted out of the INSERT branch: the count was computed for an INSERT
        # only, so the driver exposed no #affected_rows at all and
        # Database#write_affected fell through to its default of 0 - an UPDATE
        # that really changed a row reported affected_rows = 0, indistinguishable
        # from "matched nothing". Gated on the WRITE verbs because a SELECT's
        # count is its returned-row count, which would clobber the write before
        # it (SQLite's connection.changes has the same last-write-wins rule).
        if WRITE_VERBS.include?(sql.to_s.lstrip[0, 6].upcase)
          @affected_rows = stmt ? stmt.affected_rows.to_i : @connection.affected_rows.to_i
        end

        if sql.to_s.lstrip[0, 6].casecmp?("INSERT")
          first_id = @connection.last_id
          # MySQL reports the FIRST id of a multi-row INSERT; normalise to the
          # LAST via the shared SQLTranslator helper (the one place that knows the
          # first id and the row count) instead of the inline arithmetic
          # (MYSQL-BATCH-ID-DUP). Guarded on a positive id so a non-auto-increment
          # insert keeps whatever the driver reported.
          @last_insert_id =
            if first_id.to_i.positive?
              Tina4::SQLTranslator.batch_last_id(first_id, @affected_rows.to_i, "mysql")
            else
              first_id
            end
        end
        result
      end

      def last_insert_id
        @last_insert_id
      end

      # Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
      # Parity with SQLite (connection.changes), PostgreSQL (cmd_tuples), MSSQL
      # (TinyTds::Result#do) and the Python master (cursor.rowcount).
      def affected_rows
        @affected_rows.to_i
      end

      def placeholder
        "?"
      end

      def placeholders(count)
        (["?"] * count).join(", ")
      end

      # NEW LINE, not a space — appended inline the clause lands inside a
      # trailing `-- comment` and the engine ignores it (see the note on
      # Drivers::SqliteDriver#apply_limit).
      def apply_limit(sql, limit, offset = 0)
        "#{sql}\nLIMIT #{limit} OFFSET #{offset}"
      end

      def begin_transaction
        @connection.query("START TRANSACTION")
      end

      def commit
        @connection.query("COMMIT")
      end

      def rollback
        @connection.query("ROLLBACK")
      end

      # v3.13.14 (#48): MySQL's "schema" is the database. A qualified name
      # ("otherdb.table") checks that catalog; a bare name defaults to the
      # connection's current database via DATABASE().
      def table_exists?(name)
        schema, tbl = split_schema(name)
        rows = execute_query(
          "SELECT 1 FROM information_schema.tables " \
          "WHERE table_schema = COALESCE(?, DATABASE()) AND table_name = ?",
          [schema, tbl]
        )
        !rows.empty?
      end

      # ADR-0044 required adapter capability.
      def get_database_type
        'mysql'
      end

      def tables
        rows = execute_query("SHOW TABLES")
        rows.map { |r| r.values.first }
      end

      def columns(table_name)
        # DESCRIBE takes an IDENTIFIER, not a bind parameter, so the table name is
        # made injection-safe by STRICT backtick-quoting (escaping embedded
        # backticks) rather than interpolated raw (MYSQL-DESCRIBE-UNPARAM): a
        # crafted/odd name becomes ONE escaped identifier - a clean "unknown
        # table", never runnable SQL - and an odd-but-valid name introspects.
        rows = execute_query("DESCRIBE #{quote_mysql_identifier(table_name)}")
        rows.map do |r|
          {
            name: r[:Field],
            type: r[:Type],
            nullable: r[:Null] == "YES",
            default: r[:Default],
            primary_key: r[:Key] == "PRI"
          }
        end
      end

      private

      # Strict backtick-quote a (possibly schema-qualified) identifier, ESCAPING
      # embedded backticks, for use where a bind parameter is not accepted
      # (DESCRIBE). A crafted/odd name becomes ONE escaped identifier - a clean
      # "unknown table", never runnable SQL (MYSQL-DESCRIBE-UNPARAM).
      def quote_mysql_identifier(name)
        schema, table = split_schema(name.to_s)
        q = ->(part) { "`#{part.to_s.gsub('`', '``')}`" }
        schema.nil? ? q.call(table) : "#{q.call(schema)}.#{q.call(table)}"
      end
    end
  end
end
