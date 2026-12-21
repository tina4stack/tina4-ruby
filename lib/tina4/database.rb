# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"
require "uri"
require "digest"
require "weakref"
require_relative "readiness"

module Tina4
  # Raised at the first USE of a database whose connect failed.
  #
  # Connecting is deliberately non-fatal at boot (log loud, then degrade - the same
  # policy the session backends follow), so the failure has to resurface somewhere.
  # It used to resurface as a nil dereference inside the driver
  # ("NoMethodError: private method `exec' called for nil:NilClass"), which named
  # neither the database nor the reason. This carries both.
  class DatabaseConnectionError < StandardError; end

  # Thread-safe connection pool with round-robin rotation.
  # Connections are created lazily on first use.
  # Every connection stayed lent out for longer than TINA4_DB_POOL_TIMEOUT
  # (ADR-0074). The message names TINA4_DB_POOL, so the fix travels with the
  # failure. A RuntimeError, so existing `rescue RuntimeError` still catches it.
  class DatabasePoolExhausted < RuntimeError; end

  class ConnectionPool
    attr_reader :size

    #: ADR-0074, parity with Python: a borrower waits this long for a connection.
    DEFAULT_TIMEOUT_SECONDS = 30.0

    # Seconds a checkout may wait: TINA4_DB_POOL_TIMEOUT, default 30; 0 or less
    # waits forever (nil).
    def self.timeout_seconds
      raw = ENV["TINA4_DB_POOL_TIMEOUT"].to_s.strip
      return DEFAULT_TIMEOUT_SECONDS if raw.empty?

      seconds = Float(raw, exception: false)
      if seconds.nil?
        Tina4::Log.warning("TINA4_DB_POOL_TIMEOUT=#{raw.inspect} is not a number of seconds - using #{DEFAULT_TIMEOUT_SECONDS}")
        return DEFAULT_TIMEOUT_SECONDS
      end
      seconds <= 0 ? nil : seconds
    end

    # `source:` lends the driver a block returns instead of opening connections -
    # the single-connection mode (pool 0) is a pool of exactly that one driver,
    # LENT like any other (ADR-0074). It used to be shared, so a concurrent
    # request's statement ran inside another request's open transaction and its
    # auto-commit committed that transaction (tina4-nodejs#231). With no factory
    # a discarded driver is kept: there is nothing to reopen it with.
    # `seed:` is a driver already open (the Database's first connection), lent
    # from slot 0; the other slots open only when every open one is lent out.
    # `connect_hooks:` (ADR-0110) run on every driver this pool connects itself.
    def initialize(pool_size, driver_factory:, connection_string:, username: nil, password: nil, source: nil,
                   seed: nil, connect_hooks: [])
      @pool_size = pool_size
      @connect_hooks = connect_hooks
      @driver_factory = driver_factory
      @connection_string = connection_string
      @username = username
      @password = password
      @source = source
      @drivers = Array.new(pool_size)  # nil slots — lazy creation
      @drivers[0] = seed if seed
      @index = 0
      @owners = {}
      @mutex = Mutex.new
      @returned = ConditionVariable.new
    end

    # A lease belongs to one thread until checkin; rotating never exposes a
    # connection with another caller's uncommitted work. When every connection
    # is lent out the borrower WAITS for one to come back, up to
    # TINA4_DB_POOL_TIMEOUT, then raises DatabasePoolExhausted (ADR-0074, parity
    # with Python). A thread's own transaction never waits on itself: inside one,
    # every call reuses the pinned driver without a checkout. `wait: false` is the
    # non-blocking form for peeks.
    # `timeout:` overrides TINA4_DB_POOL_TIMEOUT for one borrower (the
    # readiness probe waits only as long as its deadline allows).
    def checkout(wait: true, timeout: nil)
      timeout = wait ? (timeout || self.class.timeout_seconds) : 0
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @mutex.synchronize do
        loop do
          driver = take_locked
          return driver if driver

          waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          remaining = timeout.nil? ? nil : timeout - waited
          raise exhausted(waited, timeout) if remaining && remaining <= 0

          @returned.wait(@mutex, remaining)
        end
      end
    end

    # Compatibility getter for adapter metadata. It never exposes a leased
    # connection; callers performing driver I/O directly must checkout/checkin.
    def peek
      driver = checkout(wait: false)
      checkin(driver)
      driver
    end

    def checkin(driver, discard: false)
      @mutex.synchronize do
        idx = @drivers.index { |candidate| candidate.equal?(driver) }
        raise ArgumentError, "Driver is not leased by this thread" unless idx && @owners[idx].equal?(Thread.current)
        if discard && @driver_factory
          driver.close rescue nil
          @drivers[idx] = nil
        end
        @owners.delete(idx)
        @returned.signal
      end
    end

    # Close all active connections.
    def close_all
      @mutex.synchronize do
        @drivers.each_with_index do |driver, i|
          if driver
            driver.close rescue nil
            @drivers[i] = nil
          end
        end
        @owners.clear
      end
    end

    # Every connection opened so far (lent or idle).
    def open_drivers
      @mutex.synchronize { @drivers.compact }
    end

    # Number of connections that have been created.
    def active_count
      @mutex.synchronize do
        @drivers.count { |d| !d.nil? }
      end
    end

    def size
      @pool_size
    end

    private

    # A free driver lent to this thread, or nil. Caller holds @mutex.
    # An open, free driver first (round-robin); a new connection only when every
    # open one is lent out - so a pool of 10 serving one request at a time holds
    # one connection, not ten.
    def take_locked
      # The single connection is whatever driver the Database holds now.
      @drivers[0] = @source.call if @source
      @pool_size.times do
        idx = (@index + _1) % @pool_size
        next if @owners.key?(idx) || @drivers[idx].nil?

        @index = (idx + 1) % @pool_size
        @owners[idx] = Thread.current
        return @drivers[idx]
      end
      return nil unless @driver_factory

      idx = @drivers.index(nil)
      return nil unless idx

      driver = @driver_factory.call
      # A factory without a connection string connects (and hooks) for itself.
      if @connection_string
        driver.connect(@connection_string, username: @username, password: @password)
        Tina4::Database.attach_connect_hooks(driver, @connect_hooks)
      end
      @drivers[idx] = driver
      @owners[idx] = Thread.current
      driver
    end

    public

    # In a forked child: never use a driver the parent opened (ADR-0074). Each
    # is LEFT - neutered so freeing it says nothing on the parent's session, and
    # held for the rest of the process - and its slot reopens on first use. The
    # mutex and condition variable start fresh: one held by a thread that did
    # not survive the fork would never be released. `keep: true` keeps the
    # drivers (an in-memory SQLite database exists only in its handle).
    def leave_inherited_connections!(keep: false)
      @mutex = Mutex.new
      @returned = ConditionVariable.new
      @owners = {}
      @index = 0
      return if keep

      @drivers.each_with_index do |driver, idx|
        next unless driver

        Tina4::Database.leave_inherited(driver)
        @drivers[idx] = nil
      end
    end

    private

    def exhausted(waited, timeout)
      DatabasePoolExhausted.new(
        "Database pool exhausted: all #{@pool_size} connection(s) stayed in use for " \
        "#{format('%.1f', waited)}s (TINA4_DB_POOL=#{@driver_factory ? @pool_size : 0}, " \
        "TINA4_DB_POOL_TIMEOUT=#{timeout.nil? ? 'none' : timeout}s). Raise TINA4_DB_POOL, " \
        "commit or roll back long transactions sooner, or raise TINA4_DB_POOL_TIMEOUT."
      )
    end
  end

  class Database
    attr_reader :driver, :driver_name, :connected, :pool

    # Live Database instances, so the request dispatcher can reset the
    # request-scoped query cache on every connection at the start of a request.
    # WeakRefs avoid keeping closed connections (or short-lived script
    # connections) alive — parity with Python's weakref.WeakSet. Guarded by a
    # mutex because connections can be created from multiple threads.
    @instances = []
    @instances_mutex = Mutex.new

    #: ADR-0074: the default pool size, the same in every framework.
    DEFAULT_POOL_SIZE = 10

    #: Drivers a forked child inherited and left: never used, never freed.
    INHERITED_CONNECTIONS = []

    class << self
      # The pool size: explicit pool:, else TINA4_DB_POOL, else 10 (ADR-0074).
      # A negative number is the single connection (as in Python); a value that
      # is not a whole number warns and uses the default.
      def resolve_pool_size(pool)
        return [pool.to_i, 0].max unless pool.nil?

        raw = ENV["TINA4_DB_POOL"].to_s.strip
        return DEFAULT_POOL_SIZE if raw.empty?

        value = Integer(raw, exception: false)
        if value.nil?
          Tina4::Log.warning("TINA4_DB_POOL=#{raw.inspect} is not a whole number - using #{DEFAULT_POOL_SIZE}")
          return DEFAULT_POOL_SIZE
        end
        [value, 0].max
      end

      # Leave a driver a forked child inherited: neuter it so freeing it never
      # speaks on the parent's session (pg's terminate, mysql2's COM_QUIT), then
      # hold it for the rest of the process.
      def leave_inherited(driver)
        driver.leave_after_fork! if driver.respond_to?(:leave_after_fork!)
      rescue StandardError
        nil
      ensure
        INHERITED_CONNECTIONS << driver
      end

      # Process._fork hook, in the child: every live Database leaves the
      # connections it inherited. The registry's mutex may be held by a thread
      # that did not survive the fork, so it starts fresh.
      def after_fork_in_child
        @instances_mutex = Mutex.new
        @instances.each do |ref|
          db = ref.__getobj__
          db.leave_inherited_connections!
        rescue WeakRef::RefError
          next
        end
      end

      # Register a live connection in the class-level WeakRef registry.
      def register_instance(db)
        @instances_mutex.synchronize do
          @instances << WeakRef.new(db)
        end
      end

      # The framework "database" readiness check (ADR-0046 decision D): every
      # open Database in this process answers one non-mutating round trip.
      # Registered when the first Database opens; a closed one is not probed.
      # Raises when one cannot answer, which the registry reports as error.
      def readiness_check
        live = @instances_mutex.synchronize do
          @instances.filter_map do |ref|
            ref.__getobj__
          rescue WeakRef::RefError
            nil
          end
        end
        live.each { |db| db.readiness_probe unless db.readiness_closed? }
        true
      end

      # Clear the request-scoped query cache on every live Database instance.
      #
      # The request dispatcher calls this at the start of each HTTP request so
      # request-scoped caching never serves rows across requests (zero
      # cross-request staleness). Persistent-mode connections are left alone.
      # Dead WeakRefs (closed/GC'd connections) are pruned as we go.
      def reset_request_caches
        @instances_mutex.synchronize do
          @instances.reject! do |ref|
            begin
              inst = ref.__getobj__
              inst.cache_new_request
              false
            rescue WeakRef::RefError, StandardError
              true  # dead reference (or errored) — prune it
            end
          end
        end
      end
    end

    DRIVERS = {
      "sqlite" => "Tina4::Drivers::SqliteDriver",
      "sqlite3" => "Tina4::Drivers::SqliteDriver",
      "postgres" => "Tina4::Drivers::PostgresDriver",
      "postgresql" => "Tina4::Drivers::PostgresDriver",
      "pgsql" => "Tina4::Drivers::PostgresDriver",
      "mysql" => "Tina4::Drivers::MysqlDriver",
      "mssql" => "Tina4::Drivers::MssqlDriver",
      "sqlserver" => "Tina4::Drivers::MssqlDriver",
      "firebird" => "Tina4::Drivers::FirebirdDriver",
      "mongodb" => "Tina4::Drivers::MongodbDriver",
      "mongo" => "Tina4::Drivers::MongodbDriver",
      "odbc" => "Tina4::Drivers::OdbcDriver"
    }.freeze

    # v3.13.12 — strip trailing `;` from user SQL before the framework
    # wraps it with COUNT(*) subqueries or appends LIMIT/OFFSET. Without
    # this, ``"SELECT * FROM t;"`` produces ``"SELECT * FROM t; LIMIT 100
    # OFFSET 0"`` — a syntax error on every engine. Internal semicolons
    # (inside string literals, between meaningful statements) are left
    # alone; drivers reject those if multi-statement isn't supported.
    def self.strip_trailing_semicolons(sql)
      return sql if sql.nil? || sql.empty?
      stripped = sql.rstrip
      while stripped.end_with?(";")
        stripped = stripped[0..-2].rstrip
      end
      stripped
    end

    # Blank out string literals, quoted identifiers and BOTH comment forms so a
    # keyword search sees only real SQL.
    #
    # Blanks are spaces of the SAME LENGTH (newlines preserved), so offsets and
    # line structure still line up with the original — the scrubbed copy is only
    # ever used to LOOK at the SQL, never to execute it.
    #
    # MEASURED 2026-08-01 on a real 150-row SQLite table with the 100-row cap in
    # force. The old detector was
    #   `sql.upcase.split("--")[0].include?("LIMIT")`
    # and each of these returned ALL 150 ROWS instead of 100:
    #
    #   SELECT * FROM t WHERE label != 'LIMIT' ORDER BY id     literal
    #   SELECT * FROM t ORDER BY id -- LIMIT 5                 line comment
    #   SELECT * FROM t ORDER BY id /* LIMIT 5 */              block comment
    #   SELECT id, label AS rate_limit FROM t                  identifier
    #
    # A silently uncapped read of a whole table is the production incident the
    # cap exists to prevent, and an ordinary column name was enough to cause it.
    # Ported from the Python/Node master (same design, same answers).
    def self.scrub_sql_text(sql)
      return sql if sql.nil? || sql.empty?

      out = +""
      i = 0
      n = sql.length
      while i < n
        ch = sql[i]
        nxt = i + 1 < n ? sql[i + 1] : ""

        if ch == "'" || ch == '"'
          quote = ch
          out << " "
          i += 1
          while i < n
            if sql[i] == quote
              # A doubled quote ('' / "") is an ESCAPED quote inside the
              # literal, not its end — blank both and keep going.
              if i + 1 < n && sql[i + 1] == quote
                out << "  "
                i += 2
                next
              end
              out << " "
              i += 1
              break
            end
            out << (sql[i] == "\n" ? "\n" : " ")
            i += 1
          end
          next
        end

        if ch == "-" && nxt == "-"
          while i < n && sql[i] != "\n"
            out << " "
            i += 1
          end
          next
        end

        if ch == "/" && nxt == "*"
          out << "  "
          i += 2
          while i < n && !(sql[i] == "*" && i + 1 < n && sql[i + 1] == "/")
            out << (sql[i] == "\n" ? "\n" : " ")
            i += 1
          end
          if i < n
            out << "  "
            i += 2
          end
          next
        end

        out << ch
        i += 1
      end
      out
    end

    # True when the statement ENDS with its own LIMIT clause.
    #
    # Anchored to the END on purpose: a bare "contains LIMIT" test also matches a
    # LIMIT inside a SUBQUERY, where the OUTER statement still needs its cap.
    # This is tina4-php's SqlNormalizerTrait::hasTrailingLimit regex, ported
    # verbatim so all four frameworks answer identically. It accepts a numeric
    # value, ?/$1/:name/%s placeholders, MySQL's `LIMIT a, b` comma form, and a
    # trailing OFFSET.
    #
    # Literals, quoted identifiers and comments are scrubbed before matching —
    # see .scrub_sql_text for the measured failures that motivate it.
    VALUE_TOKEN = '(?:\d+|\?|\$\d+|:\w+|%s)'
    TRAILING_LIMIT_RE = /
      \bLIMIT\s+#{VALUE_TOKEN}
      (?:\s*,\s*#{VALUE_TOKEN})?
      (?:\s+OFFSET\s+#{VALUE_TOKEN})?
      \s*;?\s*\z
    /ix.freeze

    def self.has_trailing_limit?(sql)
      return false if sql.nil? || sql.empty?
      TRAILING_LIMIT_RE.match?(scrub_sql_text(sql))
    end

    # The pagination value #fetch writes into the SQL text, as an Integer.
    #
    # Every driver's apply_limit interpolates limit and offset into the SQL
    # ("LIMIT n OFFSET m", FIRST/SKIP, OFFSET/FETCH), so whatever reaches it
    # becomes SQL. A String such as "(SELECT ...)" or "0; DROP TABLE t" used to
    # pass straight through. Only a whole number gets through: an Integer, a
    # whole Float/Rational/BigDecimal, or a String of digits. Anything else
    # raises ArgumentError before any SQL is built. nil and false stay "none".
    def self.pagination_integer(value, name)
      case value
      when nil, false then return nil
      when Integer then return value
      when Numeric
        return value.to_i if (!value.respond_to?(:finite?) || value.finite?) && value == value.to_i
      when String
        return value.to_i if value.encoding.ascii_compatible? && value.valid_encoding? &&
                             value.match?(/\A\s*[-+]?\d+\s*\z/)
      end
      raise ArgumentError, "#{name} must be an integer, got #{value.class}: #{value.inspect[0, 40]}"
    end

    # Strip a trailing TOP-LEVEL ORDER BY, for the COUNT probe ONLY.
    #
    # SQL Server rejects an ORDER BY inside a derived table unless TOP/OFFSET/
    # FETCH legalises it (error 1033), so wrapping "... ORDER BY id" in
    # SELECT COUNT(*) FROM (...) failed on MSSQL, the best-effort probe returned
    # nil, and fetch reported the PAGE LENGTH as the total - measured on the lab:
    # 10 for a 10-row page of 22 matching rows. ORDER BY cannot change a count,
    # so the probe drops it; the paginated query keeps it. An ORDER BY nested in
    # a subquery, or one already followed by OFFSET/FETCH/FOR/LIMIT/ROWS, is left
    # alone. Positions are found on the scrubbed text (same length as the
    # original), so an "ORDER BY" inside a literal or comment is never cut.
    # Parity with Python's _strip_trailing_order_by and PHP's
    # SqlNormalizerTrait::stripTrailingOrderBy.
    ORDER_BY_RE = /\bORDER\s+BY\b/i.freeze
    ORDER_TAIL_KEEP_RE = /\b(?:OFFSET|FETCH|FOR|LIMIT|ROWS)\b/i.freeze

    def self.strip_trailing_order_by(sql)
      return sql if sql.nil? || sql.empty?

      scrubbed = scrub_sql_text(sql)
      last_top_level = nil
      scrubbed.to_enum(:scan, ORDER_BY_RE).each do
        pos = Regexp.last_match.begin(0)
        last_top_level = pos if top_level_position?(scrubbed, pos)
      end
      return sql if last_top_level.nil?
      return sql if ORDER_TAIL_KEEP_RE.match?(scrubbed[last_top_level..])

      sql[0...last_top_level].rstrip
    end

    # True when +pos+ sits outside every bracket of the (scrubbed) statement.
    def self.top_level_position?(scrubbed, pos)
      scrubbed[0...pos].count("(") == scrubbed[0...pos].count(")")
    end

    # True when the statement WRITES, even though it may also return rows
    # (issue #133): INSERT/UPDATE/DELETE ... RETURNING, MSSQL's OUTPUT, MERGE,
    # or a Postgres data-modifying CTE (WITH x AS (INSERT ...) SELECT ...).
    #
    # THE CROSS-FRAMEWORK CONTRACT (identical in Python, PHP, Node and Ruby):
    # after string literals, quoted identifiers and comments are scrubbed and
    # leading whitespace/brackets stripped, the statement is a write when its
    # FIRST WORD is one of WRITE_VERBS, or when it starts with WITH and its body
    # holds INSERT, UPDATE, DELETE or MERGE. `WHERE note = 'DELETE'` stays a
    # read because the literal is scrubbed first; a locking read
    # (`SELECT ... FOR UPDATE`) starts with SELECT and stays a read. Erring
    # towards "write" is the safe direction: a misread read is merely committed.
    #
    # #fetch / #fetch_one run a write exactly once, as written - no COUNT probe,
    # no pagination, never cached - and commit it like #execute outside an
    # explicit transaction, so the caller is never handed the id of a row that
    # does not persist.
    WRITE_VERBS = %w[INSERT UPDATE DELETE MERGE UPSERT REPLACE].freeze
    CTE_WRITE_RE = /\b(INSERT|UPDATE|DELETE|MERGE)\b/i.freeze

    def self.write_statement?(sql)
      scrubbed = scrub_sql_text(sql.to_s).sub(/\A[\s(]+/, "")
      verb = scrubbed[/\A[A-Za-z]+/].to_s.upcase
      return true if WRITE_VERBS.include?(verb)

      verb == "WITH" && CTE_WRITE_RE.match?(scrubbed)
    end

    # True when the statement produces rows (the #execute contract): after
    # literals and comments are scrubbed, it starts with SELECT, WITH, VALUES,
    # CALL, EXEC or EXECUTE, or it is a write (.write_statement?) carrying
    # RETURNING or MSSQL's OUTPUT. A data-modifying CTE starts with WITH, so it
    # is included. SELECT ... INTO (a table-creating write) is a known edge: it
    # returns an empty row set.
    ROW_LEAD_VERBS = %w[SELECT WITH VALUES CALL EXEC EXECUTE].freeze
    RETURNING_CLAUSE_RE = /\b(?:RETURNING|OUTPUT)\b/i.freeze

    def self.returns_rows?(sql)
      scrubbed = scrub_sql_text(sql.to_s).sub(/\A[\s(]+/, "")
      verb = scrubbed[/\A[A-Za-z]+/].to_s.upcase
      return true if ROW_LEAD_VERBS.include?(verb)

      write_statement?(sql) && RETURNING_CLAUSE_RE.match?(scrubbed)
    end

    # Static factory — cross-framework consistency: Database.create(url)
    def self.create(url, username: "", password: "", pool: nil)
      new(url, username: username.empty? ? nil : username,
               password: password.empty? ? nil : password,
               pool: pool)
    end

    # Construct a Database from environment variables.
    # Returns nil if the named env var is not set.
    def self.from_env(env_key: "TINA4_DATABASE_URL", pool: nil)
      url = ENV[env_key]
      return nil if url.nil? || url.strip.empty?

      new(url,
          username: ENV["TINA4_DATABASE_USERNAME"],
          password: ENV["TINA4_DATABASE_PASSWORD"],
          pool: pool)
    end

    # Open a database connection — convention name matching SQLAlchemy
    # engine.connect() and the cross-framework Database.get_connection()
    # surface shipped in 3.13.x.
    #
    # The first argument may be either a URL (containing `://` or `sqlite:`)
    # or an env-var name. Falls back to in-memory SQLite when no URL
    # resolves — matches Python tina4_python's default behaviour.
    #
    #   db = Tina4::Database.get_connection                     # from TINA4_DATABASE_URL
    #   db = Tina4::Database.get_connection("sqlite::memory:")  # explicit URL
    #   db = Tina4::Database.get_connection("postgres://...", username: "u", password: "p")
    def self.get_connection(url_or_env_key = "TINA4_DATABASE_URL", username: nil, password: nil, pool: nil)
      if url_or_env_key.include?("://") || url_or_env_key.start_with?("sqlite:")
        return new(url_or_env_key, username: username, password: password, pool: pool)
      end

      db = from_env(env_key: url_or_env_key, pool: pool)
      return db if db

      # Fallback: in-memory SQLite — matches Python parity.
      new("sqlite::memory:", username: username, password: password, pool: pool)
    end

    def initialize(connection_string = nil, username: nil, password: nil, driver_name: nil, pool: nil)
      @connection_string = connection_string || ENV["TINA4_DATABASE_URL"]
      @username = username || ENV["TINA4_DATABASE_USERNAME"]
      @password = password || ENV["TINA4_DATABASE_PASSWORD"]
      @driver_name = driver_name || detect_driver(@connection_string)
      # ADR-0074: pool: > TINA4_DB_POOL > 10. 0 is the single connection, lent
      # to one thread at a time; N > 0 opens up to N, only as concurrency needs.
      @pool_size = self.class.resolve_pool_size(pool)
      @pool_size = 0 if single_connection_only?
      @connected = false
      # Connect hooks (ADR-0110), shared with every driver this database opens.
      @connect_hooks = []
      # Set by #connect when connecting fails; re-raised with context by
      # #current_driver so the first real call says what went wrong.
      @connect_error = nil

      # Per-instance thread-local key for the transaction adapter pin.
      # Without this pin, every Database method call rotates to a different
      # pooled connection. Inside a transaction this silently breaks atomicity:
      # start_transaction begins on adapter A, executes autocommit on B/C, and
      # commit/rollback land on D — a no-op. start_transaction sets the pin,
      # commit/rollback clear it. While pinned, current_driver returns the same
      # driver for every call so the whole transaction runs on one connection.
      @tx_pin_key = :"tina4_pinned_adapter_#{object_id}"
      @operation_driver_key = :"tina4_operation_adapter_#{object_id}"
      # Per-thread nested-transaction depth counter (DB-contract C, v3.13.37).
      # A second start_transaction on a thread that already holds the pin is a
      # double-begin: most engines silently commit or no-op the inner BEGIN,
      # leaving the connection mid-transaction. We warn + increment depth instead
      # of re-beginning; the inner commit just decrements; the outer commit/any
      # rollback releases the pin.
      @tx_depth_key = :"tina4_tx_depth_#{object_id}"

      # Query cache. One store, two layers (parity with Python connection.py).
      # BOTH layers are OPT-IN — the DEFAULT is OFF.
      #
      # A request-scoped cache that defaults ON is a footgun: a SELECT MAX(id)
      # (or generator read) right before an INSERT in the SAME request returns a
      # cached pre-write value → duplicate primary keys, and any read-after-write
      # in one request shows stale state. So both layers default OFF:
      #   • request-scoped (opt-in, TINA4_AUTO_CACHING=true) — dedupes identical
      #     SELECTs to protect the DB from rapid repeat reads on read-heavy
      #     endpoints. Cleared at the START of every HTTP request (so it never
      #     serves rows across requests) AND on any write, with a short safety
      #     TTL (5s) for non-request contexts (scripts/workers).
      #   • persistent (opt-in, TINA4_DB_CACHE=true) — cross-request TTL cache
      #     that is NOT cleared per request; entries expire by TINA4_DB_CACHE_TTL.
      @cache_persistent = truthy?(ENV["TINA4_DB_CACHE"])
      # Default OFF; honour the same truthy semantics the framework uses
      # (mirrors Python's is_truthy(get("TINA4_AUTO_CACHING", "false"))).
      @cache_request_scoped = truthy?(ENV["TINA4_AUTO_CACHING"] || "false")
      @cache_enabled = @cache_persistent || @cache_request_scoped
      @cache_ttl = if @cache_persistent
                     (ENV["TINA4_DB_CACHE_TTL"] || "30").to_i
                   else
                     (ENV["TINA4_AUTO_CACHING_TTL"] || "5").to_i
                   end
      @query_cache = {}  # key => { expires_at:, value: }
      @cache_hits = 0
      @cache_misses = 0
      @cache_mutex = Mutex.new

      # Persistent mode may route through the unified CacheBackend (redis/
      # valkey/memcached/mongodb/database via TINA4_DB_CACHE_BACKEND) so
      # multiple instances can share one cache with global write-invalidation.
      # Request-scoped mode always stays in-process (the @query_cache dict).
      # The DatabaseResult is serialized to a JSON-friendly Hash before storing
      # and reconstructed on read so shared backends work cross-instance.
      @cache_backend = nil
      if @cache_persistent
        begin
          @cache_backend = Tina4::CacheBackends.create_backend(
            backend: ENV["TINA4_DB_CACHE_BACKEND"] || "memory",
            url: ENV["TINA4_DB_CACHE_URL"],
            max_entries: 1000
          )
        rescue StandardError
          @cache_backend = nil # fall back to the in-process dict
        end
      end

      # Autocommit is ON by default — parity with Python/PHP/Node. A standalone
      # write (execute/insert/update/delete made OUTSIDE an explicit
      # start_transaction()/commit() block) commits on its own connection before
      # returning, so a write actually persists. An UNSET TINA4_AUTOCOMMIT is
      # treated as TRUE; set TINA4_AUTOCOMMIT=false for strict manual mode (every
      # write needs an explicit commit). Inside an explicit transaction the
      # framework-issued commit is suppressed (gated on the thread tx-pin), so
      # explicit transactions stay atomic. Mirrors Python's
      # DatabaseAdapter._autocommit ("true"/"1"/"yes", default "true").
      @autocommit = truthy?(ENV.fetch("TINA4_AUTOCOMMIT", "true"))

      # Register this connection so Tina4::Database.reset_request_caches can
      # clear its request-scoped entries at the start of every HTTP request.
      Tina4::Database.register_instance(self)

      # ADR-0046 decision D: an opened database is an ACTIVATED dependency, so
      # it gates readiness by default. close takes it out of the probe;
      # Tina4::Readiness.unregister("database") downgrades it for good.
      @readiness_closed = false
      Tina4::Readiness.register_framework("database", Tina4::Database.method(:readiness_check))

      if @pool_size > 0
        # Pooled mode. The first connection opens now, exactly as the single
        # mode's does (it names the target in the log and surfaces a connect
        # failure); the rest open only when every open one is lent out.
        @driver = create_driver
        connect
        @pool = ConnectionPool.new(
          @pool_size,
          driver_factory: method(:open_pooled_driver),
          connection_string: nil, # the factory connects and attaches the hooks
          seed: (@connect_error ? nil : @driver),
          connect_hooks: @connect_hooks
        )
      else
        # Single-connection mode: one driver, lent exclusively (ADR-0074).
        @pool = nil
        @driver = create_driver
        connect
        @single_lease = ConnectionPool.new(1, driver_factory: nil, connection_string: nil, source: -> { @driver })
      end
    end

    def connect
      @driver.connect(driver_connection_string, username: @username, password: @password)
      Tina4::Database.attach_connect_hooks(@driver, @connect_hooks)
      @connected = true
      @closed = false

      # Push the resolved autocommit setting down to the driver when it exposes a
      # native toggle (default ON — see @autocommit in #initialize). The
      # framework-level commit in #autocommit_standalone_write covers drivers
      # that have no native setter.
      @driver.autocommit = @autocommit if driver_implements?(@driver, :autocommit=)

      # The ONE "connected" line for this database: it names the target (no
      # credentials), so Tina4.setup_database no longer repeats it at boot.
      target = Tina4::DatabaseUrl.without_credentials(@connection_string)
      Tina4::Log.info("Database connected: #{target.empty? ? @driver_name : target}")
      @connect_error = nil
    rescue => e
      Tina4::Log.error("Database connection failed: #{scrub_connection_string(e.message)}")
      @connected = false
      # REMEMBER the cause. Logging alone is not enough: the driver's own
      # connection stays nil, so the next call used to die inside the driver as
      #   NoMethodError: private method `exec' called for nil:NilClass
      # which names neither the database it failed to reach nor why. That cost
      # real debugging time when a missing test database looked like a driver
      # bug. current_driver re-raises this with context instead.
      #
      # Boot still does NOT crash on an unreachable database (deliberate, and
      # the same log-loud-then-degrade policy the session backends use) - the
      # error surfaces at the first actual USE.
      @connect_error = e
    end

    def close
      @readiness_closed = true
      if @pool
        @closed = true
        @pool.close_all
      elsif @driver && @connected
        @driver.close
      end
      @connected = false
    end

    # Whether close took this database out of the readiness probe.
    def readiness_closed?
      @readiness_closed == true
    end

    # One non-mutating round trip on a borrowed connection (ADR-0046); raises
    # when the database cannot answer. Inside a readiness check the borrow, any
    # connect it causes and (where the driver allows) the statement are bounded
    # by the readiness deadline. A connection that fails the probe is retired
    # rather than returned, so the next borrower opens a fresh one.
    def readiness_probe
      raise Tina4::DatabaseConnectionError, connect_error_message if @connect_error

      raise_if_closed
      reopen_after_fork unless @pool
      deadline = Tina4::Readiness.deadline
      wait = deadline && [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.001].max
      driver = lender.checkout(timeout: wait)
      passed = false
      begin
        driver.readiness_probe(deadline)
        passed = true
      ensure
        lender.checkin(driver, discard: !passed)
      end
    end

    # Get the current driver — from pool (round-robin) or single connection.
    #
    # Inside a transaction, all calls must land on the SAME driver — otherwise
    # start_transaction, execute, and commit each rotate to a different pooled
    # connection and the transaction is meaningless. start_transaction pins
    # the driver to the calling thread; commit/rollback release it.
    def current_driver
      pinned = Thread.current[@tx_pin_key]
      return pinned if pinned
      active = Thread.current[@operation_driver_key]
      return active if active

      # Fail with the REAL reason, at the point of use. Without this the caller
      # gets a nil dereference from deep inside the driver and has to guess.
      raise Tina4::DatabaseConnectionError, connect_error_message if @connect_error
      raise_if_closed

      if @pool
        @pool.peek
      else
        reopen_after_fork
        @driver
      end
    end

    # A message that says which database, on which driver, and why - the three
    # things the old nil-dereference told you nothing about.
    def connect_error_message
      target = safe_connection_target
      "Database not connected (#{@driver_name}#{target.empty? ? '' : " -> #{target}"}): " \
        "#{@connect_error.class}: #{scrub_connection_string(@connect_error.message)}"
    end

    # The driver's message with the raw connection string taken out. libpq quotes
    # a scheme-less value whole as the host it could not resolve -
    #   could not translate host name "postgres//u:pass@h/app" to address
    # - password included.
    #
    # GHSA-h2mr-m3v3-cq8c: a driver can also quote a PART of the value (libpq
    # splits a conninfo on whitespace; the mongo gem quotes "the database name"
    # after a "/"), which a whole-string replace never finds, and it is handed
    # the percent-encoded #driver_connection_string, not the raw value. Both
    # forms, and the password itself, go through the shared primitive.
    def scrub_connection_string(text)
      raw = @connection_string.to_s
      return text.to_s if raw.empty?

      replacement = Tina4::DatabaseUrl.redact(raw)
      out = Tina4::DatabaseUrl.scrub_message(text, raw, replacement)
      driver_url = driver_connection_string
      driver_url == raw ? out : Tina4::DatabaseUrl.scrub_message(out, driver_url, replacement)
    end
    private :scrub_connection_string

    # The value a DRIVER is handed: the configured one with its userinfo
    # percent-encoded (GHSA-h2mr-m3v3-cq8c). Drivers re-parse the URL
    # themselves, and libpq, the mongo gem and URI.parse all cut a userinfo at
    # the first "/" or "@" - so `postgres://u:a/b@h/db`, which the framework
    # parses as password "a/b", reached the driver as host "u", port "a" and
    # came back in its error message. Unchanged when nothing needs encoding.
    def driver_connection_string
      Tina4::DatabaseUrl.driver_url(@connection_string)
    end
    private :driver_connection_string

    # inspect lands in consoles, backtraces and error pages. The default one
    # dumps @connection_string and @password.
    def inspect
      "#<Tina4::Database #{@driver_name} #{safe_connection_target}>"
    end

    # The connection string with any password stripped, so a raised error can name
    # the target without leaking a credential into a log or an HTTP 500 body.
    #
    # This used to carry its own regex, which was a SECOND redaction
    # implementation next to DatabaseUrl#to_safe_string - and it leaked on two
    # shapes, both measured 2026-08-02:
    #   postgres://u:p@ss@h:5432/db  ->  postgres://u:***@ss@h:5432/db
    #     because `([^:/@]+):[^@]*@` stops at the FIRST "@", so the tail of a
    #     password containing an unencoded "@" survived into the message.
    #   odbc:///DRIVER=...;PWD=<secret>  ->  returned VERBATIM, straight into
    #     DatabaseConnectionError.
    # There is now ONE redaction primitive. Do not add a second.
    def safe_connection_target
      Tina4::DatabaseUrl.redact(@connection_string)
    end

    # ── Query Cache ──────────────────────────────────────────────

    def cache_stats
      if @cache_backend
        bs = @cache_backend.stats
        return {
          enabled: @cache_enabled,
          mode: cache_mode,
          hits: @cache_hits,
          misses: @cache_misses,
          size: bs[:size],
          backend: bs[:backend] || @cache_backend.name,
          ttl: @cache_ttl
        }
      end

      @cache_mutex.synchronize do
        {
          enabled: @cache_enabled,
          mode: cache_mode,
          hits: @cache_hits,
          misses: @cache_misses,
          size: @query_cache.size,
          backend: "memory",
          ttl: @cache_ttl
        }
      end
    end

    def cache_clear
      @cache_backend.clear if @cache_backend
      @cache_mutex.synchronize do
        @query_cache.clear
        @cache_hits = 0
        @cache_misses = 0
      end
    end

    # Clear the request-scoped query cache at the start of an HTTP request.
    #
    # No-op in persistent mode (TINA4_DB_CACHE=true) so cross-request entries
    # survive up to their TTL. Cumulative hit/miss counters are preserved.
    def cache_new_request
      return unless @cache_request_scoped && !@cache_persistent

      @cache_mutex.synchronize { @query_cache.clear }
    end

    # Fetch rows and return the records array directly.
    #
    # Symmetric with fetch_one. Cross-framework parity with Python
    # db.fetch_all() / PHP $db->fetchAll() / Node db.fetchAll().
    #
    #   rows = db.fetch_all("SELECT * FROM users WHERE active = ?", [1])
    #   rows.each { |row| puts row["name"] }
    #
    # Returns [] (not nil) when no rows match.
    #
    # v3.13.12: default `limit` is **nil** (no truncation) — the method
    # name says fetch_all, so it returns all matching rows. Pre-v3.13.12
    # silently truncated to 100. Pass an explicit `limit:` to cap.
    #
    # Pass `no_cache: true` to bypass the query cache for this call (see #fetch).
    def fetch_all(sql, params = [], limit: nil, offset: nil, no_cache: false)
      fetch(sql, params, limit: limit, offset: offset, no_cache: no_cache).records
    end

    # Fetch rows with pagination, returning a DatabaseResult.
    #
    # FAILS LOUD (v3.13.37, DB-contract A): a SQL error in the main query
    # propagates — a typo'd / bad SELECT RAISES, it never silently returns an
    # empty result. The cause is captured on @last_error / #get_error before the
    # re-raise (parity with #execute and the Python master), so the public API
    # can read why it failed even for engines whose driver doesn't expose its
    # own last_error. Because the raise happens BEFORE cache_set is reached, a
    # buried failure is never written into the query cache.
    #
    # Pass `no_cache: true` to bypass the query cache entirely for this single
    # call — no lookup, no store — and run the query directly against the
    # driver. Works for both the request-scoped auto-cache and the persistent
    # DB cache. The default `false` preserves the cached behaviour. Parity with
    # Python db.fetch(no_cache=) / PHP / Node.
    def fetch(sql, params = [], limit: 100, offset: nil, no_cache: false)
      limit = Tina4::Database.pagination_integer(limit, "limit")
      offset = Tina4::Database.pagination_integer(offset, "offset") || 0
      drv = current_driver

      # v3.13.12: strip trailing `;` so the driver's apply_limit
      # (which appends "LIMIT N OFFSET M") doesn't produce
      # "SELECT * FROM t; LIMIT 100 OFFSET 0" — a syntax error
      # on every engine. Also helps any COUNT(*) FROM (sql)
      # subqueries downstream survive a user-supplied semicolon.
      sql = Tina4::Database.strip_trailing_semicolons(sql)

      # Issue #133: a write that returns rows is a WRITE - run it once, as
      # written (no pagination, no count probe, no cache), and commit it like
      # #execute outside an explicit transaction.
      return fetch_write(drv, sql, params) if Tina4::Database.write_statement?(sql)

      effective_sql = sql
      # Skip appending LIMIT if the statement already ENDS with its own.
      #
      # .has_trailing_limit? scrubs literals/identifiers/comments and anchors to
      # the end. The old test was `sql.upcase.split("--")[0].include?("LIMIT")`,
      # so `WHERE label != 'LIMIT'`, a `/* LIMIT 5 */` comment, or a column named
      # rate_limit all read as "the caller supplied their own" and the cap was
      # silently dropped — a full-table read (MEASURED: 150 of 150 rows).
      has_limit = Tina4::Database.has_trailing_limit?(sql)
      applied_limit = 0
      # `limit: 0` means "no cap, give me everything" - the same reading as the
      # Python master's `limit <= 0`. Ruby treats 0 as TRUTHY, so this used to
      # fall through and append a literal `LIMIT 0`, returning ZERO rows where
      # Python returned all of them for the identical call. fetch_all passes nil
      # and was never affected, which is why it went unnoticed.
      limit = nil if limit.is_a?(Numeric) && limit <= 0
      if limit && !has_limit
        effective_sql = drv.apply_limit(effective_sql, limit, offset)
        applied_limit = limit
      end

      # COUNT PROBE: `count` is the TRUE total for the filter, not the number of
      # rows this page returned.
      #
      # Ruby and Node used to populate count with records.length while Python
      # and PHP populated it from a probe, so `db.fetch(sql).count` answered 20
      # here and 250 there for one query against one table - and every paginated
      # response built on it under-reported. MEASURED 2026-08-05 on a 250-row
      # table read with limit=20: Ruby reported total 20 and 1 page against
      # Python's 250 and 13.
      #
      # Only probed when WE appended the pagination. If no limit was applied
      # (fetch_all, or the caller supplied their own LIMIT) the rows returned
      # ARE the whole answer for this SQL, so records.length is already the true
      # total and a second round-trip would buy nothing.
      total = nil
      if applied_limit.positive?
        total = count_probe(drv, sql, params)
      end

      if @cache_enabled && !no_cache
        key = cache_key(effective_sql, params)
        cached = cache_get(key)
        if cached
          @cache_mutex.synchronize { @cache_hits += 1 }
          return cached
        end
        # fetch_direct RAISES on a SQL error (and captures @last_error), so a
        # failed read never reaches cache_set below — we never cache an empty
        # result produced by a buried failure.
        result = fetch_direct(drv, effective_sql, params, limit: applied_limit, offset: offset, total: total)
        cache_set(key, result)
        @cache_mutex.synchronize { @cache_misses += 1 }
        return result
      end

      fetch_direct(drv, effective_sql, params, limit: applied_limit, offset: offset, total: total)
    end

    # Fetch a single row (or nil).
    #
    # FAILS LOUD (v3.13.37, DB-contract A): a SQL error RAISES and populates
    # @last_error / #get_error the same way #execute and #fetch do — pre-fix
    # fetch_one ran the query through #fetch but did not separately guarantee the
    # error capture, and a buried failure could be cached as nil. It now routes
    # the uncached path through fetch_one_direct (capture + re-raise) and, on the
    # cached path, only ever stores a value produced by a SUCCESSFUL read.
    #
    # Pass `no_cache: true` to bypass the query cache entirely for this call —
    # no lookup, no store — running the query directly. The `no_cache` flag is
    # propagated to the inner read so the request-scoped/persistent cache is
    # never populated either. Default `false` preserves cached behaviour.
    def fetch_one(sql, params = [], no_cache: false)
      sql = Tina4::Database.strip_trailing_semicolons(sql)
      # Issue #133: INSERT/UPDATE/DELETE ... RETURNING through fetch_one is a
      # write - commit it like #execute (never cached), see .write_statement?.
      return fetch_write(current_driver, sql, params).records.first if Tina4::Database.write_statement?(sql)

      if @cache_enabled && !no_cache
        key = cache_key(sql + ":ONE", params)
        cached = cache_get(key)
        if cached
          @cache_mutex.synchronize { @cache_hits += 1 }
          return cached
        end
        # Raises (and captures @last_error) BEFORE cache_set, so a failed read
        # is never cached as nil.
        value = fetch_one_direct(sql, params)
        cache_set(key, value)
        @cache_mutex.synchronize { @cache_misses += 1 }
        return value
      end

      fetch_one_direct(sql, params)
    end

    # tina4: ADR-0069 - a data or filter-map KEY becomes a bare column name in
    # the SQL these helpers build, so it must be a plain identifier (letters,
    # digits, underscore, dollar; not starting with a digit). Anything else is
    # refused before any SQL. Valid names are emitted exactly as before.
    PLAIN_COLUMN_NAME = /\A[A-Za-z_][A-Za-z0-9_$]*\z/.freeze

    def check_column_names!(keys)
      keys.each do |key|
        raise ArgumentError, "Invalid column name '#{key}'" unless key.to_s.match?(PLAIN_COLUMN_NAME)
      end
    end
    private :check_column_names!

    def insert(table, data)
      if data.is_a?(Array)
        data.each { |row| check_column_names!(row.keys) }
      else
        check_column_names!(data.keys)
      end
      cache_invalidate if @cache_enabled
      drv = current_driver

      # List of hashes — batch insert.
      #
      # Cross-framework parity (mirrors the Python master's DatabaseAdapter.insert
      # → execute_many): build ONE parameterised INSERT and run it once per row
      # inside a SINGLE transaction on a SINGLE connection (see #execute_many),
      # then report a DatabaseResult whose affected_rows == the number of rows
      # (deterministic — the batch is all-or-raise) and a sensible last_id read
      # from that same connection. The per-driver #insert overrides (e.g.
      # PostgreSQL's INSERT ... RETURNING *) call data.keys, so they only ever
      # see a single Hash — the Array is intercepted here and never reaches them,
      # which is exactly the crash Python hit when a list fell through to a
      # keys-only override.
      if data.is_a?(Array)
        return Tina4::DatabaseResult.new([], affected_rows: 0, last_id: nil) if data.empty?
        keys = data.first.keys.map(&:to_s)
        placeholders = drv.placeholders(keys.length)
        sql = "INSERT INTO #{table} (#{keys.join(', ')}) VALUES (#{placeholders})"
        params_list = data.map { |row| keys.map { |k| row[k.to_sym] || row[k] } }
        return execute_many(sql, params_list)
      end

      # Issue #256: a driver that can surface the ACTUAL generated primary key
      # (PostgreSQL, via INSERT ... RETURNING *) owns its own insert so a UUID
      # PK comes back as the real 36-char string and a SERIAL PK as the integer
      # — instead of probing a session sequence (lastval()) that returns nil or
      # a stale wrong id for a UUID table. Other engines (SQLite/MySQL/MSSQL/
      # Firebird) keep the generic build-then-last_insert_id path below.
      if driver_implements?(drv, :insert)
        result = drv.insert(table, data)
        autocommit_standalone_write(drv)
        # A driver that owns its insert (PostgreSQL, via RETURNING *) returns a
        # Hash { success:, last_id: }; normalise it to a DatabaseResult so every
        # engine returns the same write-result shape (parity with Python master).
        last_id = result.is_a?(Hash) ? result[:last_id] : drv.last_insert_id
        return Tina4::DatabaseResult.new([], affected_rows: write_affected(drv, 1), last_id: last_id)
      end

      columns = data.keys.map(&:to_s)
      placeholders = drv.placeholders(columns.length)
      sql = "INSERT INTO #{table} (#{columns.join(', ')}) VALUES (#{placeholders})"
      drv.execute(sql, data.values)
      last_id = drv.last_insert_id
      autocommit_standalone_write(drv)
      Tina4::DatabaseResult.new([], affected_rows: write_affected(drv, 1), last_id: last_id)
    end

    # Rows a write affected, read from the driver where it exposes a count
    # (SQLite: connection.changes), else a best-effort default (1 for a single
    # insert). Mirrors the Python master + PHP, whose write DatabaseResult carries
    # affected_rows/affectedRows; best-effort on drivers without a native count.
    def write_affected(drv, default = 0)
      driver_implements?(drv, :affected_rows) ? drv.affected_rows.to_i : default
    end
    private :write_affected

    # The table's primary-key columns, introspected once and cached.
    #
    # Returns an ARRAY because a primary key may span several columns. A
    # composite key is still one primary key; it just has more than one column.
    # Returns [] when the table has no primary key or cannot be introspected.
    #
    # Uses the cross-engine columns() contract (v3.13.14, #48), which reports
    # :primary_key per column on every driver.
    def primary_key(table)
      @pk_cache ||= {}
      unless @pk_cache.key?(table)
        @pk_cache[table] = begin
          pk_columns = columns(table).select { |c| c[:primary_key] }
          # ADR-0044 amendment: sort by primary_key_position so a composite
          # PRIMARY KEY (b, a) returns ["b", "a"] (declared key order), not
          # table-column order. A column with no reported position sorts last.
          pk_columns.sort_by! { |c| [c[:primary_key_position].nil? ? 1 : 0, c[:primary_key_position] || 0] }
          pk_columns.map { |c| c[:name].to_s }
        rescue StandardError
          []
        end
      end
      @pk_cache[table]
    end

    # Normalise a filter to [sql, params], accepting a Hash or a String.
    def as_where(filter, params)
      return ["", []] if filter.nil?

      if filter.is_a?(Hash)
        return ["", []] if filter.empty?

        check_column_names!(filter.keys)
        drv = current_driver
        [filter.keys.map { |k| "#{k} = #{drv.placeholder}" }.join(" AND "), filter.values]
      else
        [filter.to_s, Array(params)]
      end
    end
    private :as_where

    # Update rows. A write with no filter is an error, not a full-table write.
    #
    # With no explicit filter the primary key is taken out of `data` and used as
    # the WHERE clause. With neither a filter nor a primary key in `data` this
    # raises rather than overwriting every row (audit feature 4, P1).
    def update(table, data, filter = {}, params = nil)
      check_column_names!(data.keys)
      where_sql, where_params = as_where(filter, params)
      data = data.dup

      if where_sql.empty?
        pk_columns = primary_key(table)
        # Resolve each key column to whichever form the caller used - String or
        # Symbol, and in whatever CASE they typed; nil marks one that is absent.
        #
        # The engines disagree about identifier case BY DESIGN and always will:
        # Firebird folds an unquoted identifier to UPPER, PostgreSQL folds it to
        # LOWER, MySQL and SQLite preserve what was typed. Introspection hands
        # back the ENGINE's spelling while `data` carries the caller's, so an
        # exact match failed on whichever engine folds the other way. That is a
        # case-sensitivity bug, not a Firebird quirk - Firebird merely made it
        # visible first, because the shared write-path contract writes lower-case
        # keys and Firebird reports upper-case ones.
        #
        # Deliberately does NOT downcase what introspection returns: that would
        # special-case one engine and break a genuinely quoted mixed-case table.
        # The WHERE below is still built from the ENGINE's column name (pk_columns);
        # only the VALUE is looked up by the caller's key.
        pk_keys = pk_columns.map do |col|
          folded = col.to_s.downcase
          matches = data.keys.select { |k| k.to_s.downcase == folded }
          if matches.length > 1
            # Ambiguity is refused, never guessed - choosing wrong here writes
            # the WHERE clause of an UPDATE.
            raise ArgumentError,
                  "update was given more than one key for the primary-key column " \
                  "#{col.inspect}: #{matches.map(&:to_s).sort.inspect} " \
                  "(table=#{table.inspect}). These differ only by case, so which one " \
                  "identifies the row is ambiguous - pass exactly one, or pass an " \
                  "explicit filter."
          end
          matches.first
        end
        missing = pk_columns.each_with_index.reject { |_, i| pk_keys[i] }.map(&:first)

        if pk_columns.empty? || !missing.empty?
          raise ArgumentError,
                "update requires a filter or the complete primary key in the data; " \
                "pass a filter explicitly to update multiple rows " \
                "(table=#{table.inspect}, primary key=#{pk_columns.inspect}, " \
                "missing from data=#{missing.inspect}). " \
                "To empty a table use truncate(#{table.inspect})."
        end

        # EVERY key column goes into the WHERE. A composite key built from only
        # its first column would match every row sharing that value - the
        # data-loss bug this method exists to prevent, reintroduced.
        where_params = pk_keys.map { |k| data.delete(k) }
        if data.empty?
          raise ArgumentError,
                "update was given only the primary key #{pk_columns.inspect} and no " \
                "columns to set (table=#{table.inspect})"
        end

        where_sql = pk_columns.map { |c| "#{c} = #{current_driver.placeholder}" }.join(" AND ")
      end

      cache_invalidate if @cache_enabled
      drv = current_driver
      set_parts = data.keys.map { |k| "#{k} = #{drv.placeholder}" }
      sql = "UPDATE #{table} SET #{set_parts.join(', ')} WHERE #{where_sql}"
      drv.execute(sql, data.values + where_params)
      autocommit_standalone_write(drv)
      Tina4::DatabaseResult.new([], affected_rows: write_affected(drv), last_id: nil)
    end

    # Delete rows. A filterless delete raises; use truncate() to empty a table.
    def delete(table, filter = {}, params = nil)
      # List of hashes — delete each row (every key checked before the first delete)
      if filter.is_a?(Array)
        filter.each { |row| check_column_names!(row.keys) if row.is_a?(Hash) }
        total = 0
        filter.each { |row| total += delete(table, row).affected_rows }
        return Tina4::DatabaseResult.new([], affected_rows: total, last_id: nil)
      end

      where_sql, where_params = as_where(filter, params)
      if where_sql.empty?
        raise ArgumentError,
              "delete requires a filter (table=#{table.inspect}). " \
              "To remove every row use truncate(#{table.inspect})."
      end

      cache_invalidate if @cache_enabled
      drv = current_driver
      drv.execute("DELETE FROM #{table} WHERE #{where_sql}", where_params)
      autocommit_standalone_write(drv)
      Tina4::DatabaseResult.new([], affected_rows: write_affected(drv), last_id: nil)
    end

    # Remove every row. The explicit spelling of a whole-table delete.
    def truncate(table)
      cache_invalidate if @cache_enabled
      drv = current_driver
      drv.execute("DELETE FROM #{table} WHERE 1 = 1", [])
      autocommit_standalone_write(drv)
      Tina4::DatabaseResult.new([], affected_rows: write_affected(drv), last_id: nil)
    end

    # Return the last execute() error message, or nil.
    def get_error
      @last_error
    end

    # Return the last insert ID from execute() or insert().
    def get_last_id
      current_driver.last_insert_id
    rescue
      nil
    end

    # Return the normalised engine name for this connection.
    #
    # Cross-framework parity with Python/PHP/Node ``get_database_type()``.
    # ORM.create_table needs this to emit engine-correct DDL (SERIAL vs
    # AUTOINCREMENT, BOOLEAN vs INTEGER, TIMESTAMP vs DATETIME). Returns the
    # resolved driver key ("postgres", "mysql", "mssql", "firebird",
    # "sqlite", ...) — the same alias-normalised value used to pick the
    # driver class, so callers don't have to re-parse the connection string.
    def get_database_type
      @driver_name
    end

    # Execute a write statement. FAILS LOUD — raises on a SQL error.
    #
    # On a SQL error (bad SQL, constraint violation, dead/aborted connection,
    # missing driver) the cause is captured on @last_error / #get_error AND the
    # error is re-raised — execute() never silently returns false on failure.
    # Almost no caller checks a boolean after every write, so the old
    # swallow-and-return-false behaviour turned a failed INSERT/UPDATE/DELETE
    # into a silent partial-write footgun. This mirrors fetch()/fetch_one(),
    # which already raise, and the Python master (database.execute).
    #
    # ROWS: a statement that produces rows - SELECT, WITH ... SELECT, a write
    # with RETURNING (MSSQL: OUTPUT), CALL/EXEC - returns a Tina4::DatabaseResult
    # carrying them, the SAME type #fetch returns (cross-framework contract,
    # matching PHP). It runs exactly once, as written: no COUNT probe, no
    # LIMIT/OFFSET. A write among them commits like any other write outside an
    # explicit transaction. This used to hand back the DRIVER's raw result (a
    # PG::Result, a Mysql2 result, an Fb::Cursor), and `true` for WITH and
    # OUTPUT. A write that returns no rows still returns true. Never false.
    #
    # Higher-level callers that promise a boolean (ORM save/create_table) wrap
    # this in begin/rescue and return false themselves; the migration runner and
    # dev-admin/MCP DB tools catch the raise and surface it as a failed migration
    # or a clean { error: } payload respectively.
    def execute(sql, params = [])
      cache_invalidate if @cache_enabled
      drv = current_driver
      if Tina4::Database.returns_rows?(sql)
        result = fetch_direct(drv, Tina4::Database.strip_trailing_semicolons(sql), params)
        autocommit_standalone_write(drv) if Tina4::Database.write_statement?(sql)
        return result
      end

      drv.execute(sql, params)
      @last_error = nil
      autocommit_standalone_write(drv)
      true
    rescue => e
      @last_error = e.message
      raise
    end

    # Run one statement once per row in a SINGLE transaction on a SINGLE
    # connection, returning a DatabaseResult.
    #
    # DB-contract / batch-insert parity (mirrors the Python master's
    # execute_many): the WHOLE batch runs on ONE driver — pinned for the
    # duration — so begin/execute*/commit can never scatter across pooled
    # connections (which made affected_rows / last_id non-deterministic). It is
    # all-or-raise (any row raising rolls the whole batch back), so:
    #
    #   * affected_rows is the ROW COUNT, computed deterministically from the
    #     number of supplied rows — NOT read from a driver rowcount. PostgreSQL's
    #     no-RETURNING INSERT reports cmd_tuples correctly, but other engines'
    #     rowcounts after a batch are unreliable, and a follow-up probe (lastval/
    #     SAVEPOINT) can clobber the rowcount, so the count is the supplied length.
    #   * last_id is read from last_insert_id() on the SAME connection AFTER the
    #     batch, so a SERIAL/AUTOINCREMENT table surfaces the last generated id
    #     (nil for engines/tables with no sequence — Firebird, a no-PK table).
    #
    # The pin is set here only when no transaction is already open on the thread
    # (an outer start_transaction already pinned the driver — leave it, and let
    # the outer commit/rollback own the lifecycle). When we pin, we own the
    # begin/commit/rollback; when an outer tx owns the pin, we just run the rows
    # and let the outer transaction commit them.
    def execute_many(sql, params_list = [])
      params_list ||= []
      # ADR-0044 (DBA-B01): empty input is a successful no-op - it opens no
      # transaction, calls no driver, and performs no write.
      if params_list.empty?
        return Tina4::DatabaseResult.new([], affected_rows: 0, last_id: nil, db: self)
      end

      # ADR-0044 (DBA-D02): the facade delegates to the driver's OWN
      # execute_many exactly ONCE - it does not loop execute() itself. Native
      # batching (one multi-row VALUES round-trip instead of one per row: 500
      # rows measured 9848ms on PostgreSQL row-at-a-time against 15.8ms
      # batched - 625x, MySQL 216x, MSSQL 121x) is the DRIVER's job.
      #
      # start_transaction/commit/rollback already correctly nest (depth
      # counter) when called from inside an existing explicit transaction, so
      # this brackets exactly the way a standalone start_transaction +
      # execute + commit sequence would.
      start_transaction
      drv = current_driver # now returns the just-pinned driver
      begin
        raw = drv.execute_many(sql, params_list)
        commit
      rescue => e
        rollback
        @last_error = e.message
        raise e
      end

      # Normalise whatever the driver returned (a Hash {affected_rows:,
      # last_id:} today) into the shared aggregate result. affected_rows is
      # the total ROW count - chunking/native batching must stay invisible.
      affected = raw.is_a?(Hash) ? raw[:affected_rows] : params_list.length
      last_id = raw.is_a?(Hash) ? raw[:last_id] : nil
      last_id ||= begin
        drv.last_insert_id
      rescue StandardError
        nil
      end

      # last_id stays the LAST inserted row's id. MySQL reports the FIRST id of
      # a multi-row INSERT; its DRIVER normalises that at write time (the only
      # place that knows both the first id and the row count), so get_last_id
      # and this result always agree. Normalising here instead would
      # double-apply.
      Tina4::DatabaseResult.new(
        [],
        affected_rows: affected,
        last_id: last_id,
        db: self
      )
    end

    def transaction
      start_transaction
      yield self
      commit
    rescue => e
      rollback if Thread.current[@tx_pin_key]
      raise e
    end

    # Begin a transaction without a block — matches PHP/Python/Node API.
    # Pins the driver to this thread for the whole transaction so executes
    # and the final commit/rollback all run on the same connection.
    #
    # Nested-begin guard (v3.13.37, DB-contract C): a second start_transaction
    # on a thread that already holds the pin is a double-begin — the inner BEGIN
    # silently commits or no-ops on most engines, leaving the connection
    # mid-transaction with the caller none the wiser. We keep a per-thread depth
    # counter and log a clear warning instead of silently re-beginning. The pin
    # stays on the original driver so commit/rollback still land on the right
    # connection.
    def start_transaction
      pinned = Thread.current[@tx_pin_key]
      if pinned
        depth = (Thread.current[@tx_depth_key] || 1)
        Tina4::Log.warning(
          "start_transaction called while a transaction is already open on this " \
          "thread (depth would become #{depth + 1}). Nested transactions are not " \
          "supported — the existing transaction stays open on its pinned " \
          "connection and this nested begin is ignored. Commit or rollback the " \
          "outer transaction first."
        )
        Thread.current[@tx_depth_key] = depth + 1
        return
      end
      drv = Thread.current[@operation_driver_key] || lend_driver
      Thread.current[@tx_pin_key] = drv
      Thread.current[@tx_depth_key] = 1
      begin
        drv.begin_transaction
      rescue
        release_transaction_driver(discard: true)
        raise
      end
    end

    # Commit the current transaction and release the driver pin.
    #
    # FAILS LOUD (v3.13.37, DB-contract C): if the underlying commit raises,
    # capture @last_error and RE-RAISE — never swallow. On failure the
    # transaction pin is RETAINED so the caller's follow-up #rollback lands on
    # the SAME connection (clearing it would leak a dirty connection back into
    # the pool and route the rollback to a different one). The pin is cleared
    # ONLY on a successful commit. An inner commit of an ignored nested begin
    # (depth > 1) just decrements the depth and returns — the outer commit is
    # the real one.
    def commit
      depth = (Thread.current[@tx_depth_key] || 0)
      if depth > 1
        Thread.current[@tx_depth_key] = depth - 1
        return
      end
      current_driver.commit
      @last_error = nil
      # Success — release the exclusive transaction lease.
      release_transaction_driver
    rescue => e
      # Keep the pin so rollback reaches this same connection.
      @last_error = e.message
      raise
    end

    # Roll back the current transaction and release the driver pin.
    #
    # Rollback is the terminal cleanup of a transaction, so it ALWAYS clears the
    # pin (and the depth counter) — even after a failed commit it routes to the
    # retained pinned connection and cleans it up. If the underlying rollback
    # itself raises, @last_error is captured and the error re-raised, but the pin
    # is still released so a poisoned connection doesn't stay pinned forever.
    def rollback
      failed = false
      current_driver.rollback
      @last_error = nil
    rescue => e
      failed = true
      @last_error = e.message
      raise
    ensure
      release_transaction_driver(discard: failed)
    end

    def tables
      current_driver.tables
    end

    # Cross-framework alias for tables — matches PHP/Python/Node get_tables.
    alias get_tables tables

    def columns(table_name)
      current_driver.columns(table_name)
    end

    # Cross-framework alias for columns — matches PHP/Python/Node get_columns.
    alias get_columns columns

    def table_exists?(table_name)
      drv = current_driver
      # v3.13.14 (#48): drivers that can resolve a schema/catalog-qualified
      # name ("gift_cards.gift_card", "dbo.widget", "attached.table") answer
      # directly; the rest fall back to a case-insensitive scan of tables.
      return drv.table_exists?(table_name) if driver_implements?(drv, :table_exists?)

      tables.any? { |t| t.downcase == table_name.to_s.downcase }
    end

    # Cross-framework alias for table_exists? — matches PHP/Python/Node table_exists.
    alias table_exists table_exists?

    # Pre-generate the next available primary key ID using engine-aware strategies.
    #
    # Race-safe implementation using a `tina4_sequences` table for SQLite/MySQL/MSSQL
    # fallback. Each call atomically increments the stored counter, so concurrent
    # callers never receive the same value.
    #
    # - Firebird: auto-creates a generator if missing, then increments via GEN_ID.
    # - PostgreSQL: tries nextval() on the named sequence, auto-creates it if missing.
    # - SQLite/MySQL/MSSQL: atomic UPDATE on `tina4_sequences` table.
    # - Returns 1 if the table is empty or does not exist.
    #
    # @param table [String] Table name
    # @param pk_column [String] Primary key column name (default: "id")
    # @param generator_name [String, nil] Override for sequence/generator name
    # @return [Integer] The next available ID
    # Returns the underlying driver object (pool's current driver or single driver).
    def get_adapter
      current_driver
    end

    # Returns the configured pool size, or 1 for single-connection mode.
    def pool_size
      @pool_size > 0 ? @pool_size : 1
    end

    # Number of connections currently created (lazy pool connections counted).
    def active_count
      if @pool
        @pool.active_count
      else
        @connected ? 1 : 0
      end
    end

    # Check out a driver from the pool (or the single connection), lent to this
    # thread until #checkin.
    def checkout
      lend_driver
    end

    # Explicit borrowers must return their own lease. Transaction leases are
    # released only by commit/rollback, never by an unrelated checkin.
    def checkin(driver)
      raise ArgumentError, "Cannot check in an active transaction" if driver.equal?(Thread.current[@tx_pin_key])
      lender.checkin(driver)
    end

    # Close all pooled connections (or the single connection).
    def close_all
      close
    end

    # GEN_ID(gen, 1) on Firebird, creating the generator seeded from MAX(pk)
    # on first use (see firebird_create_seeded_generator).
    def firebird_next_id(drv, gen_name, table, pk_column)
      exists = drv.execute_query(
        "SELECT COUNT(*) AS n FROM RDB$GENERATORS WHERE RDB$GENERATOR_NAME = ?",
        [gen_name.upcase]
      )
      exists_row = exists.is_a?(Array) ? exists.first : nil
      firebird_create_seeded_generator(drv, gen_name, table, pk_column) if row_value(exists_row, :n).to_i.zero?

      rows = drv.execute_query("SELECT GEN_ID(#{gen_name}, 1) AS NEXT_ID FROM RDB$DATABASE")
      row = rows.is_a?(Array) ? rows.first : nil
      val = row_value(row, :NEXT_ID) || row_value(row, :next_id)
      val&.to_i || 1
    end

    # Create the generator so its first value is MAX(pk) + 1. It used to be
    # created at 0, so on a table that already held rows (raw SQL, a migration,
    # an import) the first id (1) collided with an existing row. Firebird 4+
    # hands out the START WITH value first. No rollback on either failure: a
    # failed statement does not poison a Firebird transaction, and rolling back
    # would discard a caller's open transaction. Parity with the Python master.
    def firebird_create_seeded_generator(drv, gen_name, table, pk_column)
      start_val = begin
        max_rows = drv.execute_query("SELECT COALESCE(MAX(#{pk_column}), 0) AS max_id FROM #{table}")
        max_row = max_rows.is_a?(Array) ? max_rows.first : nil
        row_value(max_row, :max_id).to_i + 1
      rescue StandardError
        1 # no such table: a free-standing named sequence
      end
      begin
        drv.execute("CREATE SEQUENCE #{gen_name} START WITH #{start_val}")
      rescue StandardError
        # A concurrent first caller created it - draw from theirs.
      end
    end

    private :firebird_next_id, :firebird_create_seeded_generator

    def get_next_id(table, pk_column: "id", generator_name: nil)
      drv = current_driver

      # MongoDB — a DEDICATED atomic counter (findOneAndUpdate($inc) keyed by
      # _id), monotonic and concurrency-safe. NEVER routed through the relational
      # tina4_sequences path, whose arithmetic '+ 1' UPDATE has no MongoDB
      # translation (the increment would be silently dropped and every call
      # return the same id — a duplicate-key generator).
      if @driver_name == "mongodb"
        return drv.get_next_id(table, pk_column)
      end

      # Firebird — use generators, created on first use seeded from MAX(pk)
      if @driver_name == "firebird"
        return firebird_next_id(drv, generator_name || "GEN_#{table.upcase}_ID", table, pk_column)
      end

      # PostgreSQL — try sequence first, auto-create if missing
      if @driver_name == "postgres"
        seq_name = generator_name || "#{table.downcase}_#{pk_column.downcase}_seq"
        # Fast path: the sequence already exists — nextval() is atomic.
        begin
          rows = drv.execute_query("SELECT nextval('#{seq_name}') AS next_id")
          row = rows.is_a?(Array) ? rows.first : nil
          val = row_value(row, :next_id) || row_value(row, :nextval)
          return val.to_i if val
        rescue
          # Sequence missing — create it idempotently below.
        end

        # First use: create the sequence IDEMPOTENTLY (CREATE SEQUENCE IF NOT
        # EXISTS), seeded from MAX(pk). Two concurrent first-callers therefore
        # share ONE counter — the loser's create is a no-op, not an error, so it
        # never falls to the tina4_sequences table and draws a DUPLICATE id from
        # a second, independent counter (the first-use race).
        begin
          max_rows = drv.execute_query("SELECT COALESCE(MAX(#{pk_column}), 0) AS max_id FROM #{table}")
          max_row = max_rows.is_a?(Array) ? max_rows.first : nil
          max_val = row_value(max_row, :max_id)
          start_val = max_val ? max_val.to_i + 1 : 1
          drv.execute("CREATE SEQUENCE IF NOT EXISTS #{seq_name} START WITH #{start_val}")
          drv.commit rescue nil
        rescue
          # A concurrent creator won the catalog race — the sequence exists now.
        end

        # ALWAYS draw from the sequence now that it exists. Never fall to the
        # sequence table just because our own CREATE lost the race.
        begin
          rows = drv.execute_query("SELECT nextval('#{seq_name}') AS next_id")
          row = rows.is_a?(Array) ? rows.first : nil
          val = row_value(row, :next_id) || row_value(row, :nextval)
          return val.to_i if val
        rescue
          # Truly cannot use a sequence — last-resort table below.
        end
      end

      # SQLite / MySQL / MSSQL / PostgreSQL fallback — atomic sequence table
      seq_key = generator_name || "#{table}.#{pk_column}"
      sequence_next(seq_key, table: table, pk_column: pk_column)
    end

    # Keep the entire public operation (including nested metadata/query calls)
    # on one lease. A transaction may adopt it and keep it beyond this scope.
    def with_operation_driver
      return yield if Thread.current[@tx_pin_key] || Thread.current[@operation_driver_key]
      driver = lend_driver
      Thread.current[@operation_driver_key] = driver
      discard = false
      begin
        yield
      rescue
        # A failed standalone PostgreSQL statement may leave an aborted
        # transaction. Reset it before another caller can borrow the driver.
        unless Thread.current[@tx_pin_key].equal?(driver)
          begin
            driver.rollback
          rescue
            discard = true
          end
        end
        raise
      ensure
        Thread.current[@operation_driver_key] = nil
        lender.checkin(driver, discard: discard) unless Thread.current[@tx_pin_key].equal?(driver)
      end
    end

    def release_transaction_driver(discard: false)
      driver = Thread.current[@tx_pin_key]
      Thread.current[@tx_pin_key] = nil
      Thread.current[@tx_depth_key] = nil
      if driver && !Thread.current[@operation_driver_key].equal?(driver)
        lender.checkin(driver, discard: discard)
      end
    end
    # Share +hooks+ with a driver that can replay them after its own reconnect,
    # and run them on it now, before any statement does (ADR-0110).
    def self.attach_connect_hooks(driver, hooks)
      driver.connect_hooks = hooks if driver.respond_to?(:connect_hooks=)
      hooks.each { |hook| hook.call(driver) }
    end

    # Run +hook+ (a callable, or the block) with the driver on every open
    # connection, on each new one, and on each connection a driver re-opens
    # after the server dropped it - before any statement runs on it (ADR-0110,
    # tina4-python#337). Use it to restore session state a reconnect would
    # otherwise lose: SET search_path, set_config(..., false). State that
    # changes per request cannot be a hook: set TINA4_DB_RECONNECT_RETRY=false
    # and restore it yourself.
    def add_connect_hook(hook = nil, &block)
      hook ||= block
      raise ArgumentError, "add_connect_hook needs a callable or a block" unless hook.respond_to?(:call)

      @connect_hooks << hook
      open = @pool ? @pool.open_drivers : [(@driver if @connected)].compact
      open.each { |driver| hook.call(driver) }
      hook
    end

    # What lends this database's connections: the pool, or the single connection.
    def lender
      @pool || @single_lease
    end

    # Borrow a connection for this thread, waiting for one if all are lent out.
    # A single connection that failed to open raises its real cause first.
    def lend_driver
      raise Tina4::DatabaseConnectionError, connect_error_message if @connect_error

      raise_if_closed
      reopen_after_fork unless @pool
      lender.checkout
    end

    # A closed pool stays closed: it never quietly reopens connections a
    # shutdown just closed (the single connection's closed driver refuses too).
    def raise_if_closed
      raise Tina4::DatabaseConnectionError, "Database is closed (#{@driver_name})" if @closed && @pool
    end

    # A pooled connection opened after the first: connected through the same
    # path as the first, so a failure is logged and raised without credentials.
    def open_pooled_driver
      driver = create_driver
      driver.connect(driver_connection_string, username: @username, password: @password)
      Tina4::Database.attach_connect_hooks(driver, @connect_hooks)
      driver.autocommit = @autocommit if driver_implements?(driver, :autocommit=)
      driver
    rescue Tina4::DatabaseConnectionError
      raise
    rescue StandardError => e
      raise Tina4::DatabaseConnectionError, "Database connection failed (#{@driver_name}): "                                             "#{e.class}: #{scrub_connection_string(e.message)}"
    end

    # The single connection a forked child left is reopened on first use.
    def reopen_after_fork
      return unless @driver.nil? && @reopen_after_fork

      @reopen_after_fork = false
      @driver = create_driver
      connect
    end

    # SQLite cases that must stay ONE connection whatever TINA4_DB_POOL says:
    # an in-memory database (a second connection is a different, empty
    # database), and a sqlite3 gem without the busy handler that releases the
    # GVL - with it, a thread waiting on another connection's write lock
    # blocks every thread, the lock holder included, for the whole 5s timeout.
    def single_connection_only?
      return false unless @driver_name == "sqlite"
      return true if Tina4::DatabaseUrl::SQLITE_MEMORY_FORMS.include?(@connection_string.to_s.strip)

      Tina4.require_sqlite3!
      !SQLite3::Database.method_defined?(:busy_handler_timeout=)
    rescue LoadError
      true
    end

    public

    # In a forked child (ADR-0074): a pre-fork server (Puma cluster with
    # preload_app!) or any Process.fork copies this Database, sockets included,
    # so its drivers are the PARENT's server sessions. Leave them and open this
    # process's own on first use. This thread's pins came through the fork too.
    def leave_inherited_connections!
      Thread.current[@tx_pin_key] = nil
      Thread.current[@operation_driver_key] = nil
      Thread.current[@tx_depth_key] = nil
      memory = @driver_name == "sqlite" && Tina4::DatabaseUrl::SQLITE_MEMORY_FORMS.include?(@connection_string.to_s.strip)
      @pool&.leave_inherited_connections!(keep: memory)
      @single_lease&.leave_inherited_connections!(keep: true)
      return if memory

      self.class.leave_inherited(@driver) if @driver && !@pool
      @driver = nil
      @reopen_after_fork = !@pool
    end

    private :with_operation_driver, :release_transaction_driver, :lender, :lend_driver,
            :reopen_after_fork, :single_connection_only?, :raise_if_closed, :open_pooled_driver

    private

    # Run a fetch straight against the driver — no cache lookup or store.
    #
    # DB-contract A (v3.13.37): shared by the cached and no_cache paths so error
    # capture is identical regardless of caching. FAILS LOUD: a SQL error in the
    # main query propagates (same contract as #execute). The cause is captured on
    # @last_error for #get_error before the re-raise — preferring the driver's own
    # last_error (when it exposes one, e.g. postgres) over the exception message.
    # `limit:`/`offset:` are the pagination ACTUALLY APPLIED to this statement —
    # `limit: 0` means "no cap was appended" (an explicit no-limit read, or SQL
    # that carries its own trailing LIMIT). They were never passed before, so
    # DatabaseResult#limit fell through to its constructor default and reported
    # 10 on EVERY fetch whatever limit ran — the same stale v2 number the buried
    # PHP row-cap test asserted as the cap, sitting one field away from the read
    # path it fails to describe.
    # The true row count for `sql`, ignoring the pagination we appended.
    #
    # BEST EFFORT BY DESIGN, and it must never mask a real failure: it runs
    # BEFORE the main query and returns nil on any error, so the main query
    # still runs and still raises loudly on bad SQL. A probe that swallowed the
    # error AND the main query's would turn a typo into "no rows".
    #
    # nil (not 0) is the miss value. DatabaseResult then falls back to
    # records.length, which is a true lower bound. Reporting 0 alongside 100
    # real records - as a failed probe would - is simply false, and it is the
    # same "envelope states a wrong number authoritatively" defect this whole
    # change exists to remove.
    #
    # The closing paren goes on its OWN LINE. Appended inline, a trailing
    # `-- comment` in the caller's SQL comments the paren out and the probe dies
    # with "incomplete input". Postgres, MySQL, MSSQL and ODBC additionally
    # require a name for the derived table; SQLite and Firebird do not, and
    # Firebird rejects the `AS` keyword there - so the alias comes from the
    # driver rather than being assumed.
    def count_probe(drv, sql, params)
      return nil unless driver_implements?(drv, :execute_query)

      alias_name = driver_implements?(drv, :count_subquery_alias) ? drv.count_subquery_alias.to_s : ""
      suffix = alias_name.empty? ? "" : " AS #{alias_name}"
      probe_sql = Tina4::Database.strip_trailing_order_by(sql)
      rows = drv.execute_query("SELECT COUNT(*) AS tina4_total FROM (#{probe_sql}\n)#{suffix}", params)
      row = rows.is_a?(Array) ? rows.first : nil
      return nil unless row.is_a?(Hash)

      value = row["tina4_total"] || row[:tina4_total] || row["TINA4_TOTAL"] || row.values.first
      value.nil? ? nil : value.to_i
    rescue StandardError
      nil
    end

    # Issue #133: run a write that returns rows (INSERT/UPDATE/DELETE ...
    # RETURNING, MSSQL OUTPUT) reached through #fetch / #fetch_one.
    #
    # The Python master ended fetch/fetch_one with a ROLLBACK outside a
    # transaction, so the caller got the id of a row that was then discarded -
    # silent data loss. Here the write gets exactly what #execute gives it: the
    # query cache is invalidated (and never populated), the statement runs once
    # AS WRITTEN on ONE driver (no LIMIT/OFFSET or COUNT probe wrapped round it),
    # and autocommit_standalone_write commits it on that same driver unless an
    # explicit transaction owns the connection - inside start_transaction the
    # caller's commit/rollback still decides.
    def fetch_write(drv, sql, params)
      cache_invalidate if @cache_enabled
      result = fetch_direct(drv, sql, params)
      autocommit_standalone_write(drv)
      result
    end

    def fetch_direct(drv, effective_sql, params, limit: 0, offset: 0, total: nil)
      result = drv.execute_query(effective_sql, params)
      @last_error = nil
      Tina4::DatabaseResult.new(result, sql: effective_sql, db: self,
                                limit: limit, offset: offset, count: total)
    rescue => e
      @last_error = driver_error_message(drv, e)
      raise
    end

    # Run a fetch_one straight against the driver — no cache lookup or store.
    #
    # DB-contract A (v3.13.37): goes through #fetch (so the trailing-semicolon
    # strip + LIMIT-append + driver path stay identical), but wraps it so the
    # error is captured on @last_error and re-raised. Returns the first row (a
    # Hash) or nil on a SUCCESSFUL "no row" read.
    def fetch_one_direct(sql, params)
      # ADR-0044 (DBA-D03): delegates to the adapter's OWN fetch_one exactly
      # once - no pagination count probe (the old path ran the full paginated
      # #fetch, which the driver builds via a COUNT(*) subquery + LIMIT/OFFSET
      # SQL, just to keep the first row).
      drv = current_driver
      result = drv.fetch_one(sql, params)
      @last_error = nil
      result
    rescue => e
      @last_error = driver_error_message(current_driver, e)
      raise
    end

    # Prefer the driver's own last_error (postgres sets one) over str(e), so the
    # captured message matches what each engine surfaces; never blank.
    def driver_error_message(drv, error)
      drv_err = driver_implements?(drv, :last_error) ? drv.last_error : nil
      msg = drv_err || error.message
      msg = error.message if msg.nil? || msg.to_s.empty?
      msg || @last_error
    end

    # Ensure the tina4_sequences table exists for race-safe ID generation.
    def ensure_sequence_table
      return if table_exists?("tina4_sequences")

      drv = current_driver
      if @driver_name == "mssql"
        drv.execute("CREATE TABLE tina4_sequences (seq_name VARCHAR(200) NOT NULL PRIMARY KEY, current_value INTEGER NOT NULL DEFAULT 0)")
      else
        drv.execute("CREATE TABLE IF NOT EXISTS tina4_sequences (seq_name VARCHAR(200) NOT NULL PRIMARY KEY, current_value INTEGER NOT NULL DEFAULT 0)")
      end
      drv.commit rescue nil
    end

    # Atomically increment and return the next value for a named sequence.
    #
    # DB-contract B (v3.13.37): the old read-increment-read path had a RACE —
    # two concurrent callers could read the same current_value and return the
    # same id (duplicate primary keys). Each engine now uses a single atomic
    # increment-and-return, pinned to ONE driver so the two statements (where two
    # are needed) land on the same connection:
    #
    #   * SQLite (lib >= 3.35): UPDATE ... SET current_value = current_value + 1
    #     WHERE seq_name = ? RETURNING current_value — one atomic statement, run
    #     under the process-wide SqliteDriver.write_lock. Older SQLite falls back
    #     to UPDATE +1 then SELECT, still serialised by the held write_lock.
    #   * MySQL: UPDATE ... SET current_value = LAST_INSERT_ID(current_value + 1)
    #     then SELECT LAST_INSERT_ID() on the SAME connection (per-connection →
    #     race-safe).
    #   * MSSQL: UPDATE ... SET current_value += 1 OUTPUT inserted.current_value
    #     WHERE seq_name = ? — one atomic statement.
    #
    # Seeding is race-safe: an atomic insert-if-absent (INSERT OR IGNORE /
    # INSERT IGNORE / INSERT ... WHERE NOT EXISTS) seeded from MAX(pk) runs BEFORE
    # the atomic increment, so there is never a read-then-insert gap. On error we
    # RAISE (never silently fall back to 1).
    def sequence_next(seq_name, table: nil, pk_column: "id")
      # Pin a single driver for the whole sequence op so seed + increment + read
      # all hit the SAME connection. Inside an active transaction the driver is
      # already pinned; otherwise pin here and release in the ensure so the pool
      # can rotate afterwards.
      already_pinned = !Thread.current[@tx_pin_key].nil?
      drv = current_driver
      Thread.current[@tx_pin_key] = drv unless already_pinned

      begin
        case @driver_name
        when "sqlite"
          # SQLite does ensure-table + seed + increment all under the driver
          # write lock (a single shared connection — concurrent reads/writes on
          # it otherwise corrupt or race).
          sequence_next_sqlite(drv, seq_name, table, pk_column)
        when "mysql"
          ensure_sequence_table
          sequence_next_mysql(drv, seq_name, table, pk_column)
        when "mssql"
          ensure_sequence_table
          sequence_next_mssql(drv, seq_name, table, pk_column)
        else
          # Any other engine routed here (defensive) — generic atomic-ish path.
          ensure_sequence_table
          sequence_next_generic(drv, seq_name, table, pk_column)
        end
      ensure
        Thread.current[@tx_pin_key] = nil unless already_pinned
      end
    end

    # Best-effort MAX(pk) seed for a new sequence row. 0 if table missing/empty.
    def sequence_seed_value(drv, table, pk_column)
      return 0 unless table

      max_rows = drv.execute_query("SELECT MAX(#{pk_column}) AS max_id FROM #{table}")
      max_row = max_rows.is_a?(Array) ? max_rows.first : nil
      val = row_value(max_row, :max_id)
      val ? val.to_i : 0
    rescue StandardError
      0  # Table doesn't exist yet — start at 0
    end

    # SQLite atomic increment. Holds the process-wide write lock for the ENTIRE
    # op (ensure-table + seed + increment). The single UPDATE ... RETURNING (lib
    # >= 3.35) is itself atomic; the held lock serialises every connection touch
    # so no duplicate ids under concurrency. ensure-table is done inline under the
    # lock (NOT via ensure_sequence_table, which would re-enter current_driver/
    # table_exists? and risk a nested touch).
    def sequence_next_sqlite(drv, seq_name, table, pk_column)
      conn = driver_implements?(drv, :connection) ? drv.connection : nil
      raise "get_next_id: SQLite driver has no live connection" if conn.nil?

      Tina4::Drivers::SqliteDriver.write_lock.synchronize do
        # Ensure the sequence table exists (idempotent) on this connection.
        conn.execute(
          "CREATE TABLE IF NOT EXISTS tina4_sequences (" \
          "seq_name VARCHAR(200) NOT NULL PRIMARY KEY, " \
          "current_value INTEGER NOT NULL DEFAULT 0)"
        )
        seed = sequence_seed_value(drv, table, pk_column)
        conn.execute(
          "INSERT OR IGNORE INTO tina4_sequences (seq_name, current_value) VALUES (?, ?)",
          [seq_name, seed]
        )

        if sqlite_supports_returning?
          # One atomic increment-and-return.
          rows = conn.execute(
            "UPDATE tina4_sequences SET current_value = current_value + 1 " \
            "WHERE seq_name = ? RETURNING current_value",
            [seq_name]
          )
          row = rows.is_a?(Array) ? rows.first : nil
        else
          # Older SQLite (< 3.35, no RETURNING): increment then read. Still
          # race-safe because we hold write_lock across both statements.
          conn.execute(
            "UPDATE tina4_sequences SET current_value = current_value + 1 WHERE seq_name = ?",
            [seq_name]
          )
          rows = conn.execute(
            "SELECT current_value FROM tina4_sequences WHERE seq_name = ?",
            [seq_name]
          )
          row = rows.is_a?(Array) ? rows.first : nil
        end

        val = sqlite_row_value(row, "current_value")
        raise "get_next_id: sequence row '#{seq_name}' vanished mid-increment" if val.nil?

        val.to_i
      end
    end

    # MySQL atomic increment. LAST_INSERT_ID(expr) stashes expr in this
    # CONNECTION's session var and returns it — atomic per-connection, no
    # read-back race. Calls the driver directly (not self.commit) so it doesn't
    # trip Database#commit's pin management.
    def sequence_next_mysql(drv, seq_name, table, pk_column)
      seed = sequence_seed_value(drv, table, pk_column)
      # Race-safe seed: INSERT IGNORE is a no-op if the row exists.
      drv.execute("INSERT IGNORE INTO tina4_sequences (seq_name, current_value) VALUES (?, ?)", [seq_name, seed])
      drv.commit rescue nil
      drv.execute(
        "UPDATE tina4_sequences SET current_value = LAST_INSERT_ID(current_value + 1) WHERE seq_name = ?",
        [seq_name]
      )
      drv.commit rescue nil
      rows = drv.execute_query("SELECT LAST_INSERT_ID() AS next_id")
      row = rows.is_a?(Array) ? rows.first : nil
      val = row_value(row, :next_id)
      raise "get_next_id: LAST_INSERT_ID() returned nothing for '#{seq_name}'" if val.nil?

      val.to_i
    end

    # MSSQL atomic increment via a single UPDATE ... OUTPUT statement.
    def sequence_next_mssql(drv, seq_name, table, pk_column)
      seed = sequence_seed_value(drv, table, pk_column)
      # Race-safe seed: INSERT only when absent (single statement).
      drv.execute(
        "INSERT INTO tina4_sequences (seq_name, current_value) " \
        "SELECT ?, ? WHERE NOT EXISTS (SELECT 1 FROM tina4_sequences WHERE seq_name = ?)",
        [seq_name, seed, seq_name]
      )
      drv.commit rescue nil
      # Single atomic statement: increment + return the new value via OUTPUT.
      rows = drv.execute_query(
        "UPDATE tina4_sequences SET current_value = current_value + 1 " \
        "OUTPUT inserted.current_value AS next_id WHERE seq_name = ?",
        [seq_name]
      )
      drv.commit rescue nil
      row = rows.is_a?(Array) ? rows.first : nil
      val = row_value(row, :next_id)
      raise "get_next_id: OUTPUT produced no row for sequence '#{seq_name}'" if val.nil?

      val.to_i
    end

    # Defensive fallback for any engine not otherwise special-cased: seed if
    # absent (rollback on conflict), increment, then read on the pinned driver.
    def sequence_next_generic(drv, seq_name, table, pk_column)
      seed = sequence_seed_value(drv, table, pk_column)
      begin
        drv.execute("INSERT INTO tina4_sequences (seq_name, current_value) VALUES (?, ?)", [seq_name, seed])
        drv.commit rescue nil
      rescue StandardError
        # Row likely already exists (PK conflict) — fine, keep going.
        drv.rollback rescue nil
      end
      # Single ATOMIC increment-and-return. The old path did the UPDATE then a
      # SEPARATE SELECT: between them another caller could increment and commit,
      # so both read the same value and returned a DUPLICATE id (a TOCTOU).
      # PostgreSQL (the engine that reaches this fallback) supports
      # UPDATE ... RETURNING, so the value read is exactly the one just written.
      rows = drv.execute_query(
        "UPDATE tina4_sequences SET current_value = current_value + 1 WHERE seq_name = ? RETURNING current_value",
        [seq_name]
      )
      drv.commit rescue nil
      row = rows.is_a?(Array) ? rows.first : nil
      val = row_value(row, :current_value)
      raise "get_next_id: sequence row '#{seq_name}' missing" if val.nil?

      val.to_i
    end

    # Whether the loaded SQLite library supports the RETURNING clause (>= 3.35).
    def sqlite_supports_returning?
      return @sqlite_returning unless @sqlite_returning.nil?

      ver = (defined?(SQLite3::SQLITE_VERSION) && SQLite3::SQLITE_VERSION) || "0.0.0"
      parts = ver.split(".").map(&:to_i)
      major, minor = parts[0].to_i, parts[1].to_i
      @sqlite_returning = (major > 3) || (major == 3 && minor >= 35)
    rescue StandardError
      @sqlite_returning = false
    end

    # Read a value from a raw sqlite3 row (results_as_hash → string keys; a bare
    # RETURNING row may come back as a positional Array on some gem versions).
    def sqlite_row_value(row, key)
      return nil if row.nil?

      if row.is_a?(Hash)
        row[key] || row[key.to_sym] || row.values.first
      elsif row.is_a?(Array)
        row.first
      end
    end

    # Safely extract a value from a driver result row, trying both symbol and string keys.
    def row_value(row, key)
      return nil unless row
      row[key.to_sym] || row[key.to_s] || row[key.to_s.upcase] || row[key.to_s.downcase]
    end

    def truthy?(val)
      %w[true 1 yes on].include?((val || "").to_s.strip.downcase)
    end

    # Durability: commit a standalone write so it actually persists.
    #
    # Called after a write (execute/insert/update/delete) issued OUTSIDE an
    # explicit transaction. The commit is suppressed when autocommit is off
    # (TINA4_AUTOCOMMIT=false, strict manual mode) OR when a transaction is open
    # on this thread (the thread tx-pin is set) — so an explicit
    # start_transaction()/commit() block stays atomic and is never broken up by
    # a per-statement commit. A commit with no transaction in progress is a
    # harmless no-op on every engine (SQLite swallows the specific
    # "no transaction is active" error in its driver; PostgreSQL/MySQL/MSSQL emit
    # at most a benign warning), so this never raises in the common case. Mirrors
    # the `not self._in_transaction and self.autocommit` gate in the Python
    # master and PHP's `autoCommit && transaction === null`.
    def autocommit_standalone_write(drv)
      return unless @autocommit
      return unless Thread.current[@tx_pin_key].nil?

      drv.commit
    rescue StandardError => e
      # A standalone write already succeeded; a follow-up commit failure here
      # must not mask that. Capture for #get_error and log, but don't raise.
      @last_error = e.message
      Tina4::Log.warning("autocommit commit after standalone write failed: #{e.message}")
    end

    # "persistent" / "request" / "off" — mirrors Python connection.py.
    def cache_mode
      if @cache_persistent
        "persistent"
      elsif @cache_request_scoped
        "request"
      else
        "off"
      end
    end

    # Stable identity of the DATABASE a cache entry came from.
    #
    # engine://host:port/database - and deliberately NOTHING else.
    #
    # WHY IT EXISTS: the key used to be sha256(sql + params) with nothing naming
    # the connection, so on any SHARED backend two databases cross-served each
    # other's rows. Two apps pointed at one Redis, or one app with a primary and
    # an analytics connection, silently read each other's data. Identical SQL
    # text across tenants is the COMMON case, not an edge case, so the collision
    # was the normal outcome.
    #
    # WHY NO CREDENTIALS: a password in the key means every rotation silently
    # cold-starts the cache, and a shared backend's key namespace is visible to
    # every tenant of that backend - a secret must never be folded into it. The
    # username is out for the same reason plus a second: two connections
    # differing only by role read the SAME rows and should share the entry.
    #
    # WHY NOTHING PER-PROCESS: no pid, no object_id, no salt. Those would
    # isolate the databases by accident and destroy the point of a shared cache,
    # because no instance would ever hit another instance's entry.
    def self.cache_identity(url)
      parsed = Tina4::DatabaseUrl.new(url.to_s)
      "#{parsed.engine}://#{parsed.host}:#{parsed.port}/#{parsed.database}"
    rescue StandardError
      # An unparseable connection string still needs a STABLE identity, and
      # falling back to a constant would silently restore the cross-serving bug.
      # The raw string is stable and distinct; it is only reached for a string
      # the connection layer is about to reject anyway.
      url.to_s
    end
    private_class_method :cache_identity

    # Generate a cache key from DATABASE IDENTITY + SQL + params.
    #
    # The NUL separators keep the three parts from running together, so a table
    # named after the tail of a database name cannot forge another database's
    # key.
    def cache_key(sql, params)
      raw = "#{self.class.send(:cache_identity, @connection_string)}\x00#{sql}\x00#{params || []}"
      Digest::SHA256.hexdigest(raw)
    end

    def cache_get(key)
      # Shared backend (persistent + TINA4_DB_CACHE_BACKEND) — reconstruct the
      # DatabaseResult from the serialized Hash so cross-instance reads work.
      if @cache_backend
        raw = @cache_backend.get(key)
        return raw.is_a?(Hash) ? deserialize_result(raw) : nil
      end

      @cache_mutex.synchronize do
        entry = @query_cache[key]
        return nil unless entry
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) > entry[:expires_at]
          @query_cache.delete(key)
          return nil
        end
        entry[:value]
      end
    end

    def cache_set(key, value)
      if @cache_backend
        @cache_backend.set(key, serialize_result(value), @cache_ttl)
        return
      end

      @cache_mutex.synchronize do
        @query_cache[key] = {
          expires_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) + @cache_ttl,
          value: value
        }
      end
    end

    def cache_invalidate
      @cache_backend.clear if @cache_backend
      @cache_mutex.synchronize { @query_cache.clear }
    end

    # Flatten a DatabaseResult (or a single fetch_one Hash) into a JSON-friendly
    # Hash for shared backends. fetch_one stores a plain Hash row, so we tag the
    # shape so deserialize can return the right thing.
    def serialize_result(value)
      if value.is_a?(Tina4::DatabaseResult)
        {
          "kind" => "result",
          "records" => value.records,
          "count" => value.count,
          "limit" => value.limit,
          "offset" => value.offset,
          "affected_rows" => value.affected_rows,
          "last_id" => value.last_id
        }
      else
        # fetch_one row (Hash) or nil
        { "kind" => "row", "row" => value }
      end
    end

    # Reconstruct from a backend-cached Hash. JSON round-trips string keys, so
    # accept both string and symbol keys. Records are re-symbolised so a cached
    # result is byte-for-byte equivalent to an uncached fetch (driver rows use
    # symbol keys) regardless of which backend stored it.
    def deserialize_result(data)
      kind = data["kind"] || data[:kind]
      if kind == "row"
        row = data["row"] || data[:row]
        symbolize_row(row)
      else
        records = (data["records"] || data[:records] || []).map { |r| symbolize_row(r) }
        Tina4::DatabaseResult.new(
          records,
          count: data["count"] || data[:count] || 0,
          limit: data["limit"] || data[:limit] || 0,
          offset: data["offset"] || data[:offset] || 0,
          affected_rows: data["affected_rows"] || data[:affected_rows] || 0,
          last_id: data["last_id"] || data[:last_id]
        )
      end
    end

    # Driver rows use symbol keys; re-key a JSON-round-tripped Hash to match.
    def symbolize_row(row)
      return row unless row.is_a?(Hash)

      row.each_with_object({}) { |(k, v), h| h[k.to_sym] = v }
    end

    # Did the driver actually OVERRIDE this, or is it inheriting the raising
    # stub from Tina4::DatabaseAdapter?
    #
    # These call sites used to ask `respond_to?`. Including the contract module
    # makes every driver respond to every contract method, so `respond_to?` can
    # no longer tell "implemented" from "declared and not yet written" - and
    # answering it wrongly turns a working path into a NotImplementedError.
    #
    # Methods outside the contract (affected_rows, last_error, connection) are
    # not on the module at all, so this degrades to a plain respond_to? for them.
    def driver_implements?(drv, name)
      return false if drv.nil?
      return Tina4::DatabaseAdapter.implemented_by?(drv, name) if
        Tina4::DatabaseAdapter::CONTRACT.include?(name.to_s.chomp("=").chomp("?").to_sym)

      drv.respond_to?(name)
    end

    SCHEME_TYPO = %r{\A(?:#{Tina4::DatabaseUrl::ENGINE_ALIASES.keys.map { |k| Regexp.escape(k) }.join("|")})//}i.freeze

    def detect_driver(conn)
      # A real URL is decided by its SCHEME, through DatabaseUrl, which resolves
      # aliases once and RAISES on a scheme it does not know.
      #
      # The substring matching below is kept only for connection strings that
      # are not URLs at all (a bare "app.db" path). It used to handle
      # everything, and its `else "sqlite"` meant an unrecognised URL did not
      # fail - it quietly became SQLite. The app boots, writes to a local file,
      # and nobody learns the real database was never reached. It also matched
      # on substrings, so a postgres database named "mysqldata" could be
      # detected as MySQL.
      #
      # A known scheme followed by "//" (the ":" lost, `postgres//u:pw@h/db`)
      # is a URL typo, not a bare path: the parser refuses it, generically.
      # Before GHSA-h2mr-m3v3-cq8c it fell through to the substring match and
      # the raw value went to the driver, whose error quoted part of it.
      text = conn.to_s
      if text.match?(/\A[a-zA-Z][a-zA-Z0-9+.-]*:/) || text.match?(SCHEME_TYPO)
        return Tina4::DatabaseUrl.new(text).engine
      end

      case text.downcase
      when /\.db$/, /\.sqlite/, /sqlite/
        "sqlite"
      when /postgres/, /^pg:/
        "postgres"
      when /mysql/
        "mysql"
      when /mssql/, /sqlserver/
        "mssql"
      when /firebird/, /\.fdb$/
        "firebird"
      when /mongodb/, /^mongo:/
        "mongodb"
      when /^odbc:/
        "odbc"
      else
        "sqlite"
      end
    end

    def create_driver
      klass_name = DRIVERS[@driver_name]
      raise "Unknown database driver: #{@driver_name}" unless klass_name
      klass = Object.const_get(klass_name)
      driver = klass.new
      # ADR-0044 / DBA-S02: fail loud, at registration, when the driver does
      # not implement every required adapter capability - instead of failing
      # later with a bare NoMethodError on whichever call path touches the
      # gap first.
      Tina4::DatabaseAdapter.validate!(driver, @driver_name)
      driver
    rescue NameError
      raise "Driver #{klass_name} not loaded. Install the required gem."
    end
  end
  # Runs Tina4::Database.after_fork_in_child in every forked child (Ruby 3.1+
  # routes Kernel#fork, Process.fork and IO.popen("-") through Process._fork).
  module DatabaseForkSafety
    def _fork
      pid = super
      Tina4::Database.after_fork_in_child if pid.zero?
      pid
    end
  end
  Process.singleton_class.prepend(DatabaseForkSafety) if Process.respond_to?(:_fork)

  module DatabaseOperationLeases
    %i[fetch_all fetch fetch_one insert primary_key update delete truncate
       get_last_id execute tables columns table_exists? get_next_id commit rollback].each do |operation|
      define_method(operation) do |*args, **kwargs, &block|
        with_operation_driver { super(*args, **kwargs, &block) }
      end
    end
  end
  Database.prepend(DatabaseOperationLeases)

end
