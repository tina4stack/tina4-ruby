# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "digest"

module Tina4
  # A foreign_key_field(constraint: true) on an engine Tina4 keeps free of
  # foreign keys (Firebird). tina4: ADR-0122 decision 5 - raised, not logged,
  # because a silently missing constraint means a cascade that never happens.
  class ForeignKeyNotSupportedError < StandardError; end

  # Foreign key column indexes and ON DELETE actions, the same way on every
  # engine (tina4: ADR-0122).
  #
  # ORM.create_table indexes every foreign key column, and generated migrations
  # write CREATE INDEX IF NOT EXISTS for it. PostgreSQL and SQLite understand
  # IF NOT EXISTS on an index; MySQL, MSSQL and Firebird don't, so there the
  # catalogue is read first and an index that already exists is left alone.
  module ForeignKeyIndex
    # PostgreSQL and Firebird cap identifiers at 63 characters (MySQL at 64).
    MAX_INDEX_NAME = 63

    # Engines that accept CREATE INDEX IF NOT EXISTS. The rest get a catalogue check.
    NATIVE_IF_NOT_EXISTS = %w[sqlite postgres postgresql].freeze

    # The ON DELETE actions a foreign_key_field may ask for, keyed by the
    # normalised spelling (lower case, "_" read as a space).
    ON_DELETE_ACTIONS = {
      "cascade" => "CASCADE",
      "set null" => "SET NULL",
      "restrict" => "RESTRICT",
      "no action" => "NO ACTION"
    }.freeze

    # CREATE INDEX IF NOT EXISTS <name> ON <table> (...) - the migration form.
    CREATE_INDEX_IF_NOT_EXISTS_RE = /\A\s*CREATE\s+(?:UNIQUE\s+)?INDEX\s+IF\s+NOT\s+EXISTS\s+
      (?:"([^"]+)"|\[([^\]]+)\]|`([^`]+)`|(\w+))\s+ON\s+
      (?:"([^"]+)"|\[([^\]]+)\]|`([^`]+)`|([\w.]+))/ix

    module_function

    # :cascade / "set_null" / "Set Null" -> the SQL keyword. Raises
    # ArgumentError naming the accepted values for anything else.
    def normalise_on_delete(value)
      key = value.to_s.tr("_", " ").downcase.split.join(" ")
      ON_DELETE_ACTIONS.fetch(key) do
        raise ArgumentError, "foreign_key_field on_delete: #{value.inspect} is not supported; " \
                             "use one of: cascade, set null, restrict, no action"
      end
    end

    # idx_<table>_<column>, a dot in the table becoming "_". A name past 63
    # characters keeps its first 54, then "_" and the first 8 hex characters of
    # the SHA-1 of the full name, so it stays unique and is spelled the same by
    # all four frameworks.
    def index_name(table, column)
      name = "idx_#{table.to_s.tr('.', '_')}_#{column}"
      return name if name.length <= MAX_INDEX_NAME

      "#{name[0, 54]}_#{Digest::SHA1.hexdigest(name)[0, 8]}"
    end

    def engine_of(db)
      (db.respond_to?(:get_database_type) ? db.get_database_type : "").to_s.downcase
    end

    # True when the engine's catalogue already holds +index+ on +table+.
    def index_exists?(db, table, index)
      bare = table.to_s.split(".").last
      sql, params =
        case engine_of(db)
        when "mysql"
          ["SELECT COUNT(*) AS n FROM information_schema.statistics " \
           "WHERE table_schema = DATABASE() AND table_name = ? AND index_name = ?", [bare, index]]
        when "mssql", "sqlserver"
          ["SELECT COUNT(*) AS n FROM sys.indexes WHERE object_id = OBJECT_ID(?) AND name = ?", [table.to_s, index]]
        when "firebird"
          ["SELECT COUNT(*) AS n FROM RDB$INDICES WHERE RDB$INDEX_NAME = ?", [index.upcase]]
        when "postgres", "postgresql"
          ["SELECT COUNT(*) AS n FROM pg_indexes WHERE indexname = ? AND schemaname = current_schema()",
           [index.downcase]]
        else
          ["SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'index' AND name = ?", [index]]
        end
      row = db.fetch_one(sql, params, no_cache: true)
      row ? row.values.first.to_i.positive? : false
    end

    # The CREATE INDEX statement for +engine+ (IF NOT EXISTS where it parses).
    def create_index_sql(engine, index, table, column)
      guard = NATIVE_IF_NOT_EXISTS.include?(engine.to_s.downcase) ? "IF NOT EXISTS " : ""
      "CREATE INDEX #{guard}#{index} ON #{table} (#{column})"
    end

    # Create +index+ on table(column) unless it is already there. Returns true
    # when a statement ran, false when the index already existed.
    def ensure_index(db, table, column, index)
      engine = engine_of(db)
      return false if !NATIVE_IF_NOT_EXISTS.include?(engine) && index_exists?(db, table, index)

      db.execute(create_index_sql(engine, index, table, column))
      true
    end

    # A statement with its leading "-- ..." comment lines removed.
    def statement_head(stmt)
      stmt.to_s.sub(/\A(?:\s*--[^\n]*\n)+/, "")
    end

    # A skip reason when a migration's CREATE INDEX IF NOT EXISTS names an index
    # that already exists, on an engine without IF NOT EXISTS for an index
    # (MySQL, MSSQL, Firebird). nil means run the statement, after
    # rewrite_create_index has dropped the IF NOT EXISTS.
    def skip_create_index(db, stmt)
      return nil if NATIVE_IF_NOT_EXISTS.include?(engine_of(db))

      m = statement_head(stmt).match(CREATE_INDEX_IF_NOT_EXISTS_RE)
      return nil unless m

      index = m[1] || m[2] || m[3] || m[4]
      table = m[5] || m[6] || m[7] || m[8]
      return "Index #{index} already exists on #{table}, skipping CREATE INDEX" if index_exists?(db, table, index)

      nil
    end

    # Drop IF NOT EXISTS from a CREATE INDEX on an engine that can't parse it.
    def rewrite_create_index(db, stmt)
      return stmt if NATIVE_IF_NOT_EXISTS.include?(engine_of(db))
      return stmt unless statement_head(stmt).match?(CREATE_INDEX_IF_NOT_EXISTS_RE)

      stmt.sub(/\bIF\s+NOT\s+EXISTS\s+/i, "")
    end
  end
end
