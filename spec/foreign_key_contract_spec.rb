# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0122 - foreign key columns are indexed by default; the constraint is opt-in.
#
# Shared fixture: tina4-documentation/plan/v3/fixtures/foreign_key_contract.json
# (the it-names below are its case names, verbatim).
#
# Every engine case runs against the REAL engines the TINA4_TEST_* variables
# name (SQLite file, PostgreSQL, MySQL, MSSQL, Firebird). An index or a
# constraint is proven by reading the engine's own catalogue and by the engine's
# own refusal of an orphan insert or a restricted delete - never by matching DDL
# text. No mocks, stubs or doubles.

require "spec_helper"
require "tina4/cli"
require "tmpdir"
require "fileutils"
require "socket"
require_relative "support/real_log_capture"

# Models are TOP LEVEL with an Fkc prefix (a constant declared inside a
# describe block lands on Object and can clobber another spec file).
class FkcParent < Tina4::ORM
  table_name "fkc_parent"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :name
end

class FkcPlain < Tina4::ORM
  table_name "fkc_plain"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: FkcParent, related_name: :fkc_plains
end

class FkcNoIndex < Tina4::ORM
  table_name "fkc_noindex"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: FkcParent, related_name: :fkc_noindexes, index: false
end

class FkcCascade < Tina4::ORM
  table_name "fkc_cascade"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: FkcParent, related_name: :fkc_cascades,
                                constraint: true, on_delete: :cascade
end

class FkcSetNull < Tina4::ORM
  table_name "fkc_setnull"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: FkcParent, related_name: :fkc_setnulls,
                                constraint: true, on_delete: "set null"
end

class FkcRestrict < Tina4::ORM
  table_name "fkc_restrict"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: FkcParent, related_name: :fkc_restricts,
                                constraint: true, on_delete: :restrict
end

class FkcNoAction < Tina4::ORM
  table_name "fkc_noaction"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: FkcParent, related_name: :fkc_noactions, constraint: true
end

class FkcGhost < Tina4::ORM
  table_name "fkc_ghost"
  integer_field :id, primary_key: true, auto_increment: true
end

class FkcGhostChild < Tina4::ORM
  table_name "fkc_ghost_child"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :ghost_id, references: FkcGhost, related_name: :fkc_ghost_children, constraint: true
end

FKC_CHILDREN = %w[fkc_plain fkc_noindex fkc_cascade fkc_setnull fkc_restrict fkc_noaction
                  fkc_ghost_child fkc_book fkc_mig].freeze
FKC_PARENTS = %w[fkc_parent fkc_ghost fkc_author].freeze
FKC_ENGINES = %w[sqlite postgres mysql mssql firebird].freeze
FKC_CONSTRAINT_ENGINES = (FKC_ENGINES - %w[firebird]).freeze

RSpec.describe "Foreign key contract (ADR-0122)" do
  include RealLogCapture

  def reachable?(host, port)
    Socket.tcp(host, port, connect_timeout: 3) { true }
  rescue StandardError
    false
  end

  # A real connection to the lab engine, by the canonical TINA4_TEST_* names.
  def open_engine(engine)
    case engine
    when "sqlite"
      Tina4::Database.new("sqlite:///#{File.join(@tmp, 'fkc.db')}")
    when "firebird"
      url = ENV["TINA4_TEST_FIREBIRD_URL"]
      skip "[needs:firebird] TINA4_TEST_FIREBIRD_URL not set (needs a live Firebird)" if url.nil? || url.empty?
      Tina4::Database.new(url, username: ENV.fetch("TINA4_TEST_FIREBIRD_USERNAME", "SYSDBA"),
                               password: ENV.fetch("TINA4_TEST_FIREBIRD_PASSWORD", "masterkey"))
    else
      prefix, port, database, user, password = {
        "postgres" => ["PG", "55432", "tina4_rb", "tina4", "tina4"],
        "mysql" => ["MYSQL", "3306", "tina4_test", "tina4", "tina4"],
        "mssql" => ["MSSQL", "1433", "tina4_test", "sa", "TinaSQL123!Secure"]
      }.fetch(engine)
      host = ENV.fetch("TINA4_TEST_#{prefix}_HOST", "127.0.0.1")
      port = ENV.fetch("TINA4_TEST_#{prefix}_PORT", port).to_i
      skip "[needs:#{engine}] #{engine} unreachable at #{host}:#{port} (set TINA4_TEST_#{prefix}_*)" unless reachable?(host, port)
      Tina4::Database.new("#{engine}://#{host}:#{port}/#{ENV.fetch("TINA4_TEST_#{prefix}_DB", database)}",
                          username: ENV.fetch("TINA4_TEST_#{prefix}_USERNAME", user),
                          password: ENV.fetch("TINA4_TEST_#{prefix}_PASSWORD", password))
    end
  end

  def drop_all(db)
    (FKC_CHILDREN + FKC_PARENTS).each do |table|
      next unless db.table_exists?(table)

      db.execute("DROP TABLE #{table}")
    rescue StandardError
      begin
        db.rollback
      rescue StandardError
        nil
      end
    end
    begin
      db.execute("DELETE FROM tina4_migration WHERE migration_name LIKE ?", ["%fkc%"]) if db.table_exists?("tina4_migration")
    rescue StandardError
      nil
    end
  end

  def use_engine(engine)
    @engine = engine
    @db = open_engine(engine)
    Tina4.bind_database(@db)
    drop_all(@db)
    @db
  end

  around do |example|
    Dir.mktmpdir("tina4_fkc") do |dir|
      @tmp = dir
      example.run
    ensure
      if @db
        drop_all(@db)
        begin
          @db.close
        rescue StandardError
          nil
        end
        @db = nil
      end
    end
  end

  def scalar(row)
    row&.values&.first
  end

  # Index names on table(column), read from the engine's own catalogue.
  def indexes_on(table, column)
    rows =
      case @engine
      when "sqlite"
        @db.fetch("SELECT il.name AS n FROM pragma_index_list(?) il " \
                  "JOIN pragma_index_info(il.name) ii WHERE ii.name = ?", [table, column], limit: 1000, no_cache: true).records
      when "postgres"
        @db.fetch("SELECT i.relname AS n FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid " \
                  "JOIN pg_class t ON t.oid = x.indrelid JOIN pg_attribute a ON a.attrelid = t.oid " \
                  "AND a.attnum = ANY(x.indkey) WHERE t.relname = ? AND a.attname = ? " \
                  "AND t.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema())",
                  [table, column], limit: 1000, no_cache: true).records
      when "mysql"
        @db.fetch("SELECT index_name AS n FROM information_schema.statistics WHERE " \
                  "table_schema = DATABASE() AND table_name = ? AND column_name = ?",
                  [table, column], limit: 1000, no_cache: true).records
      when "mssql"
        @db.fetch("SELECT i.name AS n FROM sys.indexes i JOIN sys.index_columns ic ON " \
                  "ic.object_id = i.object_id AND ic.index_id = i.index_id JOIN sys.columns c ON " \
                  "c.object_id = ic.object_id AND c.column_id = ic.column_id " \
                  "WHERE i.object_id = OBJECT_ID(?) AND c.name = ?", [table, column], limit: 1000, no_cache: true).records
      else
        @db.fetch("SELECT TRIM(s.RDB$INDEX_NAME) AS n FROM RDB$INDEX_SEGMENTS s JOIN RDB$INDICES i " \
                  "ON i.RDB$INDEX_NAME = s.RDB$INDEX_NAME WHERE i.RDB$RELATION_NAME = ? " \
                  "AND TRIM(s.RDB$FIELD_NAME) = ?", [table.upcase, column.upcase], limit: 1000, no_cache: true).records
      end
    rows.map { |r| scalar(r).to_s.strip.downcase }.sort
  end

  # ON DELETE rule of every FOREIGN KEY on table, from the engine's catalogue.
  def fk_delete_rules(table)
    rows =
      case @engine
      when "sqlite"
        @db.fetch("SELECT on_delete AS r FROM pragma_foreign_key_list(?)", [table], limit: 1000, no_cache: true).records
      when "firebird"
        @db.fetch("SELECT TRIM(rc.RDB$DELETE_RULE) AS r FROM RDB$RELATION_CONSTRAINTS c " \
                  "JOIN RDB$REF_CONSTRAINTS rc ON rc.RDB$CONSTRAINT_NAME = c.RDB$CONSTRAINT_NAME " \
                  "WHERE c.RDB$RELATION_NAME = ? AND c.RDB$CONSTRAINT_TYPE = 'FOREIGN KEY'",
                  [table.upcase], limit: 1000, no_cache: true).records
      else
        scope = { "postgres" => "current_schema()", "mysql" => "DATABASE()", "mssql" => "SCHEMA_NAME()" }.fetch(@engine)
        @db.fetch("SELECT rc.delete_rule AS r FROM information_schema.referential_constraints rc " \
                  "JOIN information_schema.table_constraints tc ON tc.constraint_name = rc.constraint_name " \
                  "AND tc.constraint_schema = rc.constraint_schema WHERE tc.table_name = ? " \
                  "AND tc.constraint_type = 'FOREIGN KEY' AND tc.table_schema = #{scope}",
                  [table], limit: 1000, no_cache: true).records
      end
    rows.map { |r| scalar(r).to_s.strip.upcase }
  end

  # True when the engine accepted the row, false when it refused it.
  def saved?(model)
    result = model.save
    !(result == false || result.nil?)
  rescue StandardError
    false
  end

  # True when the engine ran the statement, false when it refused it.
  def ran?(sql, params = [])
    @db.execute(sql, params)
    true
  rescue StandardError
    begin
      @db.rollback
    rescue StandardError
      nil
    end
    false
  end

  def count(table, where = "1=1", params = [])
    scalar(@db.fetch_one("SELECT COUNT(*) AS c FROM #{table} WHERE #{where}", params, no_cache: true)).to_i
  end

  def new_parent
    parent = FkcParent.new(name: "p")
    expect(saved?(parent)).to be(true), "parent insert failed: #{parent.errors.inspect} #{@db.get_error}"
    parent
  end

  def with_children(model, n = 2)
    expect(FkcParent.create_table).to be(true)
    expect(model.create_table).to be(true), "create_table failed: #{@db.get_error}"
    parent = new_parent
    n.times { expect(saved?(model.new(parent_id: parent.id))).to be(true) }
    parent
  end

  # ── fk-index-by-default ───────────────────────────────────────────────────
  FKC_ENGINES.each do |engine|
    context "on #{engine}" do
      it "fk_column_is_indexed_by_default" do
        use_engine(engine)
        expect(FkcParent.create_table).to be(true)
        expect(FkcPlain.create_table).to be(true)
        expect(indexes_on("fkc_plain", "parent_id")).to eq(["idx_fkc_plain_parent_id"])
      end

      it "index_false_creates_no_index" do
        use_engine(engine)
        expect(FkcParent.create_table).to be(true)
        expect(FkcNoIndex.create_table).to be(true)
        expect(@db.table_exists?("fkc_noindex")).to be(true)
        expect(indexes_on("fkc_noindex", "parent_id")).to eq([])
      end

      it "create_index_if_not_exists_is_idempotent_in_migrations" do
        use_engine(engine)
        folder = File.join(@tmp, "migrations")
        FileUtils.mkdir_p(folder)
        stamp = "#{(Time.now.to_f * 1000).to_i}#{FKC_ENGINES.index(engine)}"
        index_sql = "CREATE INDEX IF NOT EXISTS idx_fkc_mig_parent_id ON fkc_mig (parent_id);\n"
        File.write(File.join(folder, "#{stamp}1_fkc_mig_table.sql"),
                   "CREATE TABLE fkc_mig (id INTEGER PRIMARY KEY AUTOINCREMENT, parent_id INTEGER);\n#{index_sql}")
        File.write(File.join(folder, "#{stamp}2_fkc_mig_again.sql"), index_sql)
        applied = Tina4::Migration.new(@db, migrations_dir: folder).migrate
        expect(applied.map { |r| r[:status] }).to eq(%w[success success]), applied.inspect
        expect(indexes_on("fkc_mig", "parent_id")).to eq(["idx_fkc_mig_parent_id"])
      end

      # ── fk-constraint-opt-in ────────────────────────────────────────────────
      it "default_field_emits_no_constraint" do
        use_engine(engine)
        expect(FkcParent.create_table).to be(true)
        expect(FkcPlain.create_table).to be(true)
        expect(fk_delete_rules("fkc_plain")).to eq([])
        # The engine accepts an orphan: nothing references fkc_parent.
        expect(saved?(FkcPlain.new(parent_id: 999_999))).to be(true)
        expect(count("fkc_plain", "parent_id = ?", [999_999])).to eq(1)
      end

      # ── fk-generated-migration ──────────────────────────────────────────────
      it "generated_fk_migration_indexes_without_constraint" do
        use_engine(engine)
        project = File.join(@tmp, "project")
        FileUtils.mkdir_p(project)
        Dir.chdir(project) do
          cli = Tina4::CLI.new
          # The child first: the generator warns that nothing creates fkc_author yet.
          expect { cli.run(["generate", "model", "FkcBook", "--fields", "title:string,author_id:fk:FkcAuthor"]) }
            .to output(/no migration creates it yet/).to_stdout
          expect { cli.run(["generate", "model", "FkcAuthor", "--fields", "name:string"]) }.to output(/Created/).to_stdout
          model = File.read(File.join(project, "src", "orm", "fkc_book.rb"))
          expect(model).to include('foreign_key_field :author_id, references: "FkcAuthor"')
          expect(model).not_to include("constraint")
        end
        applied = Tina4::Migration.new(@db, migrations_dir: File.join(project, "migrations")).migrate
        expect(applied.map { |r| r[:status] }).to eq(%w[success success]), applied.inspect
        expect(indexes_on("fkc_book", "author_id")).to eq(["idx_fkc_book_author_id"])
        expect(fk_delete_rules("fkc_book")).to eq([])
      end
    end
  end

  FKC_CONSTRAINT_ENGINES.each do |engine|
    context "on #{engine} (constraint engines)" do
      it "opted_in_constraint_refuses_orphan_insert" do
        use_engine(engine)
        expect(FkcParent.create_table).to be(true)
        expect(FkcCascade.create_table).to be(true)
        expect(fk_delete_rules("fkc_cascade")).to eq(["CASCADE"])
        expect(saved?(FkcCascade.new(parent_id: 999_999))).to be(false)
        expect(count("fkc_cascade")).to eq(0)
        parent = new_parent
        expect(saved?(FkcCascade.new(parent_id: parent.id))).to be(true)
        expect(count("fkc_cascade", "parent_id = ?", [parent.id])).to eq(1)
      end

      it "on_delete_cascade_deletes_children" do
        use_engine(engine)
        parent = with_children(FkcCascade)
        expect(ran?("DELETE FROM fkc_parent WHERE id = ?", [parent.id])).to be(true)
        expect(count("fkc_cascade", "parent_id = ?", [parent.id])).to eq(0)
        expect(count("fkc_cascade")).to eq(0)
      end

      it "on_delete_set_null_clears_the_reference" do
        use_engine(engine)
        parent = with_children(FkcSetNull)
        expect(fk_delete_rules("fkc_setnull")).to eq(["SET NULL"])
        expect(ran?("DELETE FROM fkc_parent WHERE id = ?", [parent.id])).to be(true)
        expect(count("fkc_setnull")).to eq(2)
        expect(count("fkc_setnull", "parent_id IS NULL")).to eq(2)
      end

      it "on_delete_restrict_refuses_parent_delete" do
        use_engine(engine)
        parent = with_children(FkcRestrict)
        # MSSQL has no RESTRICT; the driver writes NO ACTION, which it checks at once.
        expect(fk_delete_rules("fkc_restrict")).to eq(engine == "mssql" ? ["NO ACTION"] : ["RESTRICT"])
        expect(ran?("DELETE FROM fkc_parent WHERE id = ?", [parent.id])).to be(false)
        expect(count("fkc_parent", "id = ?", [parent.id])).to eq(1)
        expect(count("fkc_restrict", "parent_id = ?", [parent.id])).to eq(2)
      end

      it "on_delete_default_no_action_refuses_parent_delete" do
        use_engine(engine)
        parent = with_children(FkcNoAction)
        expect(fk_delete_rules("fkc_noaction")).to eq(["NO ACTION"])
        expect(ran?("DELETE FROM fkc_parent WHERE id = ?", [parent.id])).to be(false)
        expect(count("fkc_parent", "id = ?", [parent.id])).to eq(1)
        expect(count("fkc_noaction", "parent_id = ?", [parent.id])).to eq(2)
      end

      it "missing_referenced_table_fails_clearly" do
        use_engine(engine)
        expect(@db.table_exists?("fkc_ghost")).to be(false)
        result = nil
        log = capture_real_log { result = FkcGhostChild.create_table }
        expect(result).to be(false)
        expect(log).to include("fkc_ghost").and include("does not exist yet")
        expect(@db.table_exists?("fkc_ghost_child")).to be(false)
        # Parents first, and it works.
        expect(FkcGhost.create_table).to be(true)
        expect(FkcGhostChild.create_table).to be(true)
        expect(fk_delete_rules("fkc_ghost_child")).to eq(["NO ACTION"])
      end

      it "generated_fk_migration_with_action_adds_constraint" do
        use_engine(engine)
        project = File.join(@tmp, "project")
        FileUtils.mkdir_p(project)
        Dir.chdir(project) do
          cli = Tina4::CLI.new
          expect { cli.run(["generate", "model", "FkcAuthor", "--fields", "name:string"]) }.to output(/Created/).to_stdout
          expect { cli.run(["generate", "model", "FkcBook", "--fields", "title:string,author_id:fk:FkcAuthor:cascade"]) }
            .to output(/Created/).to_stdout
          model = File.read(File.join(project, "src", "orm", "fkc_book.rb"))
          expect(model).to include('foreign_key_field :author_id, references: "FkcAuthor", constraint: true, on_delete: :cascade')
        end
        applied = Tina4::Migration.new(@db, migrations_dir: File.join(project, "migrations")).migrate
        expect(applied.map { |r| r[:status] }).to eq(%w[success success]), applied.inspect
        expect(fk_delete_rules("fkc_book")).to eq(["CASCADE"])
        expect(indexes_on("fkc_book", "author_id")).to eq(["idx_fkc_book_author_id"])
        expect(ran?("INSERT INTO fkc_book (title, author_id) VALUES (?, ?)", ["orphan", 999_999])).to be(false)
      end
    end
  end

  it "mysql_constraint_leaves_exactly_one_index" do
    use_engine("mysql")
    expect(FkcParent.create_table).to be(true)
    expect(FkcCascade.create_table).to be(true)
    expect(fk_delete_rules("fkc_cascade")).to eq(["CASCADE"])
    # InnoDB made its own index for the constraint; it drops it once ours exists.
    expect(indexes_on("fkc_cascade", "parent_id")).to eq(["idx_fkc_cascade_parent_id"])
  end

  it "firebird_constraint_raises_at_create_table" do
    use_engine("firebird")
    expect(FkcParent.create_table).to be(true)
    expect { FkcCascade.create_table }.to raise_error(Tina4::ForeignKeyNotSupportedError, /Firebird/)
    expect(@db.table_exists?("fkc_cascade")).to be(false)
    # The index still applies on Firebird without the constraint.
    expect(FkcPlain.create_table).to be(true)
    expect(indexes_on("fkc_plain", "parent_id")).to eq(["idx_fkc_plain_parent_id"])
  end

  # The fixture's index_name rule. Expected values come from the Python master
  # (tina4_python.database.indexes.fk_index_name), so all four spell them alike.
  it "index_name_follows_the_fixture_rule" do
    expect(Tina4::ForeignKeyIndex.index_name("public.posts", "user_id")).to eq("idx_public_posts_user_id")
    exactly63 = Tina4::ForeignKeyIndex.index_name("a" * 25, "b" * 33)
    expect(exactly63).to eq("idx_#{'a' * 25}_#{'b' * 33}")
    expect(exactly63.length).to eq(63)
    expect(Tina4::ForeignKeyIndex.index_name("a" * 25, "b" * 34))
      .to eq("idx_aaaaaaaaaaaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbbbbbbbbbb_77d26176")
    expect(Tina4::ForeignKeyIndex.index_name("app_schema.customer_order_line_item_history",
                                             "replacement_product_variant_id"))
      .to eq("idx_app_schema_customer_order_line_item_history_replac_732b8b8e")
  end

  # ── fk-on-delete-validation (pure: the definition raises, no engine) ────────
  it "unknown_on_delete_raises_at_definition" do
    expect do
      Class.new(Tina4::ORM) do
        table_name "fkc_bad"
        foreign_key_field :parent_id, references: FkcParent, constraint: true, on_delete: :explode
      end
    end.to raise_error(ArgumentError, /cascade, set null, restrict, no action/)
    # Every accepted spelling, any case, symbol or string.
    { :cascade => "CASCADE", "CASCADE" => "CASCADE", :set_null => "SET NULL", "Set Null" => "SET NULL",
      "set_null" => "SET NULL", :restrict => "RESTRICT", :no_action => "NO ACTION", "no action" => "NO ACTION" }
      .each { |spelling, sql| expect(Tina4::ForeignKeyIndex.normalise_on_delete(spelling)).to eq(sql) }
    # The declared models carry the normalised action (nil = NO ACTION, no clause).
    expect(FkcCascade.field_definitions[:parent_id][:on_delete]).to eq("CASCADE")
    expect(FkcSetNull.field_definitions[:parent_id][:on_delete]).to eq("SET NULL")
    expect(FkcRestrict.field_definitions[:parent_id][:on_delete]).to eq("RESTRICT")
    expect(FkcNoAction.field_definitions[:parent_id][:on_delete]).to be_nil
  end

  it "on_delete_without_constraint_raises" do
    expect do
      Class.new(Tina4::ORM) do
        table_name "fkc_bad"
        foreign_key_field :parent_id, references: FkcParent, on_delete: :cascade
      end
    end.to raise_error(ArgumentError, /read-side-only/)
  end

  it "set_null_on_required_column_raises" do
    [{ required: true }, { nullable: false }].each do |opts|
      expect do
        Class.new(Tina4::ORM) do
          table_name "fkc_bad"
          foreign_key_field :parent_id, references: FkcParent, constraint: true, on_delete: :set_null, **opts
        end
      end.to raise_error(ArgumentError, /set null/)
    end
  end

  it "generated_fk_with_unknown_action_writes_nothing" do
    Dir.chdir(@tmp) do
      cli = Tina4::CLI.new
      expect { cli.run(["generate", "model", "FkcBad", "--fields", "author_id:fk:FkcAuthor:explode"]) }
        .to raise_error(SystemExit).and output(/unknown foreign key action 'explode'/).to_stderr
      expect(File.exist?(File.join(@tmp, "src", "orm", "fkc_bad.rb"))).to be(false)
      expect(Dir.glob(File.join(@tmp, "migrations", "*"))).to eq([])
      expect(Dir.glob(File.join(@tmp, "**", "*"))).to eq([])
    end
  end
end
