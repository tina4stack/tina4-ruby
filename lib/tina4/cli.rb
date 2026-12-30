# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "optparse"
require "did_you_mean" # DidYouMean::SpellChecker - suggestions for a mistyped option
require "fileutils"
require "set"
require "json"
require "tmpdir"    # Dir.mktmpdir — used by the ADR-0063 sandbox edit-hint scan
require "stringio"  # StringIO — captures generator stdout during the sandbox run
require "open3"     # Open3.capture2e — captures `ruby -c` output+status for `lint`
require_relative "port_takeover"
require_relative "batch_spawn" # Tina4::BatchSpawn - runs a tina4.cmd client with its arguments intact
require_relative "env"       # Tina4::Env.is_truthy -- resolve_config runs before lib/tina4 loads
require_relative "executable_path" # Tina4::ExecutablePath.find - PATH lookup, PATHEXT-aware
require_relative "foreign_key_index" # Tina4::ForeignKeyIndex.index_name - fk index names (ADR-0122)

module Tina4
  class CLI
    # ── Command registries — the single source of truth ─────────────────
    #
    # ONE entry per command/generator drives dispatch (#run / #cmd_generate),
    # the human help (#cmd_help), AND the machine-readable manifest
    # (`commands --json`). Add a command in ONE place and it appears in
    # dispatch, help, and discovery — there is no second list to sync. Ruby
    # mirror of the Python master's COMMANDS / GENERATORS registries
    # (tina4_python/cli/__init__.py).
    #
    #   GENERATORS[name] = { handler: :method_symbol, flags: {...}, usage: str, summary: str }
    #   COMMANDS[name]   = { handler: :method_symbol, summary: str,
    #                        flags: { name => bool }, # options #run accepts; true = takes a value.
    #                                                 # nil = not checked (`help` prints the reference whatever follows)
    #                        short?: { "p" => "port" }, # single-letter aliases (OptionParser ones)
    #                        usage?: str,          # arg/flag hint for #cmd_help (human only)
    #                        args?: [str],         # positional args for the manifest ("x?" = optional)
    #                        subcommands?: [str] } # sub-names for the manifest (generate)
    #
    # Handlers are instance-method symbols dispatched via #send: GENERATORS
    # handlers take (name, flags); COMMANDS handlers take (argv). `flags` is
    # what #check_options holds argv to before any handler runs; `generate` and
    # `queue` take theirs from GENERATORS / QUEUE_FLAGS instead.

    GENERATORS = {
      "model"      => { handler: :generate_model,      flags: { "fields" => true, "table-name" => true, "no-migration" => false }, usage: '<Name> [--fields "name:string,price:float"] [--table-name <name>]', summary: "ORM model + matching migration" },
      "route"      => { handler: :generate_route,      flags: { "model" => true, "public" => false }, usage: "<name> [--model Name] [--public]",             summary: "CRUD route file, secure by default (--public opens writes)" },
      "crud"       => { handler: :generate_crud,       flags: { "fields" => true, "table-name" => true, "public" => false, "no-templates" => false, "no-migration" => false, "skip-model" => false }, usage: '<Name> [--fields "..."] [--public] [--no-templates] [--skip-model]', summary: "Model + migration + AutoCrud-backed admin page (to_crud) + editable crud/ templates + gate test" },
      "migration"  => { handler: :generate_migration,  flags: { "fields" => true },                   usage: "<description>",                                 summary: "Timestamped migration file (UP/DOWN)" },
      "middleware" => { handler: :generate_middleware, flags: {},                                     usage: "<Name>",                                        summary: "Middleware with before/after hooks" },
      "test"       => { handler: :generate_test,       flags: { "model" => true, "public" => false }, usage: "<name> [--model Name]",                         summary: "RSpec test file" },
      "form"       => { handler: :generate_form,       flags: { "fields" => true, "table-name" => true }, usage: '<Name> [--fields "..."]',                   summary: "Form template with inputs matching model fields" },
      "view"       => { handler: :generate_view,       flags: { "fields" => true, "table-name" => true }, usage: '<Name> [--fields "..."]',                   summary: "List + detail view templates" },
      "auth"       => { handler: :generate_auth,       flags: {},                                     usage: "",                                              summary: "Login/register routes + User model + templates" },
      "service"    => { handler: :generate_service,    flags: { "every" => true, "cron" => true },    usage: '<Name> [--every 5m | --cron "..."]',            summary: "Scheduled ServiceRunner task (src/services/)" },
      "queue"      => { handler: :generate_queue,      flags: {},                                     usage: "<topic>",                                       summary: "Producer + consumer worker (src/services/)" },
      "validator"  => { handler: :generate_validator,  flags: {},                                     usage: "<Name>",                                        summary: "Request-body Validator (src/validators/)" },
      "seeder"     => { handler: :generate_seeder,     flags: { "table-name" => true },               usage: "<Model>",                                       summary: "FakeData + seed_orm seeder (seeds/)" },
      "websocket"  => { handler: :generate_websocket,  flags: {},                                     usage: "<path>",                                        summary: "Tina4.websocket handler (src/routes/)" },
      "listener"   => { handler: :generate_listener,   flags: {},                                     usage: "<event>",                                       summary: "Tina4::Events.on listener (src/listeners/)" },
    }.freeze

    # Generators that emit the ADR-0063 resolution + JSON envelope, and the
    # options every one of them accepts on top of its own.
    RESOLUTION_TARGETS = %w[model route migration middleware form view queue].freeze
    RESOLUTION_FLAGS = { "json" => false, "dry-run" => false }.freeze

    # Sub-dispatch table for the top-level `queue` command — the SINGLE source
    # for its subcommands (drives #cmd_queue dispatch AND the manifest's
    # queue.subcommands). Ruby mirror of the Python master's _QUEUE_SUBCOMMANDS.
    # Distinct from the `queue` GENERATOR, which SCAFFOLDS a consumer file.
    QUEUE_SUBCOMMANDS = {
      "work"  => :queue_work,
      "stats" => :queue_stats,
      "retry" => :queue_retry,
      "clear" => :queue_clear,
    }.freeze

    # Options per queue subcommand (name => takes a value), checked by #run.
    QUEUE_FLAGS = {
      "work"  => { "once" => false, "poll" => true, "services" => true },
      "stats" => { "json" => false },
      "retry" => {},
      "clear" => {},
    }.freeze

    # `start` / `serve` options, as cmd_start's OptionParser defines them.
    # `-h` is --host here (it predates per-command help), so only `--help` is
    # help for these two.
    SERVE_FLAGS = { "port" => true, "host" => true, "dev" => false, "managed" => false, "production" => false,
                    "no-browser" => false, "no-reload" => false, "no-kill" => false }.freeze
    SERVE_SHORT = { "p" => "port", "h" => "host", "d" => "dev" }.freeze
    SERVE_USAGE = "[-p PORT] [-h HOST] [--dev] [--no-browser] [--no-reload] [--no-kill] [--production]"

    COMMANDS = {
      "init"             => { handler: :cmd_init,             flags: { "template" => true }, usage: "[NAME]", args: ["name?"],            summary: "Initialize a new Tina4 project" },
      "start"            => { handler: :cmd_start,            flags: SERVE_FLAGS, short: SERVE_SHORT, usage: SERVE_USAGE, summary: "Start the Tina4 web server" },
      "serve"            => { handler: :cmd_start,            flags: SERVE_FLAGS, short: SERVE_SHORT, usage: SERVE_USAGE, summary: "Alias for start" },
      "migrate"          => { handler: :cmd_migrate,          flags: { "create" => true, "rollback" => true }, usage: "[--create NAME] [--rollback N]", summary: "Run database migrations" },
      "migrate:create"   => { handler: :cmd_migrate_create,   flags: { "fields" => true, **RESOLUTION_FLAGS }, usage: "<desc>", args: ["description"], summary: "Create a new migration file" },
      "migrate:status"   => { handler: :cmd_migrate_status,   flags: {},                                     summary: "Show migration status (completed and pending)" },
      "migrate:rollback" => { handler: :cmd_migrate_rollback, flags: { "steps" => true }, short: { "n" => "steps" }, usage: "[-n N]", summary: "Rollback the last batch of migrations" },
      "seed"             => { handler: :cmd_seed,             flags: { "clear" => false },                   usage: "[--clear]",                          summary: "Run all seed files in seeds/" },
      "seed:create"      => { handler: :cmd_seed_create,      flags: {},                                     usage: "NAME", args: ["name"],               summary: "Create a new seed file" },
      "test"             => { handler: :cmd_test,             flags: {},                                     summary: "Run inline tests" },
      "queue"            => { handler: :cmd_queue,            usage: "<work|stats|retry|clear> [topic]", subcommands: QUEUE_SUBCOMMANDS.keys, summary: "Run queue workers and manage jobs" },
      "build"            => { handler: :cmd_build,            flags: { "tag" => true, "file" => true },      usage: "[--tag NAME] [--file PATH]",         summary: "Build the deployable Docker image" },
      "lint"             => { handler: :cmd_lint,             flags: { "fix" => false, "no-install" => false }, usage: "[--fix] [--no-install]",          summary: "Lint src/ + app.rb (rubocop, installed dev-only on demand, else ruby -c)" },
      "version"          => { handler: :cmd_version,          flags: {},                                     summary: "Show Tina4 version" },
      "routes"           => { handler: :cmd_routes,           flags: {},                                     summary: "List all registered routes" },
      "console"          => { handler: :cmd_console,          flags: {},                                     summary: "Start an interactive console" },
      "generate"         => { handler: :cmd_generate,         usage: "<what> <name> [options]", subcommands: GENERATORS.keys, summary: "Generate scaffolding (see Generators below)" },
      "ai"               => { handler: :cmd_ai,               flags: { "all" => false },                     usage: "[--all]",                            summary: "Detect AI tools and install context files" },
      "commands"         => { handler: :cmd_commands,         flags: { "json" => false },                    usage: "[--json]",                           summary: "List available commands (add --json for machine form)" },
      "help"             => { handler: :cmd_help,             flags: nil,                                    summary: "Show this help message" },
    }.freeze

    # ── Delegation to the `tina4` client ────────────────────────────────
    #
    # `doctor`, `setup` and `deploy` are owned by the Rust `tina4` client, not by
    # any framework. `doctor` probes ALL FOUR runtimes plus package managers,
    # ports and global AI-skills currency; `setup` installs language runtimes
    # (Homebrew / Chocolatey, with UAC elevation on Windows) and scaffolds a
    # project from nothing; `deploy` writes deployment boilerplate baked into the
    # client binary. Cloning any of them into four languages would duplicate
    # hundreds of lines per language for zero new capability — and four copies
    # would immediately drift.
    #
    # So the framework CLI DELEGATES: it resolves `tina4` on PATH, runs it with
    # the same argv, and exits with the client's exit code. All four frameworks
    # reach the SAME implementation, which is a stronger parity guarantee than
    # four ports.
    #
    # Delegation is ALLOW-LISTED, never blind. The client forwards ITS unknown
    # commands to the framework CLI, so a framework that forwarded its unknowns
    # back would ping-pong an unknown command between two processes forever. This
    # closed set contains only commands the client dispatches natively, so no loop
    # is possible by construction, and a real typo still gets "Unknown command".
    #
    # There are no handlers here: #run runs `tina4 <name> <args...>` and exits
    # with its code. Keep this set closed and identical in all four frameworks.
    # Summaries are the client's own wording, verbatim. Ruby mirror of the Python
    # master's DELEGATED / _delegate_to_client.

    DELEGATED = {
      "doctor" => { summary: "Check installed languages and tools" },
      "setup"  => { summary: "Guided, menu-driven setup: install everything + scaffold a ready-to-run project" },
      "deploy" => { usage: "<docker|systemd|nginx|cpanel> [--force]", args: ["target"],
                    summary: "Generate deployment scaffolding (Dockerfile, systemd unit, nginx block, cPanel)" },
    }.freeze

    CLIENT_BINARY = "tina4"

    # Internal process marker (same class as the client's own
    # TINA4_SETUP_ELEVATED): set on the child so a client that resolves back to a
    # framework CLI is caught instead of spawning forever. NOT user configuration
    # — deliberately absent from the CLI's known_vars().
    DELEGATION_GUARD_ENV = "TINA4_CLI_DELEGATED"

    # 127 is the conventional "command not found" and covers both ways the client
    # can be unreachable (absent from PATH, or the loop guard tripping).
    EXIT_CLIENT_UNAVAILABLE = 127
    EXIT_UNKNOWN_COMMAND = 1

    CLIENT_INSTALL_HINT = <<~HINT.freeze
      Install it:  curl -fsSL https://tina4.com/install.sh | sh
      Windows:     irm https://tina4.com/install.ps1 | iex
    HINT

    # ── Field type mapping ──────────────────────────────────────────────
    FIELD_TYPE_MAP = {
      "string"   => { orm: "string_field",  sql: "VARCHAR(255)", default: "''" },
      "str"      => { orm: "string_field",  sql: "VARCHAR(255)", default: "''" },
      "int"      => { orm: "integer_field", sql: "INTEGER",      default: "0" },
      "integer"  => { orm: "integer_field", sql: "INTEGER",      default: "0" },
      "float"    => { orm: "float_field",   sql: "REAL",         default: "0" },
      "numeric"  => { orm: "float_field",   sql: "REAL",         default: "0" },
      "decimal"  => { orm: "float_field",   sql: "REAL",         default: "0" },
      "bool"     => { orm: "boolean_field", sql: "INTEGER",      default: "0" },
      "boolean"  => { orm: "boolean_field", sql: "INTEGER",      default: "0" },
      "text"     => { orm: "string_field",  sql: "TEXT",         default: "''" },
      "datetime" => { orm: "string_field",  sql: "TIMESTAMP",         default: "NULL" },
      "blob"     => { orm: "string_field",  sql: "BLOB",         default: "NULL" },
      # tina4: ADR-0122 - <column>:fk:<Model>[:<action>]; see #parse_fk_specs.
      "fk"       => { orm: "foreign_key_field", sql: "INTEGER",  default: "NULL" },
    }.freeze

    # The fourth part of an fk field spec: the ON DELETE action, which is also
    # the opt-in to a real FOREIGN KEY constraint (ADR-0122). Spec spelling ->
    # SQL keyword.
    FK_ACTIONS = {
      "cascade" => "CASCADE",
      "set_null" => "SET NULL",
      "restrict" => "RESTRICT",
      "no_action" => "NO ACTION",
    }.freeze

    def self.start(argv)
      new.run(argv)
    end

    HELP_FLAGS = %w[--help -h].freeze

    def run(argv)
      command = argv.shift || "help"
      command = "help" if HELP_FLAGS.include?(command)

      # Dispatch from the single-source-of-truth COMMANDS registry. The same
      # registry drives #cmd_help and the `commands --json` manifest, so
      # dispatch, help, and discovery never drift.
      spec = COMMANDS[command]
      if spec
        # `--help` / `-h` anywhere after a command prints that command's usage
        # and touches nothing. Handlers never looked for it, so it ran the
        # command for real: `generate model --help` wrote a model named
        # `--help`, `migrate --help` opened the database. `serve` / `start`
        # keep `-h` as --host. Delegated commands are left alone - the client
        # answers --help itself.
        if command != "help" && argv.any? { |arg| help_flags(command).include?(arg) }
          command_help(command, argv)
          return
        end
        check_options(command, argv)
        begin
          send(spec[:handler], argv)
        rescue OptionParser::ParseError => e
          # e.g. `serve --port abc`: say so, no backtrace.
          option_error(command, "#{e.message}.")
        end
      elsif DELEGATED.key?(command)
        exit delegate_to_client(command, argv)
      else
        # A genuinely unknown command is an ERROR: exit non-zero so a typo in a
        # script or CI step fails loudly instead of reporting success.
        puts "Unknown command: #{command}"
        cmd_help
        exit EXIT_UNKNOWN_COMMAND
      end
    end

    private

    # ── Per-command help and option checking ─────────────────────────────

    def help_flags(command)
      COMMANDS[command][:short]&.key?("h") ? ["--help"] : HELP_FLAGS
    end

    # Usage for one command (or one generator), from the same registries.
    def command_help(command, argv)
      if command == "generate"
        kind = argv.find { |arg| !arg.start_with?("-") }&.downcase
        if (gen = GENERATORS[kind])
          puts "Usage: tina4ruby generate #{kind} #{gen[:usage]}".rstrip
          puts "", "  #{gen[:summary]}"
          return
        end
        puts "Usage: tina4ruby generate <what> <name> [options]", "", "Generators:"
        pad = GENERATORS.keys.map(&:length).max
        GENERATORS.each { |name, spec| puts "  #{name.ljust(pad)}  #{spec[:summary]}" }
        return
      end
      spec = COMMANDS[command]
      puts "Usage: tina4ruby #{command} #{spec[:usage]}".rstrip
      puts "", "  #{spec[:summary]}"
      puts "  Subcommands: #{spec[:subcommands].join(', ')}" if spec[:subcommands]
    end

    # The options `command` accepts ({ name => takes_value }), or nil when its
    # arguments are not checked: `help` (flags: nil), or an unknown generator /
    # queue subcommand, which its handler reports.
    def accepted_options(command, argv)
      kind = argv.first.to_s.downcase
      case command
      when "generate"
        gen = GENERATORS[kind] or return nil
        RESOLUTION_TARGETS.include?(kind) ? gen[:flags].merge(RESOLUTION_FLAGS) : gen[:flags]
      when "queue"
        QUEUE_FLAGS[kind]
      else
        COMMANDS[command].fetch(:flags, {})
      end
    end

    def option_label(command, argv)
      %w[generate queue].include?(command) ? "#{command} #{argv.first.downcase}" : command
    end

    def option_error(label, message)
      puts message
      puts %(Run "tina4ruby #{label} --help" for its options.)
      exit 1
    end

    # Refuse an option the command doesn't have, or a value option given no
    # value. Both used to slip through: `--feilds` was silently dropped (the
    # model came out without its fields) and a bare `--fields` swallowed the
    # next option or crashed OptionParser.
    def check_options(command, argv)
      accepted = accepted_options(command, argv)
      return if accepted.nil?

      label = option_label(command, argv)
      short = COMMANDS[command][:short] || {}
      i = 0
      while i < argv.length
        message, consumed = option_problem(argv, i, accepted, short, label)
        if message
          puts message
          exit 1
        end
        i += consumed
      end
    end

    # Judge argv[i]: [message, nil] when it is refused, else [nil, args consumed].
    def option_problem(argv, i, accepted, short, label)
      arg = argv[i]
      return [nil, 1] unless arg.start_with?("-") && arg != "-"

      name, has_value = option_name(arg, short)
      return [unknown_option_message(arg, accepted, label), nil] unless name && accepted.key?(name)
      return [nil, 1] unless accepted[name] && !has_value

      value = argv[i + 1]
      return [nil, 2] if value && !value.start_with?("-")

      [%(Option --#{name} for "#{label}" needs a value: --#{name} <value>), nil]
    end

    # [long name, value attached?] for `--name`, `--name=value`, `-p` or `-p7147`;
    # the name is nil for a short option the command doesn't alias.
    def option_name(arg, short)
      if arg.start_with?("--")
        name, eq, = arg[2..].partition("=")
        [name, !eq.empty?]
      else
        [short[arg[1]], arg.length > 2]
      end
    end

    def unknown_option_message(arg, accepted, label)
      bare = arg.sub(/\A-+/, "").partition("=").first
      close = DidYouMean::SpellChecker.new(dictionary: accepted.keys).correct(bare).first
      %(Unknown option #{arg.partition('=').first} for "#{label}".) +
        (close ? " Did you mean --#{close}?" : "") +
        %(\nRun "tina4ruby #{label} --help" for its options.)
    end

    # Absolute path of the `tina4` client on PATH, or nil if it isn't there.
    #
    # Scans PATH directly rather than shelling out to which/where — one less
    # process and it behaves the same on every platform.
    def find_client
      windows = RUBY_PLATFORM =~ /mswin|mingw|cygwin/
      names = windows ? %W[#{CLIENT_BINARY}.exe #{CLIENT_BINARY}.cmd #{CLIENT_BINARY}.bat] : [CLIENT_BINARY]
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        next if dir.empty?

        names.each do |name|
          candidate = File.join(dir, name)
          return candidate if File.file?(candidate) && (windows || File.executable?(candidate))
        end
      end
      nil
    end

    # Run `tina4 <command> <args...>`, returning the client's exit code.
    #
    # Returns EXIT_CLIENT_UNAVAILABLE (127) with an actionable message when the
    # client is not on PATH, or when the re-entry guard shows the resolved `tina4`
    # came back to a framework CLI (a delegation loop).
    def delegate_to_client(command, args)
      if ENV[DELEGATION_GUARD_ENV] == command
        warn "  Refusing to delegate '#{command}' again — the 'tina4' on your PATH"
        warn "  resolved back to a framework CLI instead of the tina4 client."
        warn ""
        warn "  Check which 'tina4' comes first on your PATH and put the client first."
        return EXIT_CLIENT_UNAVAILABLE
      end

      client = find_client
      if client.nil?
        warn "  '#{command}' is provided by the tina4 client, which is not on your PATH."
        warn ""
        CLIENT_INSTALL_HINT.each_line { |line| warn "  #{line.chomp}" }
        warn ""
        warn "  Then run:    #{CLIENT_BINARY} #{command}"
        return EXIT_CLIENT_UNAVAILABLE
      end

      # No shell of our own, so no quoting/injection surface: the array form
      # everywhere, except a tina4.cmd / tina4.bat on Windows, which cmd.exe
      # always runs and BatchSpawn escapes every argument for. stdio is
      # inherited, so the client's interactive prompts (setup) and colour output
      # work exactly as if it had been invoked directly.
      BatchSpawn.system({ DELEGATION_GUARD_ENV => command }, client, command, *args)
      $?&.exitstatus || EXIT_CLIENT_UNAVAILABLE
    end

    # ── Helpers ──────────────────────────────────────────────────────────

    # CamelCase -> snake_case: ProductCategory -> product_category
    def to_snake_case(name)
      name.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
          .gsub(/([a-z0-9])([A-Z])/, '\1_\2')
          .downcase
    end

    # Table names that collide with SQL reserved words. `CREATE TABLE order (...)`
    # is a syntax error on every engine, and the ORM interpolates table names
    # into SQL unquoted (and hands the raw name to driver insert/update/delete),
    # so the safe fix is to never GENERATE one. The plural form is not reserved
    # and reads naturally as a table name. Mirrored from the Python master
    # (tina4-python/tina4_python/cli/__init__.py:62-75) so a `generate model`
    # in any framework picks the same table name for the same class.
    SQL_RESERVED_TABLE_NAMES = %w[
      order group user table select from where index
      key values column constraint check default primary
      foreign references unique join union having limit
      offset desc asc case when then else end and
      or not null insert update delete create drop
      alter grant revoke commit rollback view trigger
      procedure function database schema session set into
      as on by inner outer left right full natural
      using with distinct between exists like in is
      all any cross add row rows range current to
    ].to_set.freeze

    # Simple English plural, used to escape a reserved table name.
    # Mirrors `_pluralize_table` in tina4-python/tina4_python/cli/__init__.py:76.
    def pluralize_table(name)
      return "#{name[0..-2]}ies" if name.end_with?("y") &&
                                    !name.end_with?("ay", "ey", "iy", "oy", "uy")
      return "#{name}es"          if name.end_with?("s", "x", "z", "ch", "sh")

      "#{name}s"
    end

    # Class name -> singular table name: Product -> product.
    # A name colliding with a SQL reserved word is pluralised instead
    # (Order -> orders). Every generator routes through here, so the model's
    # `table_name`, the migration DDL, the routes and the tests all agree.
    def to_table_name(name)
      table = to_snake_case(name)
      SQL_RESERVED_TABLE_NAMES.include?(table) ? pluralize_table(table) : table
    end

    # Class name -> plural route/resource segment: Product -> products,
    # Order -> orders, Category -> categories. Used by generate_crud /
    # generate_form / generate_view for the URL path and the plural view
    # filename. Naive `"#{table}s"` doubled the `s` when `table` was ALREADY
    # plural from the reserved-word pluralize (Order -> orders -> orderss)
    # and produced the wrong plural for `y`-ending / sibilant-ending names
    # (Category -> categorys). This routes both through `pluralize_table`.
    def to_route_name(name)
      pluralize_table(to_snake_case(name))
    end

    # The table name a generator uses, honouring `--table-name` and speaking up
    # instead of renaming silently (issue #123). Mirrors `_resolve_table` in
    # tina4-python/tina4_python/cli/__init__.py:98.
    #
    # `announce` prints the note/warning; it is TRUE only for `generate_model`
    # (where the table is born). Composite generators (crud) let the model
    # sub-call announce, and generators that target an EXISTING table
    # (seeder/form/view) still honour `--table-name` but stay quiet so the note
    # is not repeated. `build_model_resolution` calls it with announce:false too,
    # so the envelope's table_name/migration_path equal what lands on disk.
    #
    # * `--table-name <name>` wins verbatim. If that name is ITSELF a reserved
    #   word, warn loudly: Tina4 interpolates table names UNQUOTED, so the ORM's
    #   generated SQL will fail on it and quoting it in raw SQL + migrations is
    #   now the developer's job (we do NOT silently quote — identifier quoting is
    #   a global storage invariant, not a local fix).
    # * Otherwise fall back to `to_table_name`. When that auto-pluralises a
    #   reserved-word class name (Order -> orders), print a one-line note naming
    #   the rename and the `--table-name` escape hatch, so the developer is
    #   informed rather than surprised.
    def resolve_table(name, flags = {}, announce: false)
      flags ||= {}
      override = flags["table-name"]
      # A real value only — a bare `--table-name` parses to `true` and an empty
      # `--table-name ""` to "", both of which fall through to the pluralise path
      # (parity with Python's `if override and not isinstance(override, bool)`).
      if override.is_a?(String) && !override.empty?
        if announce && SQL_RESERVED_TABLE_NAMES.include?(to_snake_case(override))
          puts "  ! table_name '#{override}' is a SQL reserved word. Tina4 interpolates " \
               "table names UNQUOTED, so the ORM's generated SQL will fail on it -- " \
               "quote it yourself in raw SQL and migrations."
        end
        return override
      end
      bare = to_snake_case(name)
      if SQL_RESERVED_TABLE_NAMES.include?(bare)
        table = pluralize_table(bare)
        if announce
          puts "  · '#{bare}' is a SQL reserved word; using table_name '#{table}' " \
               "(Tina4 interpolates table names unquoted). Override with --table-name <name>."
        end
        return table
      end
      bare
    end

    # Called without --fields, the generators fall back to a single `name`
    # string column. That default MUST be materialised here, in one place, and
    # then flow into the model, the migration, the form, the view and the spec
    # alike. It used to live only inside the model template, so `generate model
    # X` / `generate crud X` wrote a model declaring `name` while the migration
    # - built from the parsed field list, which was empty - created only id +
    # created_at. The first write then failed with "no such column: name".
    DEFAULT_FIELDS = [["name", "string"]].freeze

    # ADR-0063 (scaffolding envelope v1.1): `# tina4:edit <label>` in a generated
    # Ruby file, `-- tina4:edit <label>` in a generated SQL file, or
    # `{# tina4:edit <label> #}` in a generated Twig template marks a
    # first-edit spot for a developer / coding agent to fill in. The scanner
    # surfaces every match as an `edit_hints` entry in the `generate_v1_1`
    # envelope AND under "Edit these lines:" in the human stderr block.
    #
    # One regex covers all three comment styles - `//`-style (Ruby `#`), SQL
    # (`--`), and Twig (`{# ... #}`) - so the same scanner drives
    # model / migration / middleware / route AND the form + view Twig
    # generators (ADR-0063 twig-scanner parity, 3.13.121). The optional
    # `(?:\s*#\})?` tail strips the Twig closing sequence so the captured
    # label stays clean ("add fields here", not "add fields here #}").
    # Ported verbatim from tina4-php's `collectEditHintsFromContent`.
    EDIT_MARKER_RE = %r{(?://|#|--|\{\#)\s*tina4:edit[ \t]+(.+?)(?:\s*\#\})?\s*$}.freeze

    # ADR-0063 next-step catalogue: 5 short actionable lines per resolution-aware
    # verb. Rendered under "Next:" in the human block AND surfaced as
    # `resolution.next[]` in the envelope. Each entry is a `Proc` that consumes
    # the resolution so paths / class names substitute correctly. Curated (not
    # generated) so a caller sees consistent, sensible next steps.
    NEXT_STEPS = {
      "model" => lambda do |res|
        table = res["table_name"] || "resource"
        class_name = res["class_name"] || "Model"
        file_path = res["file_path"] || "src/orm/#{table}.rb"
        route = (res["routes"] || []).first || "/#{table}"
        [
          "Edit #{file_path} to add fields beyond the default 'name'",
          "Apply the migration:   tina4ruby migrate",
          "Try it:                tina4ruby serve  ->  curl http://localhost:7147#{route}",
          "Add CRUD scaffolding:  tina4ruby generate crud #{class_name} --skip-model",
          "Seed sample data:      tina4ruby generate seeder #{class_name} && tina4ruby seed",
        ]
      end,
      "route" => lambda do |res|
        file_path = res["file_path"] || "src/routes/resource.rb"
        route = (res["routes"] || []).first || "/api/resource"
        test_path = (res["test_paths"] || []).first || "spec/routes/resource_spec.rb"
        [
          "Edit #{file_path} to customise the response",
          "Try it:                tina4ruby serve  ->  curl http://localhost:7147#{route}",
          "Add real assertions:   #{test_path}",
          "Bearer-gate is on:     writes require a Bearer token (rerun with --public to open)",
          "Browse the API:        tina4ruby serve  ->  http://localhost:7147/swagger",
        ]
      end,
      "migration" => lambda do |res|
        file_path = res["file_path"] || "migrations/new_migration.sql"
        down_path = file_path.sub(/\.sql$/, ".down.sql")
        [
          "Edit #{file_path} to add columns beyond id + created_at",
          "Mirror the change in:  #{down_path}",
          "Apply it:              tina4ruby migrate",
          "Check status:          tina4ruby migrate:status",
          "Rollback if wrong:     tina4ruby migrate:rollback",
        ]
      end,
      "middleware" => lambda do |res|
        class_name = res["class_name"] || "Middleware"
        file_path = res["file_path"] || "src/middleware/middleware.rb"
        [
          "Edit #{file_path} to guard the request or shape the response",
          "Wire it into a route: middleware: [#{class_name}] on Tina4.get/post/...",
          "Wire it globally:     Tina4::Router.use(#{class_name})",
          "Prove the gate:       add a real spec covering allow + deny",
          "Chain more:           order in the middleware: [] list is registration order",
        ]
      end,
      "form" => lambda do |res|
        class_name = res["class_name"] || "Form"
        file_path = res["file_path"] || "src/templates/forms/form.twig"
        route = (res["routes"] || []).first || "/#{to_snake_case_static(class_name)}"
        [
          "Edit #{file_path} to restyle / add fields to the form",
          "Render it:             response.render(\"forms/#{File.basename(file_path)}\", { item: item })",
          "Wire it to a route:    tina4ruby generate route #{class_name}",
          "Add a matching model:  tina4ruby generate model #{class_name}",
          "Try it:                tina4ruby serve  ->  http://localhost:7147#{route}",
        ]
      end,
      "queue" => lambda do |res, name = nil|
        file_path = res["file_path"] || "src/services/topic_consumer.rb"
        slug = File.basename(file_path, ".rb").sub(/_consumer$/, "")
        # The worker and stats commands take the TOPIC the consumer listens on
        # ("send-email"), not the file slug ("send_email"): a worker on the slug
        # watches an empty queue.
        topic = name.to_s.sub(%r{^/}, "")
        topic = slug if topic.empty?
        [
          "Edit #{file_path}: implement handle_#{slug}(payload) to process ONE job",
          "Produce a job:  publish_#{slug}({ ... })",
          "Run the worker: tina4ruby queue work #{topic}",
          "Check stats:    tina4ruby queue stats #{topic}",
        ]
      end,
      "view" => lambda do |res|
        class_name = res["class_name"] || "View"
        list_path = res["file_path"] || "src/templates/pages/list.twig"
        detail_path = (res["transformations"] || []).find { |t| t["kind"] == "detail_view" }
        detail_path = detail_path ? detail_path["to"] : list_path.sub(/list\.twig$/, "detail.twig")
        route = (res["routes"] || []).first || "/#{to_snake_case_static(class_name)}"
        [
          "Edit #{list_path} for the list view (add sort / filter / pagination)",
          "Edit #{detail_path} for the detail view (add related records / actions)",
          "Wire it to a route:    tina4ruby generate route #{class_name}",
          "Add a matching model:  tina4ruby generate model #{class_name}",
          "Try it:                tina4ruby serve  ->  http://localhost:7147#{route}",
        ]
      end,
    }.freeze

    # Static helper for the NEXT_STEPS lambdas above - avoids reaching for the
    # per-instance to_snake_case when only the class name is known.
    def self.to_snake_case_static(name)
      s = name.to_s
      s.gsub(/([A-Z])(?=[A-Z][a-z])/, '\1_')
       .gsub(/([a-z\d])([A-Z])/, '\1_\2')
       .downcase
    end

    # ADR-0063: freeze `Time.now` for the duration of one `cmd_generate` call.
    # Both the resolution builders (`build_migration_resolution`,
    # `build_model_resolution`) and the actual generator (`generate_migration`)
    # embed a timestamp in the migration filename. If they call `Time.now`
    # independently, the sandbox pre-run (which drives edit_hints for dry-run
    # mode) and the real run can pick different seconds, and the envelope's
    # `file_path` would drift from the file that actually gets written. One
    # memoised timestamp per command run fixes that.
    def generate_timestamp
      @generate_timestamp ||= Time.now
    end

    def reset_generate_timestamp!
      @generate_timestamp = nil
    end

    # Parsed --fields, or the default single `name` column when none given.
    def fields_or_default(fields_str)
      parsed = parse_fields(fields_str)
      parsed.any? ? parsed : DEFAULT_FIELDS.map(&:dup)
    end

    # Parse "name:string,price:float" -> [["name","string"], ["price","float"]]
    def parse_fields(fields_str)
      return [] if fields_str.nil? || fields_str.strip.empty?

      fields_str.split(",").map do |part|
        part = part.strip
        if part.include?(":")
          name, type = part.split(":", 2)
          type = type.strip.downcase
          # The model and action of an fk spec are read by #parse_fk_specs.
          type = "fk" if type.start_with?("fk:")
          [name.strip, type]
        elsif !part.empty?
          [part.strip, "string"]
        end
      end.compact
    end

    # "author_id:fk:Author[:cascade]" -> { "author_id" => ["Author", "cascade"] }.
    #
    # tina4: ADR-0122. The model keeps its case. The optional fourth part is the
    # ON DELETE action and the opt-in to a real constraint: cascade, set_null,
    # restrict or no_action. Anything else - or a missing model - raises
    # ArgumentError, so a generator refuses before it writes a file.
    def parse_fk_specs(fields_str)
      specs = {}
      fields_str.to_s.split(",").each do |part|
        bits = part.strip.split(":").map(&:strip)
        next if bits.length < 2 || bits[1].downcase != "fk"

        if bits.length < 3 || bits[2].empty?
          raise ArgumentError, "'#{part.strip}': an fk field needs a model, e.g. #{bits[0]}:fk:Author"
        end
        action = nil
        if bits.length > 3
          action = bits[3].downcase
          unless FK_ACTIONS.key?(action) && bits.length == 4
            raise ArgumentError, "'#{part.strip}': unknown foreign key action '#{bits[3]}'; " \
                                 "use one of: #{FK_ACTIONS.keys.join(', ')}"
          end
        end
        specs[bits[0]] = [bits[2], action]
      end
      specs
    end

    # The model-file line for an fk field spec.
    def fk_field_line(fname, model, action)
      opts = action ? ", constraint: true, on_delete: :#{action}" : ""
      %(  foreign_key_field :#{fname}, references: "#{model}"#{opts})
    end

    # True when a migration in ./migrations already creates +table+.
    def migration_creates_table?(table)
      return false unless Dir.exist?("migrations")

      pattern = /CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?#{Regexp.escape(table)}\b/i
      Dir.glob(File.join("migrations", "*.sql")).any? do |file|
        next false if file.end_with?(".down.sql")

        File.read(file, encoding: "UTF-8", invalid: :replace, undef: :replace).match?(pattern)
      end
    end

    # Canonical AI-FILL placeholder block for a LOGIC-shaped stub.
    #
    # A tight, grounded *fill-spec* — not a vague ``# TODO`` — so a coding agent
    # (or dev) completes it correctly and idiomatically. `raise
    # NotImplementedError` makes an unfilled scaffold fail LOUD, and the
    # greppable AI-FILL banner lets a human/agent jump to every gap in a file.
    # <= 6 comment lines; `Use:` names only REAL tina4-ruby symbols (verified in
    # the framework source, file:line).
    #
    #   <indent># ─── AI-FILL: <fn> ───────────────────────────
    #   <indent># Intent:  <what this must do>
    #   <indent># Given:   <inputs + shape>
    #   <indent># Use:     <named REAL Tina4 API — the idiomatic path>
    #   <indent># Return:  <exact return value + status>
    #   <indent># Ground:  tina4_context("<intent>", "ruby") · skill tina4-developer-ruby
    #   <indent>raise NotImplementedError, "<feature>: <what>"   # remove when done
    #   <indent># ─────────────────────────────────────────────
    def ai_fill(fn, intent, use, raise_msg, given: nil, ret: nil, ground: nil, indent: "  ")
      bar = "─" * 60
      head = "#{indent}# ─── AI-FILL: #{fn} "
      head += "─" * [4, 66 - head.length].max
      # ADR-0063: prepend a `# tina4:edit <label>` machine-readable pointer so a
      # tool can surface WHERE this stub needs custom logic without parsing the
      # AI-FILL banner. `intent` is the developer-facing TODO — reuse it as the
      # label (short, actionable, no period).
      lines = ["#{indent}# tina4:edit  #{intent}", head, "#{indent}# Intent:  #{intent}"]
      lines << "#{indent}# Given:   #{given}" if given
      lines << "#{indent}# Use:     #{use}"
      lines << "#{indent}# Return:  #{ret}" if ret
      lines << "#{indent}# Ground:  #{ground}" if ground
      lines << "#{indent}raise NotImplementedError, #{raise_msg.inspect}   # remove when done"
      lines << "#{indent}# #{bar}"
      lines.join("\n") + "\n"
    end

    # Lighter EXTEND marker for CRUD-shaped WORKING code. Marks the natural
    # extension point in generated code that already runs — NO
    # NotImplementedError (the boilerplate IS the feature); just a greppable hint
    # at where custom validation / business rules go.
    def extend_marker(note, hint = "", indent: "  ")
      head = "#{indent}# ─── EXTEND: #{note} "
      head += "─" * [4, 66 - head.length].max
      # ADR-0063: `# tina4:edit <label>` is the machine-readable partner of the
      # ─── EXTEND banner. `note` is the human-shaped TODO — reuse it verbatim.
      out = "#{indent}# tina4:edit  #{note}\n"
      out += head + "\n"
      out += "#{indent}# #{hint}\n" unless hint.to_s.empty?
      out
    end

    # Parse a --every duration ('5m', '30s', '2h', '1d', or bare seconds) ->
    # seconds. Falls back to 60s on an empty/unparseable value so a scaffold
    # always has a valid interval for Tina4.service(interval: ...).
    def parse_every(every)
      return 60 if every.nil? || every == true
      every = every.to_s.strip.downcase
      return 60 if every.empty?
      units = { "s" => 1, "m" => 60, "h" => 3600, "d" => 86400 }
      unit = every[-1]
      if units.key?(unit)
        [1, (every[0..-2].to_f * units[unit]).to_i].max
      else
        n = every.to_f
        n.positive? ? [1, n.to_i].max : 60
      end
    rescue StandardError
      60
    end

    # Parse --key value and --flag from args. Returns [flags_hash, positional_array]
    def parse_flags(args)
      # Boolean-only flags that never take a value argument
      boolean_flags = %w[no-browser no-reload production managed all clear dev json public no-migration once dry-run fix no-install]

      flags = {}
      positional = []
      i = 0
      while i < args.length
        if args[i].start_with?("--") && args[i].include?("=")
          key, _, value = args[i][2..].partition("=")
          flags[key] = value
          i += 1
        elsif args[i].start_with?("--")
          key = args[i][2..]
          if boolean_flags.include?(key)
            flags[key] = true
            i += 1
          elsif i + 1 < args.length && !args[i + 1].start_with?("--")
            flags[key] = args[i + 1]
            i += 2
          else
            flags[key] = true
            i += 1
          end
        else
          positional << args[i]
          i += 1
        end
      end
      [flags, positional]
    end

    # Kill any process listening on the given port. Returns true if killed.
    # True when this process is running inside a container.
    #
    # Reclaiming a port makes sense on a dev machine, where a previous
    # `tina4 serve` may still hold it. Inside a container the server IS the
    # container, so there is no stale sibling to reclaim from -- and trying is
    # actively dangerous (see #kill_process_on_port).
    # Container detection lives in the shared takeover module now; kept as an
    # instance method so existing callers/specs resolve it on the CLI.
    def in_container?
      Tina4::PortTakeover.in_container?
    end

    # Thin wrapper over the shared Tina4::PortTakeover.selectable_pids so the CLI
    # and the runtime bind-failure path share ONE implementation.
    def selectable_pids(lsof_output, me, my_group = nil)
      Tina4::PortTakeover.selectable_pids(lsof_output, me, my_group)
    end

    # Reclaim `port` from a stale Tina4 dev server, only when it is safe.
    #
    # Routes through the shared identity-checked takeover (TAKEOVER-DEC-01/02): a
    # holder is signalled ONLY when a Tina4 dev server recorded its PID in the
    # per-port PID file. A foreign holder is left running and a clear message is
    # printed; takeover is also skipped in a container, outside dev mode, and when
    # opted out (TINA4_NO_TAKEOVER / --no-kill). `host` is the address serve will
    # bind; when given, a port that binds there is reported as free, not "in use".
    # Returns true only when a Tina4 holder was actually signalled.
    def kill_process_on_port(port, host = nil)
      result = Tina4::PortTakeover.take_over_port(
        port, dev: Tina4::PortTakeover.dev?, no_takeover: Tina4::PortTakeover.no_takeover_opted_out?, host: host
      )
      if result.reclaimed?
        puts "  #{result.message}"
        return true
      end
      puts "  #{result.message}" if result.refused? && !result.message.empty?
      false
    end

    # ── init ──────────────────────────────────────────────────────────────

    def cmd_init(argv)
      options = { template: "default" }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: tina4ruby init [PATH] [options]"
        opts.on("--template TEMPLATE", "Project template (default: default)") { |v| options[:template] = v }
      end
      parser.parse!(argv)

      name = argv.shift || "."
      dir = File.expand_path(name)
      FileUtils.mkdir_p(dir)

      project_name = File.basename(dir)
      create_project_structure(dir)
      create_sample_files(dir, project_name)

      puts "\nProject scaffolded at #{dir}"
      if name == "."
        puts "  bundle install"
        puts "  ruby app.rb"
      else
        puts "  cd #{dir}"
        puts "  bundle install"
        puts "  ruby app.rb"
      end
    end

    # ── start ─────────────────────────────────────────────────────────────

    def cmd_start(argv)
      options = { port: nil, host: nil, dev: false, no_browser: false, no_reload: false, production: false,
                  managed: false }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: tina4ruby start [options]"
        opts.on("-p", "--port PORT", Integer, "Port (default: 7147)") { |v| options[:port] = v }
        opts.on("-h", "--host HOST", "Host (default: 0.0.0.0)") { |v| options[:host] = v }
        opts.on("-d", "--dev", "Enable dev mode with auto-reload") { options[:dev] = true }
        # --managed says the Rust CLI owns this process (it supervises, watches
        # files, and compiles SCSS, so the framework must not duplicate any of
        # it). "managed" was already declared in boolean_flags above, but this
        # parser never accepted it, so `tina4ruby serve --managed` died with
        # OptionParser::InvalidOption -- which is precisely how the Rust CLI
        # invokes PHP. That mismatch is why Ruby could not be launched through
        # the shared launcher the other frameworks use.
        opts.on("--managed", "Running under the tina4 CLI supervisor") { options[:managed] = true }
        opts.on("--production", "Production mode: Puma if the app bundles it, else the built-in server") { options[:production] = true }
        opts.on("--no-browser", "Do not open browser on start") { options[:no_browser] = true }
        opts.on("--no-reload", "Disable file watcher / live-reload") { options[:no_reload] = true }
        opts.on("--no-kill", "Never take over the port from a stale dev server") { options[:no_kill] = true }
      end
      parser.parse!(argv)

      # --no-browser from env (TINA4_NO_BROWSER=true)
      no_browser_env = ENV.fetch("TINA4_NO_BROWSER", "").downcase
      if no_browser_env.match?(/\A(true|1|yes)\z/)
        options[:no_browser] = true
      end

      # --no-reload flag sets TINA4_NO_RELOAD so the existing env check picks it up
      if options[:no_reload]
        ENV["TINA4_NO_RELOAD"] = "true"
      end

      # --no-kill opts out of port takeover for the whole process, so the CLI
      # path here AND the runtime bind-failure fallback both honour it
      # (TAKEOVER-DEC-03).
      ENV["TINA4_NO_TAKEOVER"] = "true" if options[:no_kill]

      # Priority: CLI flag > ENV var > default
      options[:port] = resolve_config(:port, options[:port])
      options[:host] = resolve_config(:host, options[:host])

      # Kill existing process on port
      kill_process_on_port(options[:port], options[:host])

      require_relative "../tina4"

      # --production turns debug off: the explicit flag beats .env and the
      # environment (ADR-0041, ADR-0079 s3). Set before the env files load,
      # which are first-wins. It used to only choose Puma.
      ENV["TINA4_DEBUG"] = "false" if options[:production]

      root_dir = Dir.pwd
      Tina4.initialize!(root_dir)

      # Built-in routes (Frond live). Shared with Tina4.run! so the two entry
      # points cannot drift again -- they did, and app.rb served 404 on /health
      # for it. Idempotent, so calling it here is safe.
      Tina4.register_builtin_routes!

      # Load route files
      load_routes(root_dir)

      # Every route is registered now: fix the health/readiness settings, refuse
      # an app route on a reserved path, start the uptime clock (ADR-0046).
      Tina4::Health.boot!

      # A middleware without a hook would never run: a guard that guards nothing.
      # Raises Tina4::MiddlewareConfigError, which stops the boot (ADR-0123).
      Tina4::Middleware.assert_hooks!

      # File watching is handled by the Rust CLI (tina4 serve). The framework
      # only needs POST /__dev/api/reload to update the mtime counter for browser polling.
      # No internal file watcher.

      app = Tina4::RackApp.new(root_dir: root_dir)

      is_debug = Tina4::Env.is_truthy(ENV["TINA4_DEBUG"])

      # Puma only with --production AND only when the app bundles it
      # (ADR-0067); otherwise Tina4's built-in server, in development and
      # production alike. Same production server, same shutdown contract as Tina4.run! - one
      # implementation, so the two entry points cannot drift again (the old
      # copy here claimed "we handle DB cleanup" and did no cleanup at all).
      # TINA4_DEFAULT_WEBSERVER=TRUE pins the built-in server even with
      # --production.
      if options[:production] && !Tina4.builtin_webserver_pinned? && Tina4.puma_available?
        Tina4.start_puma_server(app, host: options[:host], port: options[:port])
        return
      end

      server = Tina4::WebServer.new(app, host: options[:host], port: options[:port])
      server.start
    end

    # ── migrate ───────────────────────────────────────────────────────────

    # The migrate commands cannot do their job without a database, so they
    # fail. Tina4.initialize! logs a connection error and leaves
    # Tina4.database nil, and returning here used to exit 0 -- a deploy whose
    # database URL was wrong, or missing, went on as though it had migrated.
    def exit_without_database
      if ENV["TINA4_DATABASE_URL"].to_s.strip.empty?
        warn "No database configured. Set TINA4_DATABASE_URL in your .env file."
      else
        warn "Database unavailable: TINA4_DATABASE_URL is set but could not be opened (see the error above)."
      end
      exit 1
    end

    def cmd_migrate(argv)
      options = {}
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: tina4ruby migrate [options]"
        opts.on("--create NAME", "Create a new migration") { |v| options[:create] = v }
        opts.on("--rollback N", Integer, "Rollback N migrations") { |v| options[:rollback] = v }
      end
      parser.parse!(argv)

      require_relative "../tina4"
      Tina4.initialize!(Dir.pwd)

      db = Tina4.database || exit_without_database

      migration = Tina4::Migration.new(db)

      if options[:create]
        path = migration.create(options[:create])
        puts "Created migration: #{path}"
      elsif options[:rollback]
        migration.rollback(options[:rollback])
        puts "Rolled back #{options[:rollback]} migration(s)"
      else
        results = migration.run
        if results.empty?
          puts "No pending migrations"
        else
          results.each do |r|
            status_icon = r[:status] == "success" ? "OK" : "FAIL"
            puts "  [#{status_icon}] #{r[:name]}"
          end
          # FAIL-FAST: a failed migration must give CI a non-zero exit (parity
          # with the Python master). Only the startup auto-migration hook
          # swallows failures; the explicit CLI does not.
          exit 1 if results.any? { |r| r[:status] == "failed" }
        end
      end
    end

    # ── migrate:create ───────────────────────────────────────────────────

    # Create a new timestamped migration file (UP .sql + .down.sql). The
    # description can be human prose ("add users table") — it is slugified into
    # a snake_case name ("add_users_table") and then handed to the SAME
    # resolution-aware generator that backs `tina4ruby generate migration`, so
    # both CLI paths emit the ADR-0063 `generate_v1_1` envelope with matching
    # `edit_hints[]`, `next[]`, human resolution block, and the same
    # `# tina4:edit` markers in the generated .sql files. The only intentional
    # difference is `emit_test: false` — `migrate:create` never co-emits a
    # test file, preserving its "just a migration" semantics. CHEAP +
    # database-free: it never boots the app, opens a DB, or writes a tracking
    # row.
    #
    # Accepts `--json` and `--dry-run` (same as `generate migration`); anything
    # else is treated as description tokens joined with a space (parity with
    # Python's `" ".join(args)`).
    def cmd_migrate_create(argv)
      argv = argv || []
      flags, positional = parse_flags(argv)
      json_mode = flags.delete("json") ? true : false
      dry_run   = flags.delete("dry-run") ? true : false

      description = positional.join(" ").strip
      if description.empty?
        puts "Usage: tina4ruby migrate:create <description>"
        exit 1
      end

      # Slugify the human description into a snake_case migration NAME so the
      # filename matches what `generate migration <name>` would produce, and
      # so the generator's `create_X` schema-awareness fires when the
      # description starts with "create <thing>". Regex + downcase mirrors the
      # Python master's `re.sub(r'[^a-z0-9]+', '_', desc, flags=re.I).lower()`
      # convention that the four frameworks share for migration filenames.
      name = description.gsub(/[^a-z0-9]+/i, "_").downcase.gsub(/^_|_$/, "")

      # Fresh timestamp per command run so the sandbox pre-run (edit_hints)
      # and the real generator agree on the same second — ADR-0063.
      reset_generate_timestamp!

      run_resolution_aware_generator(
        "migration", name, flags,
        json_mode: json_mode,
        dry_run: dry_run,
        gen_spec: GENERATORS["migration"],
        generator_kwargs: { emit_test: false, description: description }
      )
    end

    # ── migrate:status ─────────────────────────────────────────────────────

    def cmd_migrate_status(_argv)
      require_relative "../tina4"
      Tina4.initialize!(Dir.pwd)

      db = Tina4.database || exit_without_database

      migration = Tina4::Migration.new(db)
      info = migration.status

      puts "\nMigration Status"
      puts "-" * 60

      if info[:completed].any?
        puts "\nCompleted:"
        info[:completed].each { |name| puts "  [OK] #{name}" }
      end

      if info[:pending].any?
        puts "\nPending:"
        info[:pending].each { |name| puts "  [  ] #{name}" }
      end

      if info[:completed].empty? && info[:pending].empty?
        puts "  No migrations found."
      end

      puts "-" * 60
      puts "  Completed: #{info[:completed].length}  Pending: #{info[:pending].length}\n"
    end

    # ── migrate:rollback ───────────────────────────────────────────────────

    def cmd_migrate_rollback(argv)
      options = { steps: 1 }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: tina4ruby migrate:rollback [options]"
        opts.on("-n", "--steps N", Integer, "Number of batches to rollback (default: 1)") { |v| options[:steps] = v }
      end
      parser.parse!(argv)

      require_relative "../tina4"
      Tina4.initialize!(Dir.pwd)

      db = Tina4.database || exit_without_database

      migration = Tina4::Migration.new(db)
      results = migration.rollback(options[:steps])

      if results.empty?
        puts "Nothing to rollback."
      else
        results.each do |r|
          status_icon = r[:status] == "rolled_back" ? "OK" : "FAIL"
          puts "  [#{status_icon}] #{r[:name]}"
        end
        puts "Rolled back #{results.length} migration(s)."
      end
    end

    # ── seed ──────────────────────────────────────────────────────────────

    def cmd_seed(argv)
      options = { clear: false }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: tina4ruby seed [options]"
        opts.on("--clear", "Clear tables before seeding") { options[:clear] = true }
      end
      parser.parse!(argv)

      require_relative "../tina4"
      Tina4.initialize!(Dir.pwd)
      load_routes(Dir.pwd)
      # seeder.rb is autoloaded only through Tina4::FakeData, so Tina4.seed_dir
      # does not exist until it is loaded: without this line `tina4ruby seed`
      # died with NoMethodError before running a single seed file.
      require_relative "seeder"
      # ADR-0108: the first seed file that raises stops the run and exits 1,
      # so a failed seeder fails `tina4 seed` (the client propagates the code).
      begin
        executed = Tina4.seed_dir(seed_folder: "seeds", clear: options[:clear])
      rescue Tina4::SeedError => e
        e.completed.each { |path| puts "  Seeded: #{File.basename(path)}" }
        warn "  #{e.message}"
        exit 1
      end
      executed.each { |path| puts "  Seeded: #{File.basename(path)}" }
    end

    # ── seed:create ───────────────────────────────────────────────────────

    def cmd_seed_create(argv)
      name = argv.shift
      unless name
        puts "Usage: tina4ruby seed:create NAME"
        exit 1
      end

      dir = File.join(Dir.pwd, "seeds")
      FileUtils.mkdir_p(dir)

      existing = Dir.glob(File.join(dir, "*.rb")).select { |f| File.basename(f)[0] =~ /\d/ }.sort
      numbers = existing.map { |f| File.basename(f).match(/^(\d+)/)[1].to_i }
      next_num = numbers.empty? ? 1 : numbers.max + 1

      clean_name = name.strip.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/^_|_$/, "")
      filename = format("%03d_%s.rb", next_num, clean_name)
      filepath = File.join(dir, filename)

      File.write(filepath, <<~RUBY)
        # Seed: #{name.strip}
        #
        # This file is executed by `tina4ruby seed`.
        # Use Tina4.seed_orm or Tina4.seed_table to populate data.
        #
        # Examples:
        #   Tina4.seed_orm(User, count: 50)
        #   Tina4.seed_table("audit_log", { action: :string, created_at: :datetime }, count: 100)
      RUBY

      puts "Created seed file: #{filepath}"
    end

    # ── test ──────────────────────────────────────────────────────────────

    def cmd_test(argv)
      require_relative "../tina4"
      Tina4.initialize!(Dir.pwd)

      # Load test files
      test_dirs = %w[tests test spec src/tests]
      test_dirs.each do |dir|
        test_dir = File.join(Dir.pwd, dir)
        next unless Dir.exist?(test_dir)
        Dir.glob(File.join(test_dir, "**/*_test.rb")).sort.each { |f| load f }
        Dir.glob(File.join(test_dir, "**/test_*.rb")).sort.each { |f| load f }
      end

      # Also load inline tests from routes
      load_routes(Dir.pwd)

      results = Tina4::Testing.run_all
      exit(1) if results[:failed] > 0 || results[:errors] > 0
    end

    # ── queue ─────────────────────────────────────────────────────────────
    #
    # Top-level `queue` command — wires straight to the real Tina4::Queue (lite
    # /file backend by default; RabbitMQ/Kafka/MongoDB via TINA4_QUEUE_BACKEND).
    # `stats`, `retry` and `clear` operate on the queue without starting a
    # server; `work` runs the app's consumer for a topic. Distinct from
    # `generate queue`, which SCAFFOLDS a consumer file. Mirrors the Python
    # master's `queue` command.
    #
    #   tina4ruby queue work  [topic] [--once] [--poll N] [--services DIR]
    #   tina4ruby queue stats [topic] [--json]
    #   tina4ruby queue retry [topic]
    #   tina4ruby queue clear [status] [topic]
    def cmd_queue(argv)
      argv ||= []
      if argv.empty?
        puts "Usage: tina4ruby queue <work|stats|retry|clear> [options]"
        puts "  Subcommands: #{QUEUE_SUBCOMMANDS.keys.join(', ')}"
        exit 1
      end

      sub = argv[0].downcase
      handler = QUEUE_SUBCOMMANDS[sub]
      if handler.nil?
        puts "Unknown queue subcommand: #{sub}"
        puts "  Available: #{QUEUE_SUBCOMMANDS.keys.join(', ')}"
        exit 1
      end
      send(handler, argv[1..])
    end

    # Load the framework classes (Queue, backends, ServiceRunner) WITHOUT
    # booting the app (no route discovery, no server, no auto-migrate), then
    # load .env — mirrors the Python master's _load_env() before queue ops.
    def load_queue_runtime
      require_relative "../tina4"
      Tina4::Env.load_env(Dir.pwd)
    end

    # Resolve the per-job handler a consumer declares for `topic`.
    #
    # A consumer scaffolded by `generate queue <topic>` registers a daemon
    # service via Tina4.service(..., topic:, handle:). When its `topic` matches,
    # `queue work` drives that per-job `handle` callable so THIS command owns the
    # poll loop (honouring --poll / the bounded --once drain) instead of the
    # consumer's own endless loop. Returns the callable, or nil when no consumer
    # in `services_dir` targets this topic. Ruby parity for the Python master's
    # _resolve_queue_handler (which reads a module-level `service` dict).
    def resolve_queue_handler(services_dir, topic)
      dir = File.expand_path(services_dir, Dir.pwd)
      return nil unless Dir.exist?(dir)

      Dir.glob(File.join(dir, "*.rb")).sort.each do |file|
        next if File.basename(file).start_with?("_")
        begin
          load file
        rescue StandardError, ScriptError
          next # a broken sibling must not sink the worker
        end
      end

      Tina4::ServiceRunner.list.each do |svc|
        options = svc[:options] || {}
        handle = options[:handle]
        return handle if options[:topic].to_s == topic.to_s && handle.respond_to?(:call)
      end
      nil
    end

    # Run a consumer loop that pops and processes jobs on a topic.
    #
    #   tina4ruby queue work [topic] [--once] [--poll N] [--services DIR]
    #
    # Long-running by default (polls every --poll seconds, 1.0 default; Ctrl-C to
    # stop). --once does a single-pass drain — it processes every currently
    # available job then exits (poll interval 0). The per-job handler is resolved
    # from the app's consumer for this topic (see #resolve_queue_handler); with no
    # handler it drains and acks with a warning rather than inventing behaviour.
    def queue_work(argv)
      load_queue_runtime
      flags, positional = parse_flags(argv)
      topic = positional[0] || "default"
      once = flags["once"] ? true : false

      poll =
        if once
          0.0 # single-pass: consume() returns as soon as the topic is empty
        else
          poll_raw = flags["poll"].to_s.strip
          if poll_raw.empty? || poll_raw == "true"
            1.0
          else
            begin
              Float(poll_raw)
            rescue ArgumentError
              1.0
            end
          end
        end

      services_dir = flags["services"]
      services_dir = ENV["TINA4_SERVICE_DIR"] || "src/services" unless services_dir.is_a?(String)

      handler = resolve_queue_handler(services_dir, topic)
      queue = Tina4::Queue.new(topic: topic)

      if handler.nil?
        puts "  ⚠ No consumer handler found for topic '#{topic}' in #{services_dir}."
        puts "    Scaffold one with: tina4ruby generate queue #{topic}"
        puts "    Draining (consume + ack) without processing."
      end

      mode = once ? "single-pass drain" : format("polling every %gs (Ctrl-C to stop)", poll)
      puts "  Queue worker on '#{topic}' — #{mode}..."

      processed = 0
      failed = 0
      begin
        queue.consume(topic, poll_interval: poll) do |job|
          begin
            handler.call(job.payload) unless handler.nil?
            job.complete
            processed += 1
          rescue StandardError, NotImplementedError => e
            # A bad job nacks (retry / dead-letter), the worker lives on —
            # parity with the Python master's `except Exception`. NotImplemented-
            # Error is a ScriptError (not a StandardError) in Ruby, so name it
            # explicitly: an UNFILLED `generate queue` scaffold stub raises it and
            # must nack the job, not crash the worker. Interrupt (Ctrl-C) is
            # neither, so it still propagates to the outer stop handler.
            job.fail(e.message)
            failed += 1
          end
        end
      rescue Interrupt
        puts "\n  Interrupted — stopping worker."
      end

      puts "  Processed #{processed} job(s), #{failed} failed on '#{topic}'."
    end

    # Print pending / in-flight / failed / dead-letter / completed counts.
    #
    #   tina4ruby queue stats [topic] [--json]
    def queue_stats(argv)
      require "json"
      load_queue_runtime
      flags, positional = parse_flags(argv)
      topic = positional[0] || "default"

      queue = Tina4::Queue.new(topic: topic)
      stats = {
        "topic"     => topic,
        "pending"   => queue.size(status: "pending"),      # waiting to run
        "reserved"  => queue.size(status: "reserved"),     # popped, not yet acked
        "failed"    => queue.failed.length,                # failed once, still retrying
        "dead"      => queue.size(status: "dead"),         # exhausted retries (dead-letter)
        "completed" => queue.size(status: "completed"),    # terminal-completed (0 on file backend)
      }

      if flags.key?("json")
        puts JSON.pretty_generate(stats)
        return
      end

      puts
      puts "  Queue '#{topic}'"
      puts "    pending    #{stats['pending']}"
      puts "    reserved   #{stats['reserved']}    (in-flight)"
      puts "    failed     #{stats['failed']}    (retrying)"
      puts "    dead       #{stats['dead']}    (dead-letter)"
      puts "    completed  #{stats['completed']}"
      puts
    end

    # Re-queue failed and dead-letter jobs so they run again.
    #
    #   tina4ruby queue retry [topic]
    #
    # Revives every dead-letter job (manual override, regardless of attempt
    # count) and re-queues any failed-but-still-eligible jobs.
    def queue_retry(argv)
      load_queue_runtime
      _flags, positional = parse_flags(argv)
      topic = positional[0] || "default"

      queue = Tina4::Queue.new(topic: topic)

      # max_retries: 0 => every job in the dead-letter store, whatever its
      # attempt count (matches what stats/size("dead") reports).
      dead = queue.dead_letters(max_retries: 0)
      revived = dead.count { |job| queue.retry(queue_job_id(job)) }
      # Any failed-but-retryable jobs still under the limit.
      requeued = queue.retry_failed

      total = revived + requeued
      puts "  Re-queued #{total} job(s) on '#{topic}' (#{revived} dead-letter, #{requeued} failed)."
    end

    # Purge jobs of a given status (default: completed).
    #
    #   tina4ruby queue clear [status] [topic]
    #
    # status is one of pending / reserved / completed / failed / dead. The
    # default 'completed' clears finished jobs; pass e.g. `queue clear pending`
    # or `queue clear dead orders` to purge another status / topic.
    def queue_clear(argv)
      load_queue_runtime
      _flags, positional = parse_flags(argv)
      status = positional[0] || "completed"
      topic = positional[1] || "default"

      queue = Tina4::Queue.new(topic: topic)
      removed = queue.purge(status)
      puts "  Cleared #{removed} '#{status}' job(s) from '#{topic}'."
    end

    # Extract a job id from either a raw backend Hash or a Job object, so
    # `queue retry` works regardless of what a backend's dead_letters returns.
    def queue_job_id(job)
      return job.id if job.respond_to?(:id)
      job["id"] || job[:id]
    end

    # ── build ─────────────────────────────────────────────────────────────
    #
    # Build the deployable Docker image for this Tina4 app. A Tina4 app deploys
    # as a container (`tina4ruby init` scaffolds a Dockerfile), so `build`
    # produces THAT artifact — it shells out to the `docker` CLI (no new gem)
    # and fails loud with guidance when there is no Dockerfile or docker is not
    # on PATH. Mirrors the Python master's `build`.
    #
    #   tina4ruby build                    # docker build -t <dir>:latest .
    #   tina4ruby build --tag myapp:1.2     # explicit image tag
    #   tina4ruby build --file docker/Dockerfile
    def cmd_build(argv)
      flags, _positional = parse_flags(argv)

      tag = flags["tag"]
      unless tag.is_a?(String) && !tag.empty?
        # Default tag: <project-folder>:latest, lower-cased (docker repo names
        # must be lowercase). Fall back to a sane name for an unnamed cwd.
        base = File.basename(Dir.pwd).downcase
        base = "tina4app" if base.empty?
        tag = "#{base}:latest"
      end

      dockerfile = flags["file"].is_a?(String) ? flags["file"] : "Dockerfile"
      unless File.file?(dockerfile)
        puts "  ✗ No #{dockerfile} found."
        puts "  A Tina4 app deploys as a container. Scaffold a Dockerfile first:"
        puts "      tina4 deploy docker        (or: tina4ruby init)"
        exit 1
      end

      docker = which_executable("docker")
      if docker.nil?
        puts "  ✗ docker was not found on PATH."
        puts "  Install Docker to build the deployable image, or build manually:"
        puts "      docker build -t #{tag} -f #{dockerfile} ."
        exit 1
      end

      puts "  Building image #{tag} from #{dockerfile} ..."
      ok = system(docker, "build", "-t", tag, "-f", dockerfile, ".")
      unless ok
        code = ($?&.exitstatus) || 1
        puts "  ✗ docker build failed (exit #{code})"
        exit code
      end
      puts "  ✓ Built image #{tag}"
      puts "  Run: docker run -p 7147:7147 #{tag}"
    end

    # ── lint ──────────────────────────────────────────────────────────────
    #
    # Lint the project's source. The framework ships NO linter (so a Tina4 app
    # stays zero-dependency); `tina4ruby lint` uses the project's own rubocop and
    # INSTALLS it as a DEV dependency on demand when it is absent. Layers:
    #
    #   * rubocop present (bundled via the project Gemfile, or on PATH): run it.
    #     `--fix` runs `rubocop -a` (safe autocorrect). rubocop reports syntax
    #     too, so it is the whole pass when present.
    #   * rubocop absent: silently `bundle add rubocop --group development` --
    #     running `tina4ruby lint` is the consent to add it -- then run it. It
    #     lands in the development group only, never the app's runtime
    #     dependencies. `--no-install` skips this.
    #   * Baseline (zero dependency): the built-in `ruby -c` syntax parse -- no
    #     execution, nothing written, no dependency. Used with `--no-install` or
    #     when the install cannot run (no bundler/Gemfile, offline).
    #
    # Contract (identical across all four frameworks): exit 0 = clean, non-zero =
    # findings; the summary names the tool that ran in [brackets]. Scope is the
    # user's app (`src/` recursively + `app.rb`), mirroring how `tina4ruby test`
    # runs the project's own specs -- not the framework's code. Ruby mirror of
    # the Python master's `_lint` (tina4-python/tina4_python/cli/__init__.py).
    #
    #   tina4ruby lint            # rubocop (installed dev-only on demand), else baseline
    #   tina4ruby lint --fix      # rubocop -a
    #   tina4ruby lint --no-install  # rubocop if already present, else the syntax baseline
    def cmd_lint(argv)
      flags, _positional = parse_flags(argv)
      fix = flags["fix"] == true
      no_install = flags["no-install"] == true

      rb_files = []
      rb_files.concat(Dir.glob(File.join("src", "**", "*.rb")).sort) if File.directory?("src")
      rb_files << "app.rb" if File.file?("app.rb")

      if rb_files.empty?
        puts "  lint: nothing to lint (no src/ or app.rb)."
        exit 0
      end

      rubocop = resolve_rubocop

      # Silent on-demand install: running `tina4ruby lint` is the consent to add
      # rubocop as a DEV dependency of the project. --no-install opts out (CI /
      # offline) and falls through to the zero-dependency baseline. Needs bundler
      # AND a Gemfile to mutate.
      if rubocop.nil? && !no_install
        bundle = which_executable("bundle")
        if bundle && File.file?("Gemfile")
          puts "  · rubocop not found -- adding it as a dev dependency (bundle add rubocop --group development)..."
          if system(bundle, "add", "rubocop", "--group", "development")
            rubocop = resolve_rubocop
          else
            puts "  · could not install rubocop -- using the zero-dependency syntax baseline."
          end
        end
      end

      if rubocop
        label = fix ? "rubocop -a" : "rubocop"
        command = rubocop + (fix ? ["-a"] : []) + rb_files
        ok = system(*command)   # inherits stdio — rubocop prints its own report
        if ok
          puts "  ✓ lint clean -- #{rb_files.length} file(s) [#{label}]"
          exit 0
        end
        puts "  ✗ lint failed -- #{rb_files.length} file(s) [#{label}]"
        exit 1
      end

      # Zero-dependency baseline: the built-in `ruby -c` syntax parse. No
      # execution, nothing written, no dependency added.
      puts "  · syntax baseline has no autofix (--no-install, or rubocop unavailable)." if fix

      syntax_errors = 0
      rb_files.each do |rel|
        output, status = Open3.capture2e("ruby", "-c", rel)
        next if status.success?   # "Syntax OK"

        syntax_errors += 1
        # `ruby -c` names the file+line in its first diagnostic line
        # (e.g. "ruby: src/broken.rb:2: syntax errors found (SyntaxError)"); drop
        # the redundant leading "ruby: " so the shape matches the Python master's
        # "file:lineno: msg".
        first_line = output.strip.sub(/\Aruby:\s*/, "").lines.first.to_s.rstrip
        first_line = "#{rel}: syntax error" if first_line.empty?
        puts "  ✗ #{first_line}"
      end

      if syntax_errors.positive?
        puts "  ✗ lint failed -- #{syntax_errors} syntax error(s) in #{rb_files.length} file(s) [ruby -c]"
        exit 1
      end
      puts "  ✓ lint clean -- #{rb_files.length} file(s) [ruby -c, syntax only]"
      exit 0
    end

    # Resolve a runnable rubocop for the rich lint pass. Returns the argv PREFIX
    # to invoke it (`[<bundle>, "exec", "rubocop"]` when the project's Gemfile
    # bundles it — the version the project pins — or `[<rubocop-path>]` on PATH),
    # or nil to fall back to the `ruby -c` baseline. Mirrors the Python master's
    # `_resolve_ruff` (resolve the project's OWN linter). The bundler probe
    # (`bundle exec rubocop --version`) is a REAL resolve check: exit 0 only when
    # the gem is actually in the bundle. Bundler is preferred over a bare PATH
    # rubocop because inside a bundled project the pinned version is the correct
    # one (and a bare `rubocop` may trip Bundler's "not part of the bundle").
    def resolve_rubocop
      # Only the PROJECT's own bundled rubocop counts -- linting must be
      # reproducible from the project's pinned dev dependency, NOT a stray global
      # rubocop on PATH (which would also make the on-demand install
      # non-deterministic: a global tool would preempt it). When the project has
      # none, the caller installs it dev-only via `bundle add`.
      bundle = which_executable("bundle")
      if bundle && File.file?("Gemfile") &&
         system(bundle, "exec", "rubocop", "--version", out: File::NULL, err: File::NULL)
        return [bundle, "exec", "rubocop"]
      end
      nil
    end

    # Locate an executable on PATH — the stdlib-only equivalent of Python's
    # shutil.which (no new gem). Honours PATHEXT on Windows.
    def which_executable(cmd)
      Tina4::ExecutablePath.find(cmd)
    end

    # ── version ───────────────────────────────────────────────────────────

    def cmd_version(_argv = nil)
      require_relative "version"
      puts "Tina4 Ruby v#{Tina4::VERSION}"
    end

    # ── routes ────────────────────────────────────────────────────────────

    def cmd_routes(_argv = nil)
      require_relative "../tina4"
      Tina4::Env.load_env(Dir.pwd)
      load_routes(Dir.pwd, entrypoints: false)

      puts "\nRegistered Routes:"
      puts "-" * 60
      Tina4::Router.routes.each do |route|
        auth = route.auth_handler ? " [AUTH]" : ""
        puts "  #{route.method.ljust(8)} #{route.path}#{auth}"
      end
      puts "-" * 60
      puts "Total: #{Tina4::Router.routes.length} routes\n"
    end

    # ── console ───────────────────────────────────────────────────────────

    def cmd_console(_argv = nil)
      require_relative "../tina4"
      Tina4.initialize!(Dir.pwd)
      load_routes(Dir.pwd)

      require "irb"
      IRB.start
    end

    # ── ai ────────────────────────────────────────────────────────────────

    def cmd_ai(argv)
      options = { all: false }
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: tina4ruby ai [options]"
        opts.on("--all", "Install context for ALL AI tools (non-interactive)") { options[:all] = true }
      end
      parser.parse!(argv)
      options[:all] = true if argv.first&.downcase == "all" # the Python master's bare form

      require_relative "ai"

      root_dir = Dir.pwd

      if options[:all]
        Tina4::AI.install_all(root_dir)
      else
        selection = Tina4::AI.show_menu(root_dir)
        Tina4::AI.install_selected(root_dir, selection) unless selection.empty?
      end
    end

    # ── generate ────────────────────────────────────────────────────────
    #
    # The generate command has two OUTPUT modes: human (default) and JSON
    # (`--json`). A `--dry-run` short-circuits the file writes but still
    # emits the resolution so a caller can PLAN a scaffold without touching
    # the working tree. This is `resolution_contract.envelope = generate_v1`
    # (see `commands_manifest`) — one machine-readable answer, per target,
    # for AI agents that need to know exactly what a `generate model Order`
    # will produce before it runs.

    # ── Generator name rules + transactional writes ──────────────────────
    #
    # A generate run that fails part-way must leave NOTHING behind (a route
    # half-scaffolded with its spec missing is worse than no route), so every
    # generator write goes through gen_mkdir / gen_write / gen_copy, which record
    # what this run created; #rollback_writes undoes it. Identical contract in
    # all four frameworks (tina4-nodejs#232).

    # Generators whose name may nest (`reports/sales`): the name IS a URL path.
    NESTED_NAME_GENERATORS = %w[route].freeze
    # Generators that already turn any name into a flat slug, so a `/` is harmless.
    SLUGGING_GENERATORS = %w[queue websocket listener].freeze

    # Why +name+ can't be used for `generate <what>`, or nil when it can. Checked
    # BEFORE anything is written. A model, middleware, service, ... name becomes
    # a class / method identifier, so a nested name has no valid spelling there.
    def name_problem(what, name)
      name = name.to_s
      return nil if name.empty? || SLUGGING_GENERATORS.include?(what)

      nested = NESTED_NAME_GENERATORS.include?(what)
      body = nested ? name.sub(%r{\A/}, "") : name
      if body.match?(/[\\:]/)
        return "'#{name}' has a backslash or colon; use '/' to nest (route only)"
      end
      return nil unless body.include?("/")

      unless nested
        return "nested names ('#{name}') are not supported for 'generate #{what}': use a flat name. " \
               "Only 'generate route' takes a nested name (reports/sales -> /api/reports/sales)"
      end
      if body.split("/", -1).any? { |seg| seg.empty? || seg == "." || seg == ".." }
        return "'#{name}' has an empty, '.' or '..' segment"
      end
      nil
    end

    # Exit non-zero, writing nothing, when +name+ is unusable for +what+.
    def refuse_bad_name!(what, name)
      problem = name_problem(what, name)
      return unless problem

      warn "  Cannot generate #{what}: #{problem}. Nothing was written."
      exit 1
    end

    def written_state
      @written_state ||= { files: [], dirs: [] }
    end

    def begin_writes
      @written_state = { files: [], dirs: [] }
    end

    # Undo this run's writes: files first, then the folders it created (deepest first).
    def rollback_writes
      st = written_state
      st[:files].reverse_each { |f| File.delete(f) if File.file?(f) rescue nil }
      st[:dirs].sort_by { |d| -d.length }.each { |d| Dir.rmdir(d) rescue nil }
      @written_state = { files: [], dirs: [] }
    end

    # Every missing folder from +dir+ up to the first one that exists, deepest first.
    def missing_dirs(dir)
      missing = []
      d = File.expand_path(dir)
      until File.exist?(d)
        missing << d
        parent = File.dirname(d)
        break if parent == d
        d = parent
      end
      missing
    end

    # Refuse a target that cannot be written BEFORE anything is written: a path
    # that leaves the project, or one whose nearest existing ancestor is a file.
    def assert_writable!(path)
      full = File.expand_path(path)
      cwd = File.expand_path(Dir.pwd)
      unless full == cwd || full.start_with?(cwd.end_with?("/") ? cwd : "#{cwd}/")
        raise "refusing to write outside the project: #{path}"
      end
      missing = missing_dirs(File.dirname(full))
      anchor = missing.empty? ? File.dirname(full) : File.dirname(missing.last)
      if File.exist?(anchor) && !File.directory?(anchor)
        raise "cannot create #{path}: #{anchor} is a file, not a folder"
      end
    end

    def gen_mkdir(dir)
      missing = missing_dirs(dir)
      return if missing.empty?
      FileUtils.mkdir_p(dir)
      written_state[:dirs].concat(missing)
    end

    def gen_write(path, content)
      assert_writable!(path)
      gen_mkdir(File.dirname(path)) # a nested name's parent folders
      File.write(path, content)
      written_state[:files] << File.expand_path(path)
    end

    def gen_copy(src, dest)
      assert_writable!(dest)
      FileUtils.cp(src, dest)
      written_state[:files] << File.expand_path(dest)
    end

    # Run the block as one all-or-nothing generate: any failure rolls back what
    # it wrote and exits non-zero with a clean one-line reason.
    def transactional_generate(what)
      begin_writes
      yield
    rescue SystemExit => e
      rollback_writes unless e.success?
      raise
    rescue StandardError, ScriptError => e
      rollback_writes
      warn "  Generate #{what} failed: #{e.message}"
      warn "  Nothing was written."
      exit 1
    end

    def cmd_generate(argv)
      # ADR-0063: fresh timestamp per command run so the sandbox pre-run + the
      # real generator both agree on the migration filename.
      reset_generate_timestamp!

      what = argv.shift
      all = GENERATORS.keys.join(", ")  # single source: the GENERATORS registry

      unless what
        puts "Usage: tina4ruby generate <what> <name> [options]"
        puts "  Generators: #{all}"
        puts '  Options:    --fields "name:string,price:float"  --model ModelName'
        puts '              --public                  open a route'"'"'s writes (default: secure)'
        puts '              --every 5m | --cron "..."  service schedule'
        puts '              --json                    emit the generate_v1_1 resolution envelope'
        puts '              --dry-run                 plan the scaffold; write no files'
        exit 1
      end

      # Dispatch from the GENERATORS registry (single source of truth for the
      # generate subcommands; also feeds #cmd_help and the manifest).
      gen_spec = GENERATORS[what]
      unless gen_spec
        puts "Unknown generator: #{what}"
        puts "  Available: #{all}"
        exit 1
      end

      # Auth doesn't require a name argument
      no_name_generators = %w[auth]
      unless no_name_generators.include?(what)
        if argv.empty?
          puts "Usage: tina4ruby generate #{what} <name> [options]"
          exit 1
        end
        # A name that is really a mistyped option (`--fields` with no name
        # before it, `-x`) would otherwise become a file called `--fields`.
        if argv.first.start_with?("-")
          puts "Invalid #{what} name: '#{argv.first}' - names can't start with '-'."
          exit 1
        end
      end

      name = no_name_generators.include?(what) ? "" : argv.shift
      refuse_bad_name!(what, name)
      flags, _positional = parse_flags(argv)

      json_mode = flags.delete("json") ? true : false
      dry_run   = flags.delete("dry-run") ? true : false

      # Only the resolution-aware targets emit a resolution + JSON envelope;
      # every other generator keeps its existing behaviour so nothing regresses.
      # ADR-0063 (3.13.121): form + view joined so their baked `{# tina4:edit ... #}`
      # markers surface in resolution.edit_hints[] under the same v1.1 envelope.
      unless RESOLUTION_TARGETS.include?(what)
        transactional_generate(what) { send(gen_spec[:handler], name, flags) }
        return
      end

      run_resolution_aware_generator(
        what, name, flags,
        json_mode: json_mode, dry_run: dry_run, gen_spec: gen_spec
      )
    end

    # Shared entry point for the four resolution-aware generators (model,
    # route, migration, middleware) — used by BOTH `cmd_generate` and by
    # `cmd_migrate_create`, so both CLI paths emit the SAME ADR-0063 envelope
    # (`edit_hints[]`, `next[]`, human resolution block, `# tina4:edit`
    # markers). `generator_kwargs` are forwarded verbatim to the generator
    # method — that is how `cmd_migrate_create` passes `emit_test: false` and
    # `description:` without duplicating the whole envelope-emission path.
    def run_resolution_aware_generator(what, name, flags,
                                       json_mode:, dry_run:,
                                       gen_spec: nil,
                                       generator_kwargs: {})
      gen_spec ||= GENERATORS[what]
      transactional_generate(what) do
        run_resolution_aware_generator_body(
          what, name, flags, json_mode: json_mode, dry_run: dry_run,
          gen_spec: gen_spec, generator_kwargs: generator_kwargs
        )
      end
    end

    def run_resolution_aware_generator_body(what, name, flags, json_mode:, dry_run:,
                                            gen_spec:, generator_kwargs:)
      resolution = build_generate_resolution(what, name, flags)
      # ADR-0063 additive v1.1 keys: curated next-steps (pure fn of resolution)
      # and edit_hints (scan of generated files for `# tina4:edit <label>`).
      resolution["next"] = build_next_steps(what, resolution, name)
      resolution["edit_hints"] =
        collect_edit_hints_via_sandbox(gen_spec, name, flags, **generator_kwargs)
      # The sandbox pre-run showed every file the real run will write: check
      # each against the REAL tree now, so a target that cannot be written
      # fails here (dry-run included) instead of half-way through.
      @sandbox_files.each { |rel| assert_writable!(File.join(Dir.pwd, rel)) }

      if json_mode
        actions_taken =
          if dry_run
            []
          else
            run_generator_capturing_actions(gen_spec, name, flags, **generator_kwargs)
          end
        envelope = build_generate_envelope(what, name, flags, resolution, actions_taken, dry_run)
        puts JSON.pretty_generate(envelope)
        return
      end

      # Human mode: print the resolution block to STDERR BEFORE writing files,
      # so a caller can Ctrl-C between the plan and the write.
      $stderr.puts format_generate_resolution_block(what, name, resolution)

      if dry_run
        $stderr.puts "  (dry-run — no files written)"
      else
        send(gen_spec[:handler], name, flags, **generator_kwargs)
      end
    end

    # ADR-0063 helpers ────────────────────────────────────────────────────────

    # Curated per-verb next-step list. Pure function of the resolution; never
    # scans the filesystem, so it works identically in dry-run and real-run.
    # A builder that takes a second parameter also gets the name as typed
    # (the queue steps need the topic, which the file slug has lost).
    def build_next_steps(target, resolution, name = nil)
      builder = NEXT_STEPS[target]
      return [] unless builder
      steps = builder.parameters.length >= 2 ? builder.call(resolution, name) : builder.call(resolution)
      Array(steps)
    end

    # Scan a list of files for `# tina4:edit <label>` (Ruby) or
    # `-- tina4:edit <label>` (SQL) lines. Returns `[{file, line, label}]` in
    # the same order the files were passed. Missing / unreadable files are
    # skipped silently (a scaffold that already exists on disk simply produces
    # no hint for that path — that is the intended behaviour).
    def scan_edit_hints_from_files(paths)
      hints = []
      paths.each do |path|
        next unless path
        next unless File.file?(path)
        begin
          content = File.read(path, encoding: "UTF-8", invalid: :replace, undef: :replace)
        rescue SystemCallError
          next
        end
        content.each_line.with_index(1) do |line, lineno|
          next unless (m = line.match(EDIT_MARKER_RE))
          hints << { "file" => path, "line" => lineno, "label" => m[1].strip }
        end
      end
      hints
    end

    # Run the generator inside a throw-away tmpdir with `$stdout` captured, then
    # walk every written file and scan for `# tina4:edit` / `-- tina4:edit`
    # markers. Used for BOTH dry-run and real-run modes so the envelope always
    # ships accurate `edit_hints` before any live-cwd write happens (preserves
    # the "Ctrl-C between plan and write" contract of the human block).
    #
    # `generate_timestamp` is shared with the real run so a migration file
    # sandboxed here has the SAME timestamped basename as the file that lands
    # in the developer's cwd - the hint's `file` field matches disk verbatim.
    # `generator_kwargs` are forwarded verbatim to the generator method so the
    # sandbox pre-run produces the same files (and therefore the same edit
    # markers) as the real run — used by `cmd_migrate_create` to thread
    # `emit_test: false` + `description:` through without a bespoke sandbox.
    def collect_edit_hints_via_sandbox(gen_spec, name, flags, **generator_kwargs)
      hints = []
      @sandbox_files = []
      outer_writes = @written_state # the sandbox keeps its own write record
      begin_writes
      Dir.mktmpdir("tina4_edit_hints") do |sandbox|
        # Block-form Dir.chdir composes cleanly under an outer block-form
        # Dir.chdir (Ruby 3.x warns on nested non-block chdir). No `ensure`
        # cwd-restore needed - the block form guarantees it.
        Dir.chdir(sandbox) do
          buffer = StringIO.new
          original_stdout = $stdout
          $stdout = buffer
          begin
            # A generator failure inside the sandbox must never break the caller's
            # real run - rescue everything, return whatever hints we managed to
            # gather. The real run will error the same way if it is going to.
            send(gen_spec[:handler], name, flags.dup, **generator_kwargs)
          rescue StandardError, LoadError, ScriptError
            # swallow - the sandbox is best-effort
          ensure
            $stdout = original_stdout
          end
          Dir.glob("**/*", File::FNM_DOTMATCH).sort.each do |rel_path|
            next if [".", ".."].include?(File.basename(rel_path))
            next unless File.file?(rel_path)
            @sandbox_files << rel_path
            hints.concat(scan_edit_hints_from_files([rel_path]))
          end
        end
      end
      @written_state = outer_writes
      hints
    end

    # ── generate resolution helpers ────────────────────────────────────────

    # One `resolution` per target, with the SAME KEY SET so a caller can
    # rely on the envelope shape regardless of what they generated:
    #
    #   class_name, table_name, file_path, migration_path,
    #   transformations, routes, test_paths
    #
    # Fields that don't apply to a target (a middleware has no table_name;
    # a migration is defined by its migration_path) are `nil` rather than
    # missing — a stable envelope beats a compact one for machine callers.
    def build_generate_resolution(target, name, flags)
      case target
      when "model"      then build_model_resolution(name, flags)
      when "route"      then build_route_resolution(name, flags)
      when "migration"  then build_migration_resolution(name, flags)
      when "middleware" then build_middleware_resolution(name, flags)
      when "form"       then build_form_resolution(name, flags)
      when "view"       then build_view_resolution(name, flags)
      when "queue"      then build_queue_resolution(name, flags)
      else
        { "class_name" => name.to_s, "table_name" => nil, "file_path" => nil,
          "migration_path" => nil, "transformations" => [],
          "routes" => [], "test_paths" => [] }
      end
    end

    def build_model_resolution(name, flags)
      raw = to_snake_case(name)
      # Honour --table-name (silent here; generate_model announces). The envelope
      # thus reports the SAME table_name/migration_path the generator writes.
      table = resolve_table(name, flags)
      transformations = []
      if SQL_RESERVED_TABLE_NAMES.include?(raw) && raw != table
        transformations << {
          "kind"     => "reserved_word_pluralize",
          "from"     => raw,
          "to"       => table,
          "reason"   => "SQL reserved word '#{raw}' would break CREATE TABLE",
          "override" => "--table-name <name> (table names interpolate unquoted; forcing a reserved name is yours to quote in raw SQL)"
        }
      end
      # The migration filename embeds a timestamp; predict it deterministically
      # so a `--dry-run` and the real run agree on the same second. Two
      # generations within the same second collide anyway (existing behaviour).
      # ADR-0063: `generate_timestamp` memoises `Time.now` per `cmd_generate`
      # call so the sandbox pre-run + real run share one second, and the
      # envelope's `migration_path` matches the file that actually lands.
      timestamp = generate_timestamp.strftime("%Y%m%d%H%M%S")
      {
        "class_name"     => name.to_s,
        "table_name"     => table,
        "file_path"      => "src/orm/#{raw}.rb",
        "migration_path" => "migrations/#{timestamp}_create_#{table}.sql",
        "transformations" => transformations,
        "routes"         => ["/#{table}", "/#{table}/{id}"],
        # The spec emit_model_test writes: write_test("#{table}_model"), the
        # same name Python gives tests/test_<table>_model.py.
        "test_paths"     => ["spec/#{table}_model_spec.rb"]
      }
    end

    def build_route_resolution(name, flags)
      route_path = name.to_s.sub(%r{^/}, "")
      {
        "class_name"      => nil,
        "table_name"      => nil,
        "file_path"       => "src/routes/#{route_path}.rb",
        "migration_path"  => nil,
        "transformations" => [],
        "routes"          => ["/api/#{route_path}", "/api/#{route_path}/{id}"],
        "test_paths"      => ["spec/#{route_path.tr("/", "_")}_spec.rb"]
      }
    end

    def build_migration_resolution(name, _flags)
      # ADR-0063: shared memoised timestamp (see `generate_timestamp`).
      timestamp = generate_timestamp.strftime("%Y%m%d%H%M%S")
      base = name.to_s.sub(/^create_/, "").sub(/^add_/, "").sub(/^drop_/, "")
      snake_base = to_snake_case(base)
      path = "migrations/#{timestamp}_#{name}.sql"
      {
        "class_name"      => nil,
        "table_name"      => snake_base,
        "file_path"       => path,
        "migration_path"  => path,
        "transformations" => [],
        "routes"          => [],
        "test_paths"      => []
      }
    end

    def build_middleware_resolution(name, _flags)
      snake = to_snake_case(name)
      {
        "class_name"      => name.to_s,
        "table_name"      => nil,
        "file_path"       => "src/middleware/#{snake}.rb",
        "migration_path"  => nil,
        "transformations" => [],
        "routes"          => [],
        "test_paths"      => []
      }
    end

    # Slug computed EXACTLY as generate_queue does, so the envelope's paths
    # equal the on-disk filenames.
    def build_queue_resolution(name, _flags)
      topic = name.to_s.sub(%r{^/}, "")
      slug = to_snake_case(topic.gsub(/[^0-9a-zA-Z]+/, "_")).gsub(/\A_+|_+\z/, "")
      slug = "topic" if slug.empty?
      {
        "class_name"      => nil,
        "table_name"      => nil,
        "file_path"       => "src/services/#{slug}_consumer.rb",
        "migration_path"  => nil,
        "transformations" => [],
        "routes"          => [],
        "test_paths"      => ["spec/#{slug}_spec.rb"]
      }
    end

    # Form generator writes ONE Twig template in src/templates/forms/<snake>.twig.
    # `file_path` names that primary file; the scanner walks every generated
    # file in the sandbox, so the twig `{# tina4:edit ... #}` marker landing
    # inside it flows into resolution.edit_hints[] regardless.
    def build_form_resolution(name, _flags)
      snake = to_snake_case(name)
      route_name = to_route_name(name)
      {
        "class_name"      => name.to_s,
        "table_name"      => nil,
        "file_path"       => "src/templates/forms/#{snake}.twig",
        "migration_path"  => nil,
        "transformations" => [],
        "routes"          => ["/api/#{route_name}"],
        "test_paths"      => []
      }
    end

    # View generator writes TWO Twig templates: a list view keyed by the
    # (plural) route name and a detail view keyed by the (singular) class
    # snake. `file_path` names the list (the primary entry point); the
    # detail path is surfaced under `transformations` so a caller / NEXT_STEPS
    # lambda / human block can find it without re-deriving. Scanner picks up
    # both files from the sandbox walk regardless of these fields.
    def build_view_resolution(name, _flags)
      snake = to_snake_case(name)
      route_name = to_route_name(name)
      list_path = "src/templates/pages/#{route_name}.twig"
      detail_path = "src/templates/pages/#{snake}.twig"
      {
        "class_name"      => name.to_s,
        "table_name"      => nil,
        "file_path"       => list_path,
        "migration_path"  => nil,
        "transformations" => [
          {
            "kind"     => "detail_view",
            "from"     => name.to_s,
            "to"       => detail_path,
            "reason"   => "list view is #{route_name}.twig; detail view keyed by the singular class snake",
            "override" => nil
          }
        ],
        "routes"          => ["/#{route_name}", "/#{route_name}/{id}"],
        "test_paths"      => []
      }
    end

    def build_generate_envelope(target, name, flags, resolution, actions_taken, dry_run)
      {
        "command"       => "generate",
        "target"        => target,
        "input"         => { "name" => name.to_s, "fields" => flags["fields"] },
        "resolution"    => resolution,
        "actions_taken" => actions_taken,
        "dry_run"       => dry_run
      }
    end

    # Human-readable resolution block emitted to STDERR before a bare
    # `generate model Order` writes files. Only shows the "keep raw name"
    # hint when a reserved-word pluralize actually fired.
    def format_generate_resolution_block(target, name, resolution)
      lines = ["Generated #{target} #{name}"]
      if resolution["class_name"]
        lines << "  class      #{resolution['class_name']}  (in #{resolution['file_path']})"
      elsif resolution["file_path"]
        lines << "  file       #{resolution['file_path']}"
      end
      if resolution["table_name"]
        pluralized = resolution["transformations"].find { |t| t["kind"] == "reserved_word_pluralize" }
        note = pluralized ? "  (auto-pluralized: '#{pluralized['from']}' is a SQL reserved word)" : ""
        lines << "  table      #{resolution['table_name']}#{note}"
      end
      if resolution["routes"] && !resolution["routes"].empty?
        lines << "  routes     #{resolution['routes'].join(', ')}"
      end
      if resolution["migration_path"] && resolution["migration_path"] != resolution["file_path"]
        lines << "  migration  #{resolution['migration_path']}"
      end
      # ADR-0063: surface the pre-existing test_paths (v1 field, only now printed
      # in the human block) alongside the two new sections.
      if resolution["test_paths"] && !resolution["test_paths"].empty?
        lines << "  tests      #{resolution['test_paths'].join(', ')}"
      end
      pluralized = resolution["transformations"].find { |t| t["kind"] == "reserved_word_pluralize" }
      if pluralized
        lines << ""
        lines << "  To set the table name yourself:"
        lines << "    tina4ruby generate #{target} #{name} --table-name <name>"
        lines << "  Tina4 interpolates table names unquoted; if you force the reserved '#{pluralized['from']}', you own the quoting in raw SQL."
      end
      # ADR-0063 v1.1: surface `edit_hints[]` under "Edit these lines:" and
      # `next[]` under "Next:" — both additive; missing / empty arrays elide
      # cleanly. The `file:line  label` shape is grep-friendly for humans and
      # machine-parseable for tools.
      if resolution["edit_hints"] && !resolution["edit_hints"].empty?
        lines << ""
        lines << "  Edit these lines:"
        resolution["edit_hints"].each do |h|
          lines << "    #{h['file']}:#{h['line']}  #{h['label']}"
        end
      end
      if resolution["next"] && !resolution["next"].empty?
        lines << ""
        lines << "  Next:"
        resolution["next"].each { |step| lines << "    #{step}" }
      end
      lines.join("\n")
    end

    # Run a generator with its usual stdout output CAPTURED, and derive an
    # `actions_taken` list from the "  Created <path>" lines the generators
    # emit. Machine callers get one clean JSON envelope on stdout; the
    # generator's own log stays discoverable via the returned list.
    # `generator_kwargs` are forwarded verbatim to the generator method so
    # callers (e.g. `cmd_migrate_create`) can pass overrides like
    # `emit_test: false` without duplicating the envelope-emission path.
    def run_generator_capturing_actions(gen_spec, name, flags, **generator_kwargs)
      require "stringio"
      require "json"
      buffer = StringIO.new
      original = $stdout
      $stdout = buffer
      begin
        send(gen_spec[:handler], name, flags, **generator_kwargs)
      ensure
        $stdout = original
      end
      buffer.string.each_line
            .map(&:strip)
            .select { |line| line.start_with?("Created ") }
            .map { |line| "wrote #{line.sub(/^Created\s+/, '')}" }
    end

    # ── Generator: model ─────────────────────────────────────────────────

    def generate_model(name, flags, emit_test: true)
      fields = fields_or_default(flags["fields"])
      # ADR-0122: an fk spec with an unknown action is refused here, before any
      # file is written (the run's write ledger rolls back anything else).
      fk_specs = parse_fk_specs(flags["fields"])
      # announce: this is where the table is born, so a reserved-word pluralise
      # (Order -> orders) or a forced reserved --table-name speaks up (#123).
      table = resolve_table(name, flags, announce: true)
      snake = to_snake_case(name)

      # Build field lines
      field_lines = ["  integer_field :id, primary_key: true, auto_increment: true"]
      fields.each do |fname, ftype|
        if ftype == "fk" && fk_specs.key?(fname)
          field_lines << fk_field_line(fname, *fk_specs[fname])
          next
        end
        info = FIELD_TYPE_MAP[ftype] || FIELD_TYPE_MAP["string"]
        field_lines << "  #{info[:orm]} :#{fname}"
      end
      field_lines << "  string_field :created_at"

      # Write model file
      dir = "src/orm"
      gen_mkdir(dir)
      path = File.join(dir, "#{snake}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      content = <<~RUBY
        class #{name} < Tina4::ORM
          table_name "#{table}"

          # tina4:edit  add fields beyond the default 'name'
        #{field_lines.join("\n")}
        end
      RUBY

      gen_write(path, content)
      puts "  Created #{path}"

      # Generate matching migration (unless --no-migration). The model's own
      # co-emitted spec proves the schema through the real ORM, so the migration
      # sub-call does NOT also co-emit a migration spec (emit_test: false).
      unless flags["no-migration"]
        generate_migration("create_#{table}", flags, fields_override: fields,
                                                      table_override: table, emit_test: false)
      end

      # Co-emit a real SQLite roundtrip spec next to the model.
      emit_model_test(name, table, fields, fk_specs) if emit_test
    end

    # ── Generator: route ─────────────────────────────────────────────────

    # Generate a CRUD route file — SECURE BY DEFAULT.
    #
    #   tina4ruby generate route products
    #   tina4ruby generate route products --model Product
    #   tina4ruby generate route products --model Product --public   # open writes
    #
    # Writes (POST/PUT/DELETE) are Bearer-token-gated by default: the router sets
    # auth_required on POST/PUT/PATCH/DELETE (lib/tina4/router.rb:24) and
    # enforce_route_auth 401s a tokenless write (lib/tina4/rack_app.rb:1129).
    # Reads (GET) are public by default, so no opt-out is emitted for them.
    # `--public` chains `.no_auth` on the write handlers as the explicit opt-out
    # — mirroring AutoCrud's `post_route.no_auth if is_public`
    # (lib/tina4/auto_crud.rb:169). The generated routes register through
    # `Tina4::Router.get/post/...` (no bearer auth_handler attached), so `.no_auth`
    # genuinely opens the write on BOTH the live server and the TestClient — the
    # same registration path AutoCrud uses.
    def generate_route(name, flags, emit_test: true)
      route_path = name.sub(%r{^/}, "")
      singular = route_path.end_with?("s") ? route_path[0..-2] : route_path
      model = flags["model"]
      public_writes = flags["public"] ? true : false

      dir = "src/routes"
      gen_mkdir(dir)
      path = File.join(dir, "#{route_path}.rb")
      # A nested name (reports/sales) puts the route one folder deeper per segment.
      up = "../" * route_path.split("/").length
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      # `.no_auth` is chained on the WRITE handlers only when writes go public.
      no_auth = public_writes ? ".no_auth" : ""
      write_doc =
        if public_writes
          "Public (--public): no token required."
        else
          "Secure by default: requires a Bearer token (use --public to open)."
        end

      if model
        model_snake = to_snake_case(model)
        # WORKING code (the boilerplate IS the feature) + EXTEND markers at the
        # natural extension points (no NotImplementedError).
        ext_create = extend_marker(
          "validate / business rules before persist",
          'e.g. reject invalid input; ground: tina4_context("validate before create", "ruby")'
        )
        ext_update = extend_marker(
          "guard which fields / who may update",
          'e.g. enforce ownership; ground: tina4_context("authorize update", "ruby")'
        )
        content = <<~RUBY
          require_relative "#{up}orm/#{model_snake}"

          # List all #{route_path} with pagination — public read (GET is ungated).
          Tina4::Router.get "/api/#{route_path}" do |request, response|
            page = (request.query["page"] || 1).to_i
            per_page = (request.query["per_page"] || 20).to_i
            offset = (page - 1) * per_page
            records = #{model}.all(limit: per_page, offset: offset)
            response.json({ data: records.map(&:to_h), count: #{model}.count, page: page, per_page: per_page })
          end

          # Get a single #{singular} by ID — public read.
          Tina4::Router.get "/api/#{route_path}/{id:int}" do |request, response|
            item = #{model}.find(request.params["id"])
            next response.json({ error: "Not found" }, 404) if item.nil?
            response.json(item.to_h)
          end

          # Create a new #{singular}. #{write_doc}
          Tina4::Router.post "/api/#{route_path}" do |request, response|
          #{ext_create.chomp}
            item = #{model}.create(request.body)
            # create/save signal failure by RETURN VALUE, they do not raise -
            # unchecked, a failed write surfaces as an unrelated NoMethodError
            # on false and hides the real cause.
            next response.json({ error: "Could not create #{singular}" }, 400) if item == false

            response.json(item.to_h, 201)
          end#{no_auth}

          # Update a #{singular} by ID. #{write_doc}
          Tina4::Router.put "/api/#{route_path}/{id:int}" do |request, response|
            item = #{model}.find(request.params["id"])
            next response.json({ error: "Not found" }, 404) if item.nil?
          #{ext_update.chomp}
            request.body.each do |key, value|
              next if key.to_s == "id"
              setter = "#{'#'}{key}="
              item.send(setter, value) if item.respond_to?(setter)
            end
            next response.json({ error: "Could not update #{singular}" }, 400) if item.save == false

            response.json(item.to_h)
          end#{no_auth}

          # Delete a #{singular} by ID. #{write_doc}
          Tina4::Router.delete "/api/#{route_path}/{id:int}" do |request, response|
            item = #{model}.find(request.params["id"])
            next response.json({ error: "Not found" }, 404) if item.nil?
            item.delete
            response.json(nil, 204)
          end#{no_auth}
        RUBY
      else
        # CUSTOM route — no model. Every handler body is a LOGIC-shaped stub:
        # AI-FILL fill-spec + raise NotImplementedError (fails loud until filled).
        m = singular.split("_").map(&:capitalize).join  # PascalCase hint
        b_list = ai_fill(
          "list_#{route_path}",
          "return the #{route_path} collection (add pagination if it grows)",
          "#{m}.all(limit:, offset:)  or  #{m}.where(sql, params)  (require_relative \"#{up}orm/#{to_snake_case(m)}\")",
          "list_#{route_path}: query and return the records",
          ret: 'response.json({ data: rows.map(&:to_h) })',
          ground: 'tina4_context("list ORM records with pagination", "ruby")'
        )
        b_get = ai_fill(
          "get_#{singular}",
          "fetch one #{singular} by id",
          "#{m}.find(request.params[\"id\"])  (require_relative \"#{up}orm/#{to_snake_case(m)}\")",
          "get_#{singular}: fetch by id or 404",
          given: 'request.params["id"] -> Integer',
          ret: 'response.json(item.to_h)  or  response.json({ error: "Not found" }, 404)',
          ground: 'tina4_context("find ORM record by id", "ruby")'
        )
        b_create = ai_fill(
          "create_#{singular}",
          "validate the body and persist a new #{singular}",
          "#{m}.create(request.body)  (require_relative \"#{up}orm/#{to_snake_case(m)}\")",
          "create_#{singular}: persist and return the new record",
          given: "request.body -> Hash of fields",
          ret: "response.json(item.to_h, 201)",
          ground: 'tina4_context("create ORM record and return 201", "ruby")'
        )
        b_update = ai_fill(
          "update_#{singular}",
          "load, mutate and save an existing #{singular}",
          "#{m}.find(request.params[\"id\"])  then set fields and item.save",
          "update_#{singular}: apply changes and return the record",
          given: 'request.params["id"] -> Integer; request.body -> changed fields',
          ret: "response.json(item.to_h)  or  404",
          ground: 'tina4_context("update ORM record", "ruby")'
        )
        b_delete = ai_fill(
          "delete_#{singular}",
          "delete a #{singular} by id",
          "#{m}.find(request.params[\"id\"])  then item.delete",
          "delete_#{singular}: delete and return 204",
          given: 'request.params["id"] -> Integer',
          ret: "response.json(nil, 204)  or  404",
          ground: 'tina4_context("delete ORM record", "ruby")'
        )
        content = <<~RUBY
          # List all #{route_path} — public read (GET is ungated).
          Tina4::Router.get "/api/#{route_path}" do |request, response|
          #{b_list.chomp}
          end

          # Get a single #{singular} — public read.
          Tina4::Router.get "/api/#{route_path}/{id:int}" do |request, response|
          #{b_get.chomp}
          end

          # Create a new #{singular}. #{write_doc}
          Tina4::Router.post "/api/#{route_path}" do |request, response|
          #{b_create.chomp}
          end#{no_auth}

          # Update a #{singular}. #{write_doc}
          Tina4::Router.put "/api/#{route_path}/{id:int}" do |request, response|
          #{b_update.chomp}
          end#{no_auth}

          # Delete a #{singular}. #{write_doc}
          Tina4::Router.delete "/api/#{route_path}/{id:int}" do |request, response|
          #{b_delete.chomp}
          end#{no_auth}
        RUBY
      end

      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real spec. A --model route is working code → reuse the
      # secure-gate behavioural spec (reads public, writes gated) via
      # generate_test; a no-model route's handlers are loud stubs → the
      # Router-registration + live-stub spec.
      if emit_test
        if model
          generate_test(route_path, { "model" => model, "secure_writes" => true, "public" => public_writes })
        else
          emit_route_stub_test(route_path)
        end
      end
    end

    # ── Generator: crud ──────────────────────────────────────────────────

    def generate_crud(name, flags)
      # ADR-0094: `generate crud` scaffolds an admin PAGE rendered by
      # Tina4::Crud.to_crud, whose REST backend is delegated entirely to
      # AutoCrud (no hand-written list/detail/write routes). The generated page
      # route registers AutoCrud for the model (secure-by-default; --public opens
      # writes) and renders to_crud; the overridable crud/*.twig templates are
      # copied into the app so the developer can edit them immediately.
      #
      # The table name (singular, e.g. "widget") is the canonical path: the model
      # declares table_name "<table>", AutoCrud serves /api/<table>, and the gate
      # test + page route all key off it.
      table = resolve_table(name, flags)
      is_public = flags["public"] ? true : false
      # ADR-0122: refuse an fk spec with an unknown action before anything is written.
      fk_specs = parse_fk_specs(flags["fields"])

      puts "\n  Generating CRUD for #{name}...\n"

      # 1. Model + migration (emit_test: false — crud emits its own broader gate
      #    spec at step 4, so the sub-generators stay quiet to avoid double-emit).
      #    --skip-model: the model already exists (`generate model` suggests
      #    exactly this), so leave it and its migration alone.
      generate_model(name, flags, emit_test: false) unless flags["skip-model"]

      # 2. Admin page route: registers AutoCrud (secure-by-default; --public
      #    opens writes) and renders the to_crud admin UI at /admin/<table>.
      generate_crud_admin_route(name, table, is_public)

      # 3. Copy the overridable crud/*.twig templates into the app (unless
      #    --no-templates) so the developer owns an editable copy straight away.
      copy_crud_templates unless flags["no-templates"]

      # 4. Test — secure-by-default gate test (behavioural, real TestClient).
      #    Keyed off the table, matching the AutoCrud routes + the route file.
      generate_test(table, { "model" => name, "secure_writes" => true, "public" => is_public,
                             "fk_specs" => fk_specs })

      puts "\n  CRUD generation complete for #{name}."
      puts "  Run: tina4ruby migrate"
      puts "  Visit: /admin/#{table} for the admin UI, or /swagger for the API docs"
    end

    # Write the admin page route (src/routes/<table>.rb). It wires the AutoCrud
    # REST backend for the model and renders the to_crud admin page — ADR-0094:
    # to_crud owns no routes of its own, so the backend is AutoCrud and only the
    # GET page lives here. Secure-by-default; `is_public` opens the writes.
    def generate_crud_admin_route(model, table, is_public)
      model_snake = to_snake_case(model)
      dir = "src/routes"
      gen_mkdir(dir)
      path = File.join(dir, "#{table}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      page_verb = is_public ? "get" : "secure_get"
      write_doc = is_public ? "--public: the admin page and the writes are OPEN (no token)." : "Secure by default: the admin page AND the writes require a valid Bearer token (pass --public to open them)."
      page_doc = is_public ? "" : "\n        # NOTE: the admin page is secured (secure_get). A browser needs a valid\n        # token/session to open it; wire your login (Tina4::Auth / Session) or run\n        # `generate crud #{model} --public` for an open page. The AutoCrud READ\n        # API (GET #{table}, GET #{table}/{id}) stays public by AutoCrud's default."
      content = <<~RUBY
        require_relative "../orm/#{model_snake}"

        # #{model} admin — one server-rendered CRUD page (searchable, sortable,
        # paginated table + create/edit/delete modals). The REST backend (GET
        # list, GET/{id}, POST, PUT, DELETE) is AutoCrud; this file owns only the
        # GET admin page. #{write_doc}#{page_doc}
        #
        # Restyle the UI by editing templates/crud/*.twig (copied into this app).
        Tina4::AutoCrud.register(#{model}, public: #{is_public})
        Tina4::AutoCrud.generate_routes

        Tina4.#{page_verb} "/admin/#{table}" do |request, response|
          response.html(Tina4::Crud.to_crud(request, model: #{model}, title: "#{model} Admin"))
        end
      RUBY

      gen_write(path, content)
      puts "  Created #{path}"
    end

    # Copy the framework's overridable crud/*.twig templates into the app's
    # src/templates/crud/ so the developer can edit them in place (an app copy
    # wins over the gem's via Tina4::Template's app-first resolution). Existing
    # files are left untouched.
    def copy_crud_templates
      source_dir = File.join(__dir__, "templates", "crud")
      target_dir = File.join("src", "templates", "crud")
      gen_mkdir(target_dir)
      Dir.glob(File.join(source_dir, "*.twig")).sort.each do |src|
        dest = File.join(target_dir, File.basename(src))
        if File.exist?(dest)
          puts "  File already exists: #{dest}"
        else
          gen_copy(src, dest)
          puts "  Created #{dest}"
        end
      end
    end

    # ── Generator: migration ─────────────────────────────────────────────

    def generate_migration(name, flags = {}, fields_override: nil, table_override: nil,
                           emit_test: true, description: nil)
      # ADR-0122: refuse an fk spec with an unknown action before anything is written.
      fk_specs = parse_fk_specs((flags || {})["fields"])
      # ADR-0063: `generate_timestamp` is the shared memoised `Time.now` for
      # this cmd_generate run; the resolution's `migration_path` uses the SAME
      # value, so envelope and disk agree.
      now = generate_timestamp
      timestamp = now.strftime("%Y%m%d%H%M%S")
      dir = "migrations"
      gen_mkdir(dir)

      # `description` (when supplied by `cmd_migrate_create`) keeps the raw
      # human prose that appears in the file HEADER — the filename still uses
      # the snake_case `name`, so the two CLI paths write matching filenames
      # while the delegating path preserves the readable "add users table"
      # comment inside the file. Falls back to `name` when no description was
      # supplied (the `tina4ruby generate migration` path, where `name` is
      # already snake_case).
      header_text = description || name

      # Determine table name
      if table_override
        table = table_override
      else
        table = name.sub(/^create_/, "").sub(/^add_/, "").sub(/^drop_/, "")
        table = to_snake_case(table)
      end

      # Build SQL columns from fields
      # An EMPTY array is truthy in Ruby, so a plain `fields_override || parse`
      # short-circuits to [] and the fallback never fires - that is exactly how
      # a model declaring `name` ended up with a column-less migration. Test for
      # content, not truthiness, so the semantics match Python/Node.
      fields = fields_override&.any? ? fields_override : parse_fields(flags["fields"])
      is_create = name.start_with?("create_") || !fields_override.nil?

      # A `create_*_view` name is a VIEW, not a table. Emitting a runnable
      # `CREATE TABLE <name>_view` made migrate build a table and never the
      # view, silently (#297). A view needs a SELECT, so scaffold it as
      # commented guidance with tina4:edit markers and no executable SQL, so
      # startup auto-migrate keeps it pending until it is written (#288).
      is_view = is_create && fields_override.nil? && table.end_with?("_view")

      filename = "#{timestamp}_#{name}.sql"
      path = File.join(dir, filename)

      if is_view
        up_sql = "-- tina4:edit  write the CREATE VIEW statement, then remove the\n" \
                 "-- tina4:edit lines. For example:\n" \
                 "-- CREATE VIEW #{table} AS\n" \
                 "--     SELECT id, /* columns */ FROM source_table WHERE /* ... */;"
        down_sql = "DROP VIEW IF EXISTS #{table};"
      elsif is_create
        col_lines = ["    id INTEGER PRIMARY KEY AUTOINCREMENT"]
        fields.each do |fname, ftype|
          info = FIELD_TYPE_MAP[ftype] || FIELD_TYPE_MAP["string"]
          default = info[:default] != "NULL" ? " DEFAULT #{info[:default]}" : ""
          col_lines << "    #{fname} #{info[:sql]}#{default}"
        end
        col_lines << "    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP"

        # tina4: ADR-0122 - every fk column is indexed; a fourth part in the
        # spec opts in to a real FOREIGN KEY with that ON DELETE action. The
        # referenced table is the one `generate model <Model>` would create.
        index_lines = []
        fields.each do |fname, ftype|
          next unless ftype == "fk" && fk_specs.key?(fname)

          model, action = fk_specs[fname]
          ref_table = resolve_table(model, {})
          if action
            clause = "    FOREIGN KEY (#{fname}) REFERENCES #{ref_table} (id)"
            clause += " ON DELETE #{FK_ACTIONS[action]}" unless action == "no_action"
            col_lines << clause
          end
          index_lines << "CREATE INDEX IF NOT EXISTS #{Tina4::ForeignKeyIndex.index_name(table, fname)} " \
                         "ON #{table} (#{fname});"
          next if ref_table == table || migration_creates_table?(ref_table)

          puts "  ! #{fname} references #{ref_table}, and no migration creates it yet. " \
               "Generate #{model} first, or this migration will fail on PostgreSQL, MySQL and MSSQL."
        end

        # ADR-0063: `-- tina4:edit` marker for the SQL scanner (mirrors `# tina4:edit`
        # in Ruby files). The scanner regex accepts both comment prefixes.
        up_sql = "CREATE TABLE IF NOT EXISTS #{table} (\n" \
                 "    -- tina4:edit  add columns beyond id + created_at\n" \
                 "#{col_lines.join(",\n")}\n);"
        up_sql += "\n\n#{index_lines.join("\n")}" unless index_lines.empty?
        down_sql = "-- tina4:edit  mirror the CREATE's added columns in the rollback\n" \
                   "DROP TABLE IF EXISTS #{table};"
      else
        up_sql = "-- tina4:edit  write your UP migration SQL here\n" \
                 "-- Example: ALTER TABLE #{table} ADD COLUMN new_col TEXT DEFAULT '';"
        down_sql = "-- tina4:edit  write your DOWN rollback SQL here\n" \
                   "-- Example: ALTER TABLE #{table} DROP COLUMN new_col;"
      end

      # The main .sql holds ONLY the UP migration. The runner executes the WHOLE
      # file (comments stripped), so embedding the DOWN here would CREATE then
      # immediately DROP the table — the migration would silently no-op. The
      # rollback SQL lives solely in the sibling .down.sql. Matches the Python
      # master (tina4_python/cli/__init__.py).
      content = <<~SQL
        -- Migration: #{header_text}
        -- Created: #{now.strftime("%Y-%m-%d %H:%M:%S")}

        #{up_sql}
      SQL

      gen_write(path, content)
      puts "  Created #{path}"

      # Also create .down.sql for the migration runner
      down_filename = "#{timestamp}_#{name}.down.sql"
      down_path = File.join(dir, down_filename)
      down_content = <<~SQL
        -- Rollback: #{header_text}
        -- Created: #{now.strftime("%Y-%m-%d %H:%M:%S")}

        #{down_sql}
      SQL

      gen_write(down_path, down_content)
      puts "  Created #{down_path}"

      # Co-emit a real apply-UP/DOWN spec — only for CREATE TABLE migrations,
      # whose UP SQL is real DDL to assert against (a placeholder ALTER, or a
      # VIEW stub that still needs its SELECT, has nothing concrete yet).
      emit_migration_test(name, table, filename, down_filename) if emit_test && is_create && !is_view
    end

    # ── Generator: middleware ────────────────────────────────────────────

    def generate_middleware(name, flags = {})
      snake = to_snake_case(name)
      dir = "src/middleware"
      gen_mkdir(dir)
      path = File.join(dir, "#{snake}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      content = <<~RUBY
        # #{name} middleware
        #
        # Usage in routes:
        #   require_relative "../middleware/#{snake}"
        #   Tina4.get "/api/protected", middleware: [#{name}] do |request, response|
        #     response.json({ data: "protected" })
        #   end

        class #{name}
          def self.before_#{snake}(request, response)
            # Runs before the route handler.
            # Return nil to continue, return response.json({ error: "Unauthorized" }, 401)
            # to answer and stop, or return false to refuse with a 403.
            # tina4:edit  guard the request here
            Tina4::Log.info("#{name}: \#{request.method} \#{request.path}")
            nil
          end

          def self.after_#{snake}(request, response)
            # Runs after the route handler. Change the response in place and
            # return nil, or return a new Response to replace it.
            # tina4:edit  post-process the response here
            nil
          end
        end
      RUBY

      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real dispatch spec (drives the scaffold through the real
      # server middleware dispatch — Tina4::Middleware.run_before/run_after).
      emit_middleware_test(name, snake)
    end

    # ── Generator: test ──────────────────────────────────────────────────

    def generate_test(name, flags = {})
      model = flags["model"]
      snake = to_snake_case(name)
      singular = snake.end_with?("s") ? snake[0..-2] : snake

      # Secure-by-default CRUD spec (emitted by `generate crud`): proves the gate
      # by BEHAVIOR through the real Tina4::TestClient — reads public, writes
      # gated — instead of assuming an anonymous create returns 201. Grounded on
      # spec/test_client_auth_spec.rb (real Router, real enforce_route_auth, real
      # JWT via Tina4::Auth.get_token / valid_token signed with real RSA keys).
      if model && flags["secure_writes"]
        model_snake = to_snake_case(model)
        parent_requires, parent_tables = fk_parent_setup(model, flags["fk_specs"])
        posture = flags["public"] ? "open (--public)" : "gated"
        write_examples =
          if flags["public"]
            <<~RUBY.chomp
              it "allows an anonymous POST (201) — --public opened the write" do
                  res = client.post("/api/#{snake}", json: { name: "test" })
                  expect(res.status).to eq(201)
                end
            RUBY
          else
            <<~RUBY.chomp
              it "rejects a tokenless POST with 401 (secure by default)" do
                  expect(client.post("/api/#{snake}", json: { name: "test" }).status).to eq(401)
                end

                it "creates with a valid Bearer token (201)" do
                  token = Tina4::Auth.get_token({ "user_id" => 1 })
                  res = client.post("/api/#{snake}", json: { name: "test" },
                                    headers: { "Authorization" => "Bearer #{'#'}{token}" })
                  expect(res.status).to eq(201)
                end
            RUBY
          end

        content = <<~RUBY
          # frozen_string_literal: true
          #
          # #{model} CRUD gate — reads public, writes #{posture} (secure by default).
          #
          # Real end-to-end via Tina4::TestClient: NO mocks — real Router, real auth
          # gate (Tina4::RackApp.enforce_route_auth), real JWT. A real SQLite DB +
          # table is bound in before(:each), so the create path is exercised for real.
          require "spec_helper"
          require "tmpdir"
          require_relative "../src/orm/#{model_snake}"#{parent_requires}

          RSpec.describe "#{model} CRUD (reads public, writes #{posture})" do
            let(:client) { Tina4::TestClient.new }

            before(:each) do
              @dir = Dir.mktmpdir("#{snake}_crud")
              # Fresh RSA key material so get_token / valid_token agree.
              Tina4::Auth.instance_variable_set(:@private_key, nil)
              Tina4::Auth.instance_variable_set(:@public_key, nil)
              Tina4::Auth.instance_variable_set(:@keys_dir, nil)
              Tina4::Auth.setup(@dir)
              # A stray API key would authorise every write regardless of the JWT.
              @prior_api_key = ENV.delete("TINA4_API_KEY")
              Tina4.bind_database(Tina4::Database.new("sqlite:///" + File.join(@dir, "test.db")))
              #{parent_tables}#{model}.create_table
              # `load` (not require) re-registers the routes after spec_helper's
              # after(:each) Router.clear! wipes them between examples.
              load File.expand_path("../src/routes/#{snake}.rb", __dir__)
            end

            after(:each) do
              ENV["TINA4_API_KEY"] = @prior_api_key if @prior_api_key
              FileUtils.rm_rf(@dir)
            end

            it "serves GET (read) publicly" do
              expect(client.get("/api/#{snake}").status).to eq(200)
            end

            #{write_examples}
          end
        RUBY
        write_test(snake, content)
        return
      end

      if model
        content = <<~RUBY
          # Tests for #{name} CRUD operations
          RSpec.describe "#{model}" do
            before(:each) do
              # tina4:edit  seed real fixtures for a real DB
              # Set up test fixtures
            end

            after(:each) do
              # Clean up after tests
            end

            it "lists #{snake}" do
              # tina4:edit  replace the tautology with a real assertion
              expect(true).to be true
            end

            it "gets a single #{singular}" do
              # TODO: implement
              expect(true).to be true
            end

            it "creates a #{singular}" do
              # TODO: implement
              expect(true).to be true
            end

            it "updates a #{singular}" do
              # TODO: implement
              expect(true).to be true
            end

            it "deletes a #{singular}" do
              # TODO: implement
              expect(true).to be true
            end
          end
        RUBY
      else
        class_name = name.split("_").map(&:capitalize).join
        content = <<~RUBY
          # Tests for #{name}
          RSpec.describe "#{class_name}" do
            before(:each) do
              # tina4:edit  seed real fixtures for a real DB
              # Set up test fixtures
            end

            after(:each) do
              # Clean up after tests
            end

            it "works as expected" do
              # tina4:edit  replace the tautology with a real assertion
              expect(true).to be true
            end
          end
        RUBY
      end

      write_test(snake, content)
    end

    # ── Generator: form ──────────────────────────────────────────────────

    def generate_form(name, flags = {})
      fields = fields_or_default(flags["fields"])
      # Targets an existing table — honour --table-name but stay quiet (#123).
      table = resolve_table(name, flags)
      route_name = to_route_name(name)

      # Input type mapping
      input_types = {
        "string" => "text", "str" => "text", "text" => "textarea",
        "int" => "number", "integer" => "number",
        "float" => "number", "numeric" => "number", "decimal" => "number",
        "bool" => "checkbox", "boolean" => "checkbox",
        "datetime" => "datetime-local", "blob" => "file",
      }

      dir = "src/templates/forms"
      gen_mkdir(dir)
      # Form template is for creating/editing ONE record, so the filename is
      # keyed by the singular class snake (order.twig), never by the plural
      # table (which for a reserved-word class Order would be orders.twig
      # and read wrong for a form).
      path = File.join(dir, "#{to_snake_case(name)}.twig")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      # Build form fields
      field_html = ""
      fields.each do |fname, ftype|
        itype = input_types[ftype] || "text"
        label = fname.tr("_", " ").split.map(&:capitalize).join(" ")
        step = %w[float numeric decimal].include?(ftype) ? ' step="0.01"' : ""

        if itype == "textarea"
          field_html += <<~HTML
                <div class="form-group mb-3">
                    <label for="#{fname}">#{label}</label>
                    <textarea id="#{fname}" name="#{fname}" class="form-control" rows="4" placeholder="#{label}">{{ item.#{fname} }}</textarea>
                </div>
          HTML
        elsif itype == "checkbox"
          field_html += <<~HTML
                <div class="form-group mb-3">
                    <label>
                        <input type="checkbox" id="#{fname}" name="#{fname}" value="1" {% if item.#{fname} %}checked{% endif %}>
                        #{label}
                    </label>
                </div>
          HTML
        else
          field_html += <<~HTML
                <div class="form-group mb-3">
                    <label for="#{fname}">#{label}</label>
                    <input type="#{itype}" id="#{fname}" name="#{fname}" class="form-control"#{step} value="{{ item.#{fname} }}" placeholder="#{label}">
                </div>
          HTML
        end
      end

      content = <<~HTML
        {# tina4:edit  restyle the form beyond the scaffolded defaults #}
        {% extends "base.twig" %}
        {% block title %}#{name} {% if item.id %}Edit{% else %}Create{% endif %}{% endblock %}
        {% block content %}
        <div class="container mt-4">
            <h1>{% if item.id %}Edit #{name}{% else %}Create #{name}{% endif %}</h1>
            <form method="post" action="/api/#{route_name}{% if item.id %}/{{ item.id }}{% endif %}">
                {{ form_token() }}
        #{field_html}        <button type="submit" class="btn btn-primary">
                    {% if item.id %}Update{% else %}Create{% endif %}
                </button>
                <a href="/api/#{route_name}" class="btn btn-secondary">Cancel</a>
            </form>
        </div>
        {% endblock %}
      HTML

      gen_write(path, content)
      puts "  Created #{path}"
    end

    # ── Generator: view ──────────────────────────────────────────────────

    def generate_view(name, flags = {})
      fields = fields_or_default(flags["fields"])
      # Targets an existing table — honour --table-name but stay quiet (#123).
      table = resolve_table(name, flags)
      route_name = to_route_name(name)

      cols = fields.map { |f, _| f }

      dir = "src/templates/pages"
      gen_mkdir(dir)

      # List view
      list_path = File.join(dir, "#{route_name}.twig")
      unless File.exist?(list_path)
        th = cols.map { |c| "<th>#{c.tr('_', ' ').split.map(&:capitalize).join(' ')}</th>" }.join("\n                ")
        td = cols.map { |c| "<td>{{ item.#{c} }}</td>" }.join("\n                ")

        list_content = <<~HTML
          {# tina4:edit  add sort / filter / pagination controls to the list #}
          {% extends "base.twig" %}
          {% block title %}#{name}s{% endblock %}
          {% block content %}
          <div class="container mt-4">
              <div class="d-flex justify-content-between align-items-center mb-3">
                  <h1>#{name}s</h1>
                  <a href="/#{route_name}/create" class="btn btn-primary">Add #{name}</a>
              </div>
              <table class="table">
                  <thead>
                      <tr>
                          <th>ID</th>
                          #{th}
                          <th>Actions</th>
                      </tr>
                  </thead>
                  <tbody>
                  {% for item in items %}
                      <tr>
                          <td>{{ item.id }}</td>
                          #{td}
                          <td>
                              <a href="/#{route_name}/{{ item.id }}" class="btn btn-sm btn-primary">View</a>
                              <a href="/#{route_name}/{{ item.id }}/edit" class="btn btn-sm btn-secondary">Edit</a>
                          </td>
                      </tr>
                  {% endfor %}
                  </tbody>
              </table>
          </div>
          {% endblock %}
        HTML

        gen_write(list_path, list_content)
        puts "  Created #{list_path}"
      end

      # Detail view — file named by the singular CLASS NAME (snake_case), not
      # the table name. When the class is a SQL reserved word the table has
      # been pluralised (Order -> orders), and reusing that name would
      # collide with the list view path just above. The class-name snake
      # (order.twig) is the natural detail-page filename and matches the
      # pre-reserved-word behaviour for every non-reserved class.
      detail_path = File.join(dir, "#{to_snake_case(name)}.twig")
      unless File.exist?(detail_path)
        detail_fields = cols.map do |c|
          "    <div class=\"mb-3\"><strong>#{c.tr('_', ' ').split.map(&:capitalize).join(' ')}:</strong> {{ item.#{c} }}</div>"
        end.join("\n")

        detail_content = <<~HTML
          {# tina4:edit  extend the detail view with related records or actions #}
          {% extends "base.twig" %}
          {% block title %}#{name} Detail{% endblock %}
          {% block content %}
          <div class="container mt-4">
              <div class="d-flex justify-content-between align-items-center mb-3">
                  <h1>#{name} \#{{ item.id }}</h1>
                  <div>
                      <a href="/#{route_name}/{{ item.id }}/edit" class="btn btn-secondary">Edit</a>
                      <a href="/#{route_name}" class="btn btn-outline-secondary">Back</a>
                  </div>
              </div>
          #{detail_fields}
          </div>
          {% endblock %}
        HTML

        gen_write(detail_path, detail_content)
        puts "  Created #{detail_path}"
      end
    end

    # ── Generator: auth ──────────────────────────────────────────────────

    def generate_auth(_name = nil, flags = {})
      puts "\n  Generating authentication scaffolding...\n"

      # 1. User model + migration (emit_test: false — auth emits its own broader
      #    register/login/me spec at step 5).
      generate_model("User", { "fields" => "email:string,password:string,role:string" }, emit_test: false)

      # 2. Auth routes
      dir = "src/routes"
      gen_mkdir(dir)
      auth_path = File.join(dir, "auth.rb")
      unless File.exist?(auth_path)
        content = <<~'RUBY'
          require_relative "../orm/user"

          # PUBLIC: register mints accounts before any token exists — clear BOTH
          # write gates (auth: false drops the bearer auth_handler; .no_auth
          # clears the router's auth_required).
          Tina4.post "/api/auth/register", auth: false do |request, response|
            # Register a new user
            # tina4:edit  harden the register flow (rate limit / captcha / password rules)
            email = request.body["email"].to_s
            password = request.body["password"].to_s

            if email.empty? || password.empty?
              next response.json({ error: "Email and password required" }, 400)
            end

            # Check if user exists
            existing = User.where("email = ?", [email])
            unless existing.empty?
              next response.json({ error: "Email already registered" }, 409)
            end

            # Create user with hashed password
            user = User.create({
              email: email,
              password: Tina4::Auth.hash_password(password),
              role: "user",
            })
            response.json({ message: "Registered", id: user.id }, 201)
          end.no_auth

          # PUBLIC: login mints the token — clear BOTH write gates (see register).
          Tina4.post "/api/auth/login", auth: false do |request, response|
            # Login with email and password
            # tina4:edit  harden the login flow (rate limit / lockout after N failures)
            email = request.body["email"].to_s
            password = request.body["password"].to_s

            users = User.where("email = ?", [email])
            if users.empty?
              next response.json({ error: "Invalid credentials" }, 401)
            end
            user = users.first

            unless Tina4::Auth.check_password(password, user.password)
              next response.json({ error: "Invalid credentials" }, 401)
            end

            # An older hash (fewer iterations) is replaced now the password is known.
            if Tina4::Auth.needs_rehash(user.password)
              user.password = Tina4::Auth.hash_password(password)
              user.save
            end

            token = Tina4::Auth.get_token({ user_id: user.id, email: user.email, role: user.role })
            response.json({ token: token })
          end.no_auth

          Tina4.get "/api/auth/me" do |request, response|
            # Get current authenticated user
            payload = Tina4::Auth.authenticate_request(request.headers)
            if payload.nil?
              next response.json({ error: "Unauthorized" }, 401)
            end

            user = User.find(payload["user_id"])
            if user.nil?
              next response.json({ error: "User not found" }, 404)
            end

            response.json({ id: user.id, email: user.email, role: user.role })
          end
        RUBY

        gen_write(auth_path, content)
        puts "  Created #{auth_path}"
      end

      # 3. Login template
      forms_dir = "src/templates/forms"
      gen_mkdir(forms_dir)
      login_path = File.join(forms_dir, "login.twig")
      unless File.exist?(login_path)
        gen_write(login_path, <<~HTML)
          {% extends "base.twig" %}
          {% block title %}Login{% endblock %}
          {% block content %}
          {# No inline style attribute: a nonce lets this style block run under the
             strict default Content-Security-Policy. csp_nonce() is a built-in
             Frond global that returns this response's nonce. #}
          <style nonce="{{ csp_nonce() }}">.auth-form{max-width:400px;margin:0 auto}</style>
          <div class="container mt-4 auth-form">
              <h1>Login</h1>
              <form method="post" action="/api/auth/login">
                  {{ form_token() }}
                  <div class="form-group mb-3">
                      <label for="email">Email</label>
                      <input type="email" id="email" name="email" class="form-control" placeholder="Email" required>
                  </div>
                  <div class="form-group mb-3">
                      <label for="password">Password</label>
                      <input type="password" id="password" name="password" class="form-control" placeholder="Password" required>
                  </div>
                  <button type="submit" class="btn btn-primary w-100">Login</button>
                  <p class="mt-3 text-center"><a href="/register">Create an account</a></p>
              </form>
          </div>
          {% endblock %}
        HTML
        puts "  Created #{login_path}"
      end

      # 4. Register template
      register_path = File.join(forms_dir, "register.twig")
      unless File.exist?(register_path)
        gen_write(register_path, <<~HTML)
          {% extends "base.twig" %}
          {% block title %}Register{% endblock %}
          {% block content %}
          <style nonce="{{ csp_nonce() }}">.auth-form{max-width:400px;margin:0 auto}</style>
          <div class="container mt-4 auth-form">
              <h1>Register</h1>
              <form method="post" action="/api/auth/register">
                  {{ form_token() }}
                  <div class="form-group mb-3">
                      <label for="email">Email</label>
                      <input type="email" id="email" name="email" class="form-control" placeholder="Email" required>
                  </div>
                  <div class="form-group mb-3">
                      <label for="password">Password</label>
                      <input type="password" id="password" name="password" class="form-control" placeholder="Password" minlength="8" required>
                  </div>
                  <button type="submit" class="btn btn-primary w-100">Register</button>
                  <p class="mt-3 text-center"><a href="/login">Already have an account?</a></p>
              </form>
          </div>
          {% endblock %}
        HTML
        puts "  Created #{register_path}"
      end

      # 5. Auth test — real register/login/me end-to-end (real Router, real Auth
      #    JWT + PBKDF2, real SQLite). Replaces the old placeholder stub spec.
      emit_auth_test

      puts "\n  Authentication scaffolding complete."
      puts "  Run: tina4ruby migrate"
      puts "  POST /api/auth/register  - create account"
      puts "  POST /api/auth/login     - get JWT token"
      puts "  GET  /api/auth/me        - get profile (requires token)"
    end

    # ── Scaffolding-first logic generators (wiring + AI-FILL placeholder) ─────
    #
    # Each grounds on the REAL current tina4-ruby API (verified against the
    # source, file:line) and drops the ai_fill() AI-FILL placeholder (raise
    # NotImplementedError) where the custom logic goes:
    #   service   -> lib/tina4/service_runner.rb  Tina4::ServiceRunner.register/.discover/.list
    #                (via the Tina4.service DSL, lib/tina4.rb:431)
    #   queue     -> lib/tina4/queue.rb           Tina4::Queue#push / #consume
    #                lib/tina4/job.rb              Job#payload / #complete / #fail
    #   validator -> lib/tina4/validator.rb        Tina4::Validator (#required/#email/#is_valid?)
    #   seeder    -> lib/tina4/seeder.rb           Tina4::FakeData / Tina4.seed_orm
    #   websocket -> lib/tina4/router.rb           Tina4.websocket (connection, event, data)
    #   listener  -> lib/tina4/events.rb           Tina4::Events.on / .emit

    # ── Generator: service ────────────────────────────────────────────────
    #
    #   tina4ruby generate service Cleanup --every 5m
    #   tina4ruby generate service Report --cron "0 3 * * *"
    def generate_service(name, flags = {})
      snake = to_snake_case(name)
      cron = flags["cron"]
      if cron && cron != true
        options_kw = "timing: #{cron.inspect}"   # ServiceRunner cron key is :timing
        note = "cron '#{cron}'"
      else
        seconds = parse_every(flags["every"])
        options_kw = "interval: #{seconds}"
        note = "every #{seconds}s"
      end

      dir = "src/services"
      gen_mkdir(dir)
      path = File.join(dir, "#{snake}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      body = ai_fill(
        "#{snake}_task",
        "do the scheduled work for this service",
        "context.name / context.running (Tina4::ServiceContext); call your ORM / app code",
        "service:#{snake}: implement the scheduled task",
        given: "context -> Tina4::ServiceContext (.name, .running, .last_run, .error_count)",
        ground: 'tina4_context("background service scheduled task", "ruby")'
      )
      content = <<~RUBY
        # #{name} background service — runs #{note} via Tina4::ServiceRunner.
        #
        # Registered on load by Tina4.service(...). `tina4ruby start` does NOT
        # auto-start services (src/services is not on the boot auto-discover path,
        # lib/tina4.rb:566). Wire a runner explicitly to run it:
        #
        #     Tina4::ServiceRunner.discover("src/services")  # loads this file
        #     Tina4::ServiceRunner.start
        #
        # The block receives a Tina4::ServiceContext; a daemon-style task would
        # loop while context.running.

        def #{snake}_task(context)
        #{body.chomp}
        end

        # Wiring: registers "#{snake}" on the class-level ServiceRunner registry;
        # appears in Tina4::ServiceRunner.list.
        Tina4.service("#{snake}", #{options_kw}) { |context| #{snake}_task(context) }
      RUBY
      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real ServiceRunner registration/discovery spec.
      emit_service_test(name, snake)
    end

    # ── Generator: queue ──────────────────────────────────────────────────
    #
    #   tina4ruby generate queue order-emails
    def generate_queue(name, flags = {})
      topic = name.sub(%r{^/}, "")
      slug = to_snake_case(topic.gsub(/[^0-9a-zA-Z]+/, "_")).gsub(/\A_+|_+\z/, "")
      slug = "topic" if slug.empty?

      dir = "src/services"  # consumer runs as a daemon service (see below)
      gen_mkdir(dir)
      path = File.join(dir, "#{slug}_consumer.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      body = ai_fill(
        "handle_#{slug}",
        "process ONE #{topic} job payload",
        "your ORM / Tina4::Messenger code; return to ack (job.complete), raise to nack (job.fail)",
        "queue:#{topic}: process the job payload",
        given: "payload -> the pushed Hash (job.payload)",
        ground: 'tina4_context("process a queue job", "ruby")'
      )
      content = <<~RUBY
        # #{topic} queue — producer + consumer worker.
        #
        # Produce from anywhere:   publish_#{slug}({ ... })
        # The consumer is a long-running worker wired as a daemon service so
        #     Tina4::ServiceRunner.discover("src/services"); Tina4::ServiceRunner.start
        # runs it without blocking boot. Tina4::ServiceRunner.stop ends it between
        # jobs; call it from Tina4.on_shutdown { Tina4::ServiceRunner.stop } so a
        # shutdown never cuts a job in half.

        # Enqueue a #{topic} job for the worker below to process. Returns the Tina4::Job.
        def publish_#{slug}(payload)
          Tina4::Queue.new(topic: "#{topic}").push(payload)
        end

        # Process ONE #{topic} job payload (`payload` is job.payload — the pushed data).
        def handle_#{slug}(payload)
        #{body.chomp}
        end

        # Long-running #{topic} worker: takes one job at a time, acks it with
        # job.complete, nacks it with job.fail. `context` is the
        # Tina4::ServiceContext under ServiceRunner; it polls until
        # ServiceRunner.stop clears context.running. Called with no context it
        # polls until the process ends.
        def consume_#{slug}(context = nil)
          queue = Tina4::Queue.new(topic: "#{topic}")
          stopped = -> { context && !context.running }
          until stopped.call
            job = queue.pop
            if job.nil?
              10.times { break if stopped.call; sleep 0.1 } # idle: poll about once a second
              next
            end
            begin
              handle_#{slug}(job.payload)
              job.complete             # ack — job done, removed from the queue
            rescue StandardError, NotImplementedError => e
              job.fail(e.message)      # nack — retry / dead-letter (an unfilled stub too)
            end
          end
        end

        # Wiring: consumer runs as a daemon service (manages its own poll loop).
        # Discovered by Tina4::ServiceRunner.discover("src/services"). The `topic`
        # + per-job `handle` options let `tina4ruby queue work #{topic}` drive this
        # consumer directly (own the poll loop / bounded --once drain) without
        # wiring a ServiceRunner.
        Tina4.service("#{topic}-consumer", daemon: true, topic: "#{topic}", handle: method(:handle_#{slug})) { |context| consume_#{slug}(context) }
      RUBY
      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real file-backed Queue spec (push a real job + daemon wiring).
      emit_queue_test(topic, slug)
    end

    # ── Generator: validator ──────────────────────────────────────────────
    #
    #   tina4ruby generate validator CreateUser
    def generate_validator(name, flags = {})
      snake = to_snake_case(name)
      dir = "src/validators"
      gen_mkdir(dir)
      path = File.join(dir, "#{snake}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      # Ships a working starter rule (not a loud stub): a rules-less validator
      # validates nothing, so there would be no negative case for the co-emitted
      # valid/invalid spec to assert against. `required("name")` mirrors the model
      # generator's default `name` field — edit it for your real payload.
      body = extend_marker(
        "add / adjust the rules for your #{name} payload",
        'e.g. validator.email("email").min_length("name", 2).integer("age") · ' \
        'ground: tina4_context("validate request body with Validator", "ruby")'
      ) + %(  validator.required("name")\n)
      content = <<~RUBY
        # #{name} request validator.
        #
        # Tina4::Validator comes with `require "tina4"` — no extra require needed.
        # This FILE is not auto-discovered though (only src/routes/ and src/orm/
        # are), so require it from the route that validates:
        #     require_relative "../validators/#{snake}"
        #     v = validate_#{snake}(request.body)
        #     next response.json({ error: v.errors.first[:message] }, 400) unless v.is_valid?

        def validate_#{snake}(data)
          validator = Tina4::Validator.new(data)
        #{body.chomp}
          validator
        end
      RUBY
      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real valid + invalid spec against the starter rule.
      emit_validator_test(name, snake)
    end

    # ── Generator: seeder ─────────────────────────────────────────────────
    #
    #   tina4ruby generate seeder Product
    def generate_seeder(name, flags = {})
      # Targets an existing table — honour --table-name but stay quiet (#123).
      table = resolve_table(name, flags)
      model_snake = to_snake_case(name)
      dir = "seeds"
      gen_mkdir(dir)
      path = File.join(dir, "#{table}_seeder.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      # Ships working out of the box (not a loud stub): seed_orm auto-fills every
      # field by type/name, so a zero-override seeder already seeds real rows.
      # Return overrides only for fields that need a specific shape.
      body = extend_marker(
        "override #{name} fields that need a specific shape (optional)",
        'e.g. { "email" => ->(fake) { fake.email }, "status" => "active" } · ' \
        'ground: tina4_context("seed ORM model with FakeData", "ruby")'
      ) + %(  {}\n)
      content = <<~RUBY
        # Seeder for #{name} — run with: tina4ruby seed
        #
        # Executed top-to-bottom by `tina4ruby seed` (Tina4.seed_dir loads each
        # file in seeds/, lib/tina4/seeder.rb:890). Tina4.seed_orm auto-fills every
        # field by type/name; override the ones that need a specific shape via
        # #{table}_field_overrides.
        require_relative "../src/orm/#{model_snake}"

        # Map #{name} fields -> Tina4::FakeData generators (or static values).
        # Each callable receives a FakeData instance:
        #     { "email" => ->(fake) { fake.email }, "status" => "active" }
        def #{table}_field_overrides(fake)
        #{body.chomp}
        end

        # Wiring: seed rows via Tina4.seed_orm. Guarded on a bound database so
        # merely LOADING this file (e.g. from another script) is a no-op — only
        # `tina4ruby seed` (which binds the DB first) actually seeds. seed_orm
        # auto-fills every field, so this works out of the box.
        if Tina4.database
          fake = Tina4::FakeData.new
          summary = Tina4.seed_orm(#{name}, count: 20, overrides: #{table}_field_overrides(fake))
          puts "Seeded #{'#'}{summary.seeded} #{name} row(s), #{'#'}{summary.failed} failed"
        end
      RUBY
      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real seeding spec (runs the seeder against real SQLite).
      emit_seeder_test(name, table)
    end

    # ── Generator: websocket ──────────────────────────────────────────────
    #
    #   tina4ruby generate websocket chat
    #   tina4ruby generate websocket /ws/rooms/{id}
    def generate_websocket(name, flags = {})
      raw = name.strip
      ws_path = raw.start_with?("/") ? raw : "/ws/#{raw.sub(%r{^/}, '')}"
      slug = to_snake_case(raw.gsub(%r{\A/+|/+\z}, "").gsub(/[^0-9a-zA-Z]+/, "_")).gsub(/\A_+|_+\z/, "")
      slug = "ws" if slug.empty?
      base = slug.start_with?("ws_") ? slug[3..] : slug
      base = "ws" if base.nil? || base.empty?
      handler = "#{base}_ws"

      dir = "src/routes"  # Tina4.websocket auto-registers on load (src/routes is discovered)
      gen_mkdir(dir)
      path = File.join(dir, "ws_#{base}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      body = ai_fill(
        handler,
        %(handle an inbound "message" frame on #{ws_path}),
        "connection.broadcast(data)  or  connection.send(payload)  (Tina4 WebSocketConnection)",
        "websocket:#{ws_path}: handle the inbound message",
        given: "connection -> WebSocketConnection; event -> :open/:message/:close; data -> String on :message",
        ground: 'tina4_context("websocket broadcast message", "ruby")',
        indent: "    "
      )
      content = <<~RUBY
        # #{ws_path} WebSocket route.
        #
        # Registered on load by Tina4.websocket (src/routes is auto-discovered at
        # boot, lib/tina4.rb:566). The server invokes the block as
        # (connection, event, data) for each event: :open (connect), :message
        # (inbound frame), :close (disconnect). Use Tina4.secure_websocket instead
        # to require a JWT on the upgrade; connection.broadcast / connection.send
        # reach the other clients.
        Tina4.websocket "#{ws_path}" do |connection, event, data|
          case event
          when :open
            connection.send('{"type":"welcome"}')
          when :close
            # client disconnected — nothing to clean up yet
          else # :message
        #{body.chomp}
          end
        end
      RUBY
      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real handler spec (Router registration + drives the handler).
      emit_websocket_test(ws_path, base, handler)
    end

    # ── Generator: listener ───────────────────────────────────────────────
    #
    #   tina4ruby generate listener user.created
    def generate_listener(name, flags = {})
      event = name.strip
      slug = to_snake_case(event.gsub(/[^0-9a-zA-Z]+/, "_")).gsub(/\A_+|_+\z/, "")
      slug = "event" if slug.empty?

      dir = "src/listeners"
      gen_mkdir(dir)
      path = File.join(dir, "#{slug}.rb")
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end

      body = ai_fill(
        "on_#{slug}",
        "react to the '#{event}' event",
        "your app code — Tina4::Messenger, an ORM write, or Tina4::Events.emit(...) a follow-up",
        "listener:#{event}: react to the event payload",
        given: %(data -> whatever Tina4::Events.emit("#{event}", data) passed),
        ground: 'tina4_context("event listener reaction", "ruby")'
      )
      content = <<~RUBY
        # Listener for the '#{event}' event.
        #
        # NOT auto-loaded at boot — src/listeners is not on the auto-discover path
        # (lib/tina4.rb:566 scans routes/api/orm only). Require this file from
        # app.rb (or an initializer) so Tina4::Events.on binds it:
        #     require_relative "src/listeners/#{slug}"
        # Fires when something calls Tina4::Events.emit("#{event}", data). Listeners
        # are isolated — a raise is logged and the other listeners still run (pass
        # strict: true to emit to re-raise instead).
        def on_#{slug}(data = nil)
        #{body.chomp}
        end

        # Wiring: bind the reaction on the real event bus.
        Tina4::Events.on("#{event}") { |data| on_#{slug}(data) }
      RUBY
      gen_write(path, content)
      puts "  Created #{path}"

      # Co-emit a real event-bus spec (emit the real event, assert it ran).
      emit_listener_test(event, slug)
    end

    # ── co-emitted tests: every code-producing generator ships a real spec ──
    #
    # One shared writer (#write_test) + one focused builder per generator. The
    # builders are NOT copy-paste boilerplate — each drives a different real
    # subsystem (real SQLite / TestClient / Router / ServiceRunner / Queue /
    # event bus), grounded on the same real-collaborator patterns the
    # scaffolding-first acceptance matrix already proves. CRUD-shaped scaffolds
    # (working code) get behavioural specs; logic-shaped scaffolds (loud
    # NotImplementedError stubs) get wiring specs + a lock-in that the
    # placeholder fails loud. `test` itself (it IS the test generator) and
    # form/view (template-only, no Ruby logic to run) are the only exemptions.
    # Ruby mirror of the Python master's _write_test + _emit_* builders
    # (tina4_python/cli/__init__.py, owner req 2026-07-10, Phase 4).

    # Write a co-emitted spec to spec/<name>_spec.rb — the SINGLE place a
    # generated spec is written (path + overwrite refusal + the "Created" line
    # every generator prints). Generalized from #generate_test so the generators
    # share one rule instead of a dozen copy-pasted write blocks.
    def write_test(test_name, content)
      dir = "spec"
      gen_mkdir(dir)
      path = File.join(dir, "#{test_name.to_s.tr("/", "_")}_spec.rb") # a nested route name flattens
      if File.exist?(path)
        puts "  File already exists: #{path}"
        return
      end
      gen_write(path, content)
      puts "  Created #{path}"
    end

    # snake/kebab/dotted -> PascalCase: user_created -> UserCreated.
    def pascalize(name)
      name.to_s.split(/[^0-9a-zA-Z]+/).reject(&:empty?).map { |part| part[0].upcase + part[1..].to_s }.join
    end

    # A source-text Ruby literal that is a valid value for a scaffolded field
    # type (used to build a real create() payload in the model spec).
    def sample_literal(field_type)
      {
        "int" => "1", "integer" => "1",
        "float" => "1.5", "numeric" => "1.5", "decimal" => "1.5",
        "bool" => "true", "boolean" => "true",
        "datetime" => '"2020-01-01 00:00:00"',
        "blob" => '"x"',
        "fk" => "nil", # NULL satisfies a foreign key, with or without the constraint
      }.fetch((field_type || "string").to_s.downcase, '"sample"')
    end

    # ADR-0122: a constrained foreign key needs its parent's table first, or
    # create_table refuses. The require lines and create_table calls a generated
    # spec puts before +model+.create_table, one per referenced model of a field
    # that opted in (a plain fk needs no parent table).
    def fk_parent_setup(model, fk_specs)
      parents = (fk_specs || {}).values.select { |_m, action| action }.map(&:first).uniq - [model]
      requires = parents.map { |m| %(\nrequire_relative "../src/orm/#{to_snake_case(m)}") }.join
      tables = parents.map { |m| "#{m}.create_table\n    " }.join
      [requires, tables]
    end

    # model -> real SQLite roundtrip (create / read back / missing -> nil).
    def emit_model_test(model, table, fields, fk_specs = {})
      # Reuse the single DEFAULT_FIELDS constant rather than re-stating the
      # literal, so the co-emitted spec can never describe a shape the model
      # does not actually have.
      fields = fields.empty? ? DEFAULT_FIELDS.map(&:dup) : fields
      payload = fields.map { |fname, ftype| %("#{fname}" => #{sample_literal(ftype)}) }.join(", ")
      # Assert a STRING field round-trips (type-safe); else just the id round-trips
      # (avoids datetime/bool/float equality pitfalls on the read-back).
      string_field = fields.find { |_f, t| %w[string str text].include?((t || "string").to_s.downcase) }
      value_assert = string_field ? %(\n      expect(fetched.#{string_field[0]}).to eq("sample")) : ""
      parent_requires, parent_tables = fk_parent_setup(model, fk_specs)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real ORM roundtrip spec for #{model} — no mocks, real SQLite.
        #
        # Generated with src/orm/#{to_snake_case(model)}.rb by `tina4ruby generate model #{model}`.
        # The model scaffold is working code, so this passes on generation: it
        # binds a real on-disk SQLite database, creates the table, saves a row and
        # reads it back.
        require "spec_helper"
        require "tmpdir"
        require_relative "../src/orm/#{to_snake_case(model)}"#{parent_requires}

        RSpec.describe "#{model} model (real SQLite)" do
          before(:each) do
            @dir = Dir.mktmpdir("#{table}_model")
            Tina4.bind_database(Tina4::Database.new("sqlite:///" + File.join(@dir, "test.db")))
            #{parent_tables}#{model}.create_table
          end

          after(:each) { FileUtils.rm_rf(@dir) }

          it "creates a row and reads it back" do
            row = #{model}.create({ #{payload} })
            expect(row).not_to be_nil
            expect(row.id).not_to be_nil
            fetched = #{model}.find(row.id)
            expect(fetched).not_to be_nil
            expect(fetched.id).to eq(row.id)#{value_assert}
          end

          it "returns nil for a missing id" do
            expect(#{model}.find(999999)).to be_nil
          end
        end
      RUBY
      write_test("#{table}_model", content)
    end

    # route (no --model) -> real Router registration + the handler is a live loud
    # stub. (route --model reuses the secure-gate #generate_test spec instead.)
    def emit_route_stub_test(route)
      klass = pascalize(route)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Routing spec for #{route} — no mocks, real Router.
        #
        # Generated with src/routes/#{route}.rb by `tina4ruby generate route
        # #{route}` (no --model). The handlers start as AI-FILL stubs that raise
        # until you implement them. This tests what is live on generation: all
        # five routes register on the REAL Router, and the list handler is wired
        # and callable. It stays GREEN whether the stub still raises OR you have
        # filled it in — implementing the handler never turns this spec red.
        require "spec_helper"

        RSpec.describe "#{klass} routing (real Router)" do
          before(:each) { load File.expand_path("../src/routes/#{route}.rb", __dir__) }

          it "registers all five CRUD routes" do
            paths = Tina4::Router.routes.map { |r| [r.method, r.path] }
            expect(paths).to include(["GET", "/api/#{route}"])
            expect(paths).to include(["GET", "/api/#{route}/{id:int}"])
            expect(paths).to include(["POST", "/api/#{route}"])
            expect(paths).to include(["PUT", "/api/#{route}/{id:int}"])
            expect(paths).to include(["DELETE", "/api/#{route}/{id:int}"])
          end

          it "the list handler is wired (green as a stub AND when filled)" do
            # It starts as a loud AI-FILL stub (raises NotImplementedError); once
            # you implement it this spec STILL passes — it asserts wiring, never
            # that the stub is unfinished, so doing the work never turns red.
            route, = Tina4::Router.match("GET", "/api/#{route}")
            expect(route.handler).to respond_to(:call)
            request = Tina4::Request.new("REQUEST_METHOD" => "GET",
                                         "PATH_INFO" => "/api/#{route}", "QUERY_STRING" => "")
            begin
              result = route.handler.call(request, Tina4::Response.new)
            rescue NotImplementedError
              next # still the scaffold stub — expected until filled in
            end
            expect(result).not_to be_nil # filled in: must hand back a response
          end
        end
      RUBY
      write_test(route, content)
    end

    # middleware -> a request routed THROUGH the real server dispatch.
    def emit_middleware_test(name, snake)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real dispatch spec for the #{name} middleware — no mocks.
        #
        # Generated with src/middleware/#{snake}.rb by `tina4ruby generate
        # middleware #{name}`. Drives the middleware through the REAL server
        # dispatch (Tina4::Middleware.run_before / run_after) with a real Request +
        # Response — the same code path the live server runs.
        require "spec_helper"
        require "stringio"
        require_relative "../src/middleware/#{snake}"

        RSpec.describe "#{name} middleware (real dispatch)" do
          before(:each) { Tina4::Middleware.clear! if Tina4::Middleware.respond_to?(:clear!) }

          def build_request
            env = {
              "REQUEST_METHOD" => "GET", "PATH_INFO" => "/", "QUERY_STRING" => "",
              "HTTP_HOST" => "localhost", "rack.input" => StringIO.new("")
            }
            Tina4::Request.new(env)
          end

          it "before_* passes the request through (does not block the handler)" do
            response = Tina4::Response.new
            ok = Tina4::Middleware.run_before([#{name}], build_request, response)
            expect(ok).to be true                 # the scaffold does not halt the chain
            expect(response.status_code).to be < 400
          end

          it "after_* runs and leaves the response intact" do
            response = Tina4::Response.new
            Tina4::Middleware.run_after([#{name}], build_request, response)
            expect(response.status_code).to be < 400
          end
        end
      RUBY
      write_test(snake, content)
    end

    # service -> registrable / discoverable on the REAL ServiceRunner + loud stub.
    def emit_service_test(name, snake)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real ServiceRunner spec for the #{name} service — no mocks.
        #
        # Generated with src/services/#{snake}.rb by `tina4ruby generate service
        # #{name}`. Loading the file registers the scaffold on the REAL
        # class-level ServiceRunner registry; the task body is an AI-FILL stub that
        # raises until filled.
        require "spec_helper"
        require_relative "../src/services/#{snake}"

        RSpec.describe "#{pascalize(snake)} service (real ServiceRunner)" do
          it "registers on the ServiceRunner registry" do
            expect(Tina4::ServiceRunner.list.any? { |s| s[:name] == "#{snake}" }).to be true
          end

          it "the task is wired (green as a stub AND when filled)" do
            # Starts as a loud AI-FILL stub (raises NotImplementedError); once
            # implemented this spec STILL passes, so doing the work never turns red.
            expect(defined?(#{snake}_task)).to be_truthy
            begin
              #{snake}_task(nil)
            rescue NotImplementedError
              next # still the scaffold stub — expected until filled in
            end
          end
        end
      RUBY
      write_test(snake, content)
    end

    # queue -> push a REAL job onto the real file-backed Queue + daemon wiring.
    def emit_queue_test(topic, slug)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real file-backed Queue spec for the #{topic} worker — no mocks.
        #
        # Generated with src/services/#{slug}_consumer.rb by `tina4ruby generate
        # queue #{topic}`. Pushes a REAL job onto the real file-backed Queue and
        # asserts it is enqueued, and that the consumer is wired as a daemon
        # service. handle_#{slug} is an AI-FILL stub that raises until you fill it
        # — then assert the processed side effect here.
        require "spec_helper"
        require_relative "../src/services/#{slug}_consumer"

        RSpec.describe "#{pascalize(slug)} queue (real file-backed Queue)" do
          it "publish enqueues a real job" do
            before_size = Tina4::Queue.new(topic: "#{topic}").size
            job = publish_#{slug}({ "hello" => "world" })
            expect(job).not_to be_nil
            expect(job.id).not_to be_nil
            expect(Tina4::Queue.new(topic: "#{topic}").size).to be >= before_size + 1
          end

          it "the consumer is wired as a daemon service" do
            svc = Tina4::ServiceRunner.list.find { |s| s[:name] == "#{topic}-consumer" }
            expect(svc).not_to be_nil
            expect(svc[:options][:daemon]).to be true
          end

          it "handle_#{slug} is wired (green as a stub AND when filled)" do
            # Starts as a loud AI-FILL stub (raises NotImplementedError); once
            # implemented this spec STILL passes, so doing the work never turns red.
            expect(defined?(handle_#{slug})).to be_truthy
            begin
              handle_#{slug}({})
            rescue NotImplementedError
              next # still the scaffold stub — expected until filled in
            end
          end
        end
      RUBY
      write_test(slug, content)
    end

    # validator -> run the scaffold against valid + invalid real input.
    def emit_validator_test(name, snake)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real validation spec for validate_#{snake} — no mocks.
        #
        # Generated with src/validators/#{snake}.rb by `tina4ruby generate
        # validator #{name}`. The scaffold ships a starter rule (required "name"),
        # so this passes on generation — adjust the rules for your payload and
        # update these cases with them.
        require "spec_helper"
        require_relative "../src/validators/#{snake}"

        RSpec.describe "#{pascalize(snake)} validator" do
          it "valid input passes" do
            expect(validate_#{snake}({ "name" => "Ada" }).is_valid?).to be true
          end

          it "invalid input fails with errors" do
            result = validate_#{snake}({})
            expect(result.is_valid?).to be false
            expect(result.errors).not_to be_empty
          end
        end
      RUBY
      write_test(snake, content)
    end

    # seeder -> run the scaffold against real SQLite, assert rows created.
    def emit_seeder_test(model, table)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real seeding spec for the #{model} seeder — no mocks, real SQLite.
        #
        # Generated with seeds/#{table}_seeder.rb by `tina4ruby generate seeder
        # #{model}`. Binds a real SQLite DB, creates the table, then loads the
        # scaffolded seeder (its guarded block auto-fills every field via FakeData
        # and seeds rows) and asserts rows were created.
        require "spec_helper"
        require "tmpdir"
        require_relative "../src/orm/#{table}"

        RSpec.describe "#{model} seeder (real SQLite)" do
          before(:each) do
            @dir = Dir.mktmpdir("#{table}_seeder")
            Tina4.bind_database(Tina4::Database.new("sqlite:///" + File.join(@dir, "seed.db")))
            #{model}.create_table
          end

          after(:each) { FileUtils.rm_rf(@dir) }

          it "field_overrides returns a Hash" do
            load File.expand_path("../seeds/#{table}_seeder.rb", __dir__)
            expect(#{table}_field_overrides(Tina4::FakeData.new)).to be_a(Hash)
          end

          it "running the seeder creates rows" do
            load File.expand_path("../seeds/#{table}_seeder.rb", __dir__)
            expect(#{model}.count).to be >= 1
          end
        end
      RUBY
      write_test("#{table}_seeder", content)
    end

    # websocket -> real Router registration + drive the real handler (the
    # socket-free "close" event) directly (no mock socket).
    def emit_websocket_test(ws_path, base, _handler)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real handler spec for the #{ws_path} WebSocket route — no mocks.
        #
        # Generated with src/routes/ws_#{base}.rb by `tina4ruby generate websocket
        # ...`. Confirms the handler registers on the REAL Router and drives the
        # real handler for the :close event (no socket needed). The :message branch
        # is an AI-FILL stub that raises until you fill it; a full RFC6455 loopback
        # is out of scope for a unit spec, so assert its broadcast/response against
        # a live server once implemented.
        require "spec_helper"

        RSpec.describe "#{pascalize(base)} WebSocket (real Router)" do
          # `load` (not require) re-registers the handler after spec_helper's
          # after(:each) Router.clear! wipes the ws routes between examples.
          before(:each) { load File.expand_path("../src/routes/ws_#{base}.rb", __dir__) }

          def ws_route
            Tina4::Router.get_web_socket_routes.find { |r| r.path == "#{ws_path}" }
          end

          it "registers the handler on the Router ws routes" do
            expect(ws_route).not_to be_nil
          end

          it "handles the :close event cleanly (no connection needed)" do
            expect(ws_route.handler.call(nil, :close, nil)).to be_nil
          end

          it "the :message branch is wired (green as a stub AND when filled)" do
            # Starts as a loud AI-FILL stub (raises NotImplementedError); once
            # implemented this spec STILL passes, so doing the work never turns red.
            expect(ws_route.handler).to respond_to(:call)
            begin
              ws_route.handler.call(nil, :message, "hi")
            rescue NotImplementedError
              next # still the scaffold stub — expected until filled in
            end
          end
        end
      RUBY
      write_test("ws_#{base}", content)
    end

    # listener -> emit the REAL event on the real bus, assert the listener ran.
    def emit_listener_test(event, slug)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real event-bus spec for the '#{event}' listener — no mocks.
        #
        # Generated with src/listeners/#{slug}.rb by `tina4ruby generate listener
        # #{event}`. Confirms the listener binds on the REAL event bus and that
        # emitting the event reaches it. The reaction body is an AI-FILL stub that
        # raises until filled, so a strict emit re-raises here (proving it ran).
        require "spec_helper"

        RSpec.describe "#{pascalize(slug)} listener (real event bus)" do
          before(:each) do
            Tina4::Events.clear
            load File.expand_path("../src/listeners/#{slug}.rb", __dir__)
          end

          it "binds on the event bus" do
            expect(Tina4::Events.events).to include("#{event}")
            expect(Tina4::Events.listeners("#{event}").length).to be >= 1
          end

          it "emitting reaches the listener (green as a stub AND when filled)" do
            # Starts as a loud AI-FILL stub (strict emit re-raises
            # NotImplementedError); once implemented this spec STILL passes, so
            # doing the work never turns red.
            expect(Tina4::Events.listeners("#{event}").length).to be >= 1
            begin
              Tina4::Events.emit("#{event}", { "id" => 1 }, strict: true)
            rescue NotImplementedError
              next # still the scaffold stub — expected until filled in
            end
          end
        end
      RUBY
      write_test(slug, content)
    end

    # auth -> real register / login / me end-to-end via the real TestClient.
    # No dynamic names (always User + /api/auth/*), so a fully-literal
    # single-quoted heredoc keeps the emitted `#{token}` interpolation intact.
    def emit_auth_test
      content = <<~'RUBY'
        # frozen_string_literal: true
        #
        # Real auth spec — register / login / me via the real TestClient.
        #
        # Generated with the auth scaffold by `tina4ruby generate auth`. No mocks:
        # real Router, real Auth (PBKDF2 + JWT), real SQLite. register + login are
        # public (.no_auth); the token from login authenticates /api/auth/me.
        require "spec_helper"
        require "tmpdir"
        require_relative "../src/orm/user"

        RSpec.describe "Auth (register / login / me via real TestClient)" do
          let(:client) { Tina4::TestClient.new }

          before(:each) do
            @dir = Dir.mktmpdir("auth_spec")
            # Fresh RSA key material so get_token / valid_token agree.
            Tina4::Auth.instance_variable_set(:@private_key, nil)
            Tina4::Auth.instance_variable_set(:@public_key, nil)
            Tina4::Auth.instance_variable_set(:@keys_dir, nil)
            Tina4::Auth.setup(@dir)
            # A stray API key would authorise every request regardless of the JWT.
            @prior_api_key = ENV.delete("TINA4_API_KEY")
            Tina4.bind_database(Tina4::Database.new("sqlite:///" + File.join(@dir, "auth.db")))
            User.create_table
            # `load` (not require) re-registers the routes after spec_helper's
            # after(:each) Router.clear! wipes them between examples.
            load File.expand_path("../src/routes/auth.rb", __dir__)
          end

          after(:each) do
            ENV["TINA4_API_KEY"] = @prior_api_key if @prior_api_key
            FileUtils.rm_rf(@dir)
          end

          it "register, then duplicate 409, then login, then me with the token" do
            reg = client.post("/api/auth/register", json: { email: "a@b.c", password: "secret12" })
            expect(reg.status).to eq(201)

            dup = client.post("/api/auth/register", json: { email: "a@b.c", password: "secret12" })
            expect(dup.status).to eq(409)

            login = client.post("/api/auth/login", json: { email: "a@b.c", password: "secret12" })
            expect(login.status).to eq(200)
            token = login.json["token"]
            expect(token).not_to be_nil

            me = client.get("/api/auth/me", headers: { "Authorization" => "Bearer #{token}" })
            expect(me.status).to eq(200)
            expect(me.json["email"]).to eq("a@b.c")
          end

          it "login with the wrong password is 401" do
            client.post("/api/auth/register", json: { email: "x@y.z", password: "secret12" })
            bad = client.post("/api/auth/login", json: { email: "x@y.z", password: "WRONG" })
            expect(bad.status).to eq(401)
          end

          it "me without a token is 401" do
            expect(client.get("/api/auth/me").status).to eq(401)
          end
        end
      RUBY
      write_test("auth", content)
    end

    # migration (create_*) -> apply UP then DOWN against real SQLite via the real
    # Migration runner, asserting the table appears then disappears. Only for
    # CREATE migrations — a placeholder ALTER migration has no real SQL yet.
    def emit_migration_test(migration_name, table, _up_file, _down_file)
      content = <<~RUBY
        # frozen_string_literal: true
        #
        # Real migration spec for #{migration_name} — no mocks, real SQLite.
        #
        # Generated with the migration by `tina4ruby generate migration
        # #{migration_name}`. Runs the migration through the REAL Tina4::Migration
        # runner against a fresh real SQLite database, asserts the table exists,
        # then rolls back and asserts it is gone — the raw UP/DOWN SQL the runner
        # executes.
        require "spec_helper"
        require "tmpdir"

        RSpec.describe "#{pascalize(table)} migration (real SQLite up/down)" do
          it "UP creates the table and DOWN drops it" do
            dir = Dir.mktmpdir("#{table}_migration")
            db = Tina4::Database.new("sqlite:///" + File.join(dir, "mig.db"))
            migrations_dir = File.expand_path("../migrations", __dir__)
            migration = Tina4::Migration.new(db, migrations_dir: migrations_dir)

            migration.run
            expect(db.table_exists?("#{table}")).to be true

            migration.rollback(1)
            expect(db.table_exists?("#{table}")).to be false

            db.close
            FileUtils.rm_rf(dir)
          end
        end
      RUBY
      write_test("#{table}_migration", content)
    end

    # ── help ──────────────────────────────────────────────────────────────

    # Print the human-readable command reference.
    #
    # Generated from the COMMANDS, DELEGATED and GENERATORS registries — the SAME
    # single source of truth that drives dispatch (#run / #cmd_generate) and the
    # `commands --json` manifest — so the help text can never drift from what
    # the CLI actually does.
    def cmd_help(_argv = nil)
      command_rows = COMMANDS.map do |name, spec|
        ["#{name} #{spec[:usage]}".rstrip, spec[:summary]]
      end
      delegated_rows = DELEGATED.map do |name, spec|
        ["#{name} #{spec[:usage]}".rstrip, spec[:summary]]
      end
      generator_rows = GENERATORS.map do |name, spec|
        ["generate #{name} #{spec[:usage]}".rstrip, spec[:summary]]
      end
      # Align summaries in a column; a left cell longer than the cap overflows
      # cleanly (2-space gap) rather than pushing every other summary out.
      pad = [46, (command_rows + delegated_rows + generator_rows).map { |left, _| left.length }.max].min

      row = lambda do |left, summary|
        gap = left.length <= pad ? pad : left.length
        "  #{left.ljust(gap)}  #{summary}"
      end

      lines = ["Tina4 Ruby CLI", "", "Usage: tina4ruby <command> [options]", "", "Commands:"]
      lines += command_rows.map { |left, summary| row.call(left, summary) }
      lines += ["", "Delegated to the #{CLIENT_BINARY} client (same behaviour in every framework):"]
      lines += delegated_rows.map { |left, summary| row.call(left, summary) }
      lines += ["  (these run the #{CLIENT_BINARY} client — install: " \
                "curl -fsSL https://tina4.com/install.sh | sh)"]
      lines += ["", "Generators:"]
      lines += generator_rows.map { |left, summary| row.call(left, summary) }
      lines += [
        "",
        "Scaffolding-first: logic-shaped generators (route without --model, service,",
        "queue, validator, seeder, websocket, listener) emit wiring + an AI-FILL",
        "placeholder (raise NotImplementedError) where the custom logic goes; CRUD-",
        "shaped ones emit working code. Writes are secure by default; use --public",
        "to open them.",
        "",
        "Field types: string, int, float, bool, text, datetime, blob",
        "Table names: singular by default (Product -> product)",
        "",
        "https://tina4.com",
        "",
        "Run 'tina4ruby <command> --help' for more information on a command.",
      ]
      puts lines.join("\n")
    end

    # ── commands (self-describing manifest) ─────────────────────────────────

    # Build the machine-readable manifest of the CLI's command surface.
    #
    # Pure data: reads the COMMANDS and DELEGATED registries and the framework
    # version — no bootstrap, no database, no migrations, no app imports. This is
    # exactly what `commands --json` serializes and what the tina4 client consumes
    # to discover which commands this framework supports.
    #
    # Commands handed to the `tina4` client carry "delegated" => true, so the
    # manifest describes the WHOLE surface the CLI accepts while still saying who
    # implements each one. The client needs no change: its help renderer already
    # drops manifest names that clash with its own natives.
    #
    # Shape:
    #   { "framework" => "ruby", "version" => "<x.y.z>",
    #     "commands" => [ { "name", "summary", "args"?, "subcommands"?, "delegated"? }, ... ] }
    def commands_manifest
      require_relative "version"
      commands = COMMANDS.map do |name, spec|
        entry = { "name" => name, "summary" => spec[:summary] }
        entry["args"] = spec[:args].dup if spec[:args]
        entry["subcommands"] = spec[:subcommands].dup if spec[:subcommands]
        entry
      end
      commands += DELEGATED.map do |name, spec|
        entry = { "name" => name, "summary" => spec[:summary], "delegated" => true }
        entry["args"] = spec[:args].dup if spec[:args]
        entry
      end
      {
        "framework" => "ruby",
        "version"   => Tina4::VERSION,
        "commands"  => commands,
        # Contract for the `generate --json` envelope so a machine caller can
        # KNOW the envelope shape before it invokes generate (see cmd_generate).
        # Bump `version` when the envelope shape changes; add a new envelope
        # name rather than mutating the existing one.
        # ADR-0063: v1.1 adds two additive keys to `resolution` — `edit_hints[]`
        # (grep of every `# tina4:edit <label>` / `-- tina4:edit <label>` line
        # in the generated files) and `next[]` (curated actionable steps). Every
        # v1 key is preserved untouched, so a v1 caller reading v1.1 output
        # keeps working.
        "resolution_contract" => { "version" => "1.1", "envelope" => "generate_v1_1" }
      }
    end

    # Emit the CLI's own command surface — the self-describing manifest.
    #
    #   tina4ruby commands           human-readable list
    #   tina4ruby commands --json    machine-readable manifest (for the tina4 client)
    #
    # CHEAP + side-effect-free by contract: it only prints the static COMMANDS
    # registry plus the framework version. It MUST NOT bootstrap the framework,
    # open a database, run migrations, or load app modules — the tina4 client
    # calls this on `tina4 --help`, in any directory, so it must be instant and
    # safe to run anywhere.
    def cmd_commands(argv = nil)
      require "json"
      argv = argv || []
      manifest = commands_manifest

      if argv.include?("--json")
        puts JSON.pretty_generate(manifest)
        return
      end

      puts "\nTina4 #{manifest['framework']} - #{manifest['version']}\n\n"
      width = manifest["commands"].map { |command| command["name"].length }.max
      manifest["commands"].each do |command|
        marker = command["delegated"] ? " (#{CLIENT_BINARY} client)" : ""
        puts "  #{command['name'].ljust(width)}  #{command['summary']}#{marker}"
        if command["subcommands"]
          puts "  #{''.ljust(width)}    #{command['subcommands'].join(', ')}"
        end
      end
      puts
    end

    # ── config resolution ──────────────────────────────────────────────────

    DEFAULT_PORT = 7147
    DEFAULT_HOST = "0.0.0.0"

    # Priority: CLI flag > TINA4_PORT > PORT (deprecated) > default.
    #
    # This used to read bare PORT only, ignoring TINA4_PORT entirely, while
    # Tina4.resolve_bind_port (which WebServer/Tina4.run! use) and
    # Tina4.mcp_port (the +2000 supervisor port) both already read
    # TINA4_PORT first. So under `tina4ruby serve` with only TINA4_PORT set,
    # this method alone fell through to bare PORT/DEFAULT_PORT while the
    # AI port (base+1000, derived from THIS resolved base) and the supervisor
    # port derived from a DIFFERENT base -- three ports, two answers for the
    # same knob (DUALPORT-DEC-02, DUALPORT-BASE-PRECEDENCE). Not delegated to
    # Tina4.resolve_bind_port itself: this runs before `require_relative
    # "../tina4"` below, so the Tina4 module is not loaded yet at this point.
    def resolve_config(key, cli_value)
      case key
      when :port
        return cli_value if cli_value
        tina4_port = ENV["TINA4_PORT"]
        return tina4_port.to_i if tina4_port && tina4_port.match?(/\A\d+\z/)
        return ENV["PORT"].to_i if ENV["PORT"] && !ENV["PORT"].empty?
        DEFAULT_PORT
      when :host
        return cli_value if cli_value
        # Host: CLI flag > TINA4_HOST > HOST > default. TINA4_HOST wins over the
        # legacy plain HOST so a stray OS-level HOST (shared CI runners) can't
        # silently override the framework's bind. Parity with Python's
        # resolve_config.
        return ENV["TINA4_HOST"] if ENV["TINA4_HOST"] && !ENV["TINA4_HOST"].empty?
        return ENV["HOST"] if ENV["HOST"] && !ENV["HOST"].empty?
        # DEVADMIN-DEC-02 (feature 127): in dev/serve mode the dashboard exposes
        # an unauthenticated file/SQL/RCE surface, so the DEFAULT bind is
        # loopback, not 0.0.0.0. Only the DEFAULT changes: production
        # (TINA4_DEBUG off) keeps 0.0.0.0, and a developer who WANTS network
        # exposure sets TINA4_HOST=0.0.0.0 to override deliberately.
        Tina4::Env.is_truthy(ENV["TINA4_DEBUG"]) ? "127.0.0.1" : DEFAULT_HOST
      end
    end

    # ── shared helpers ────────────────────────────────────────────────────

    def load_routes(root_dir, entrypoints: true)
      # Tina4.initialize! has already discovered these folders for this root,
      # under the boot discovery rules (ADR-0112: strict outside debug, logged
      # and marked in debug). Loading them a second time here re-ran every
      # file, and with no rescue, so one broken route file killed `serve`
      # even in debug.
      unless Tina4.root_dir == root_dir
        route_dirs = %w[src/routes routes src/api api src/orm orm]
        route_dirs.each do |dir|
          route_dir = File.join(root_dir, dir)
          next unless Dir.exist?(route_dir)
          Dir.glob(File.join(route_dir, "**/*.rb")).sort.each { |f| load f }
        end
      end

      return unless entrypoints

      # Runtime and console boot load the application entrypoint. Inspection
      # commands opt out so they can never start a server or take over a port.
      app_file = File.join(root_dir, "app.rb")
      load app_file if File.exist?(app_file)

      index_file = File.join(root_dir, "index.rb")
      load index_file if File.exist?(index_file)
    end

    def create_project_structure(dir)
      %w[
        src/routes src/orm src/middleware src/templates src/templates/errors
        src/templates/forms src/templates/pages
        src/public src/public/css src/public/js src/public/images
        migrations logs spec seeds
      ].each do |subdir|
        FileUtils.mkdir_p(File.join(dir, subdir))
      end

      # Copy framework public assets into the project so they're visible
      framework_public = File.join(File.dirname(__FILE__), "public")
      project_public = File.join(dir, "src", "public")
      assets_to_copy = %w[
        css/tina4.css
        css/tina4.min.css
        js/tina4.min.js
        js/frond.min.js
        images/tina4-logo-icon.webp
      ]
      assets_to_copy.each do |asset|
        src = File.join(framework_public, asset)
        dst = File.join(project_public, asset)
        FileUtils.mkdir_p(File.dirname(dst))
        if File.exist?(src) && !File.exist?(dst)
          FileUtils.cp(src, dst)
          puts "  Copied #{asset}"
        end
      end
    end

    def create_sample_files(dir, project_name)
      # app.rb
      unless File.exist?(File.join(dir, "app.rb"))
        File.write(File.join(dir, "app.rb"), <<~RUBY)
          require "tina4"
          Tina4.initialize!(__dir__)
          app = Tina4::RackApp.new
          Tina4::WebServer.new(app, port: 7147).start
        RUBY
      end

      # Gemfile
      unless File.exist?(File.join(dir, "Gemfile"))
        # Same Gemfile `tina4 init ruby` writes. The gem is published as
        # "tina4ruby" ("tina4-ruby" does not exist, so bundle install failed),
        # and sqlite3 is an app dependency (ADR-0067): tina4ruby loads it lazily
        # for the default SQLite database but never declares it.
        File.write(File.join(dir, "Gemfile"), <<~RUBY)
          source "https://rubygems.org"

          gem "tina4ruby", "~> 3.0"

          # SQLite driver for the default database (TINA4_DATABASE_URL=sqlite:...).
          # tina4ruby loads it lazily; it is an app dependency, like pg or mysql2.
          gem "sqlite3", ">= 2.10.2"
        RUBY
      end

      # .env
      unless File.exist?(File.join(dir, ".env"))
        File.write(File.join(dir, ".env"), <<~TEXT)
          TINA4_DEBUG=true
          TINA4_LOG_LEVEL=ALL
        TEXT
      end

      # .gitignore
      unless File.exist?(File.join(dir, ".gitignore"))
        File.write(File.join(dir, ".gitignore"), <<~TEXT)
          .env
          .env.local
          .keys/
          logs/
          sessions/
          data/queue/
          .queue/
          *.db
          vendor/
        TEXT
      end

      # Dockerfile
      unless File.exist?(File.join(dir, "Dockerfile"))
        File.write(File.join(dir, "Dockerfile"), <<~DOCKERFILE)
          # === Build Stage ===
          FROM ruby:4.0-alpine3.23 AS builder

          # Install build dependencies
          RUN apk add --no-cache \\
              build-base \\
              libffi-dev \\
              gcompat

          WORKDIR /app

          # Copy dependency definition first (layer caching)
          COPY Gemfile Gemfile.lock* ./

          # Install gems
          RUN bundle config set --local without 'development test' && \\
              bundle install --jobs 4 --retry 3

          # Copy application code
          COPY . .

          # === Runtime Stage ===
          FROM ruby:4.0-alpine3.23

          # Runtime packages only
          RUN apk add --no-cache libffi gcompat

          WORKDIR /app

          # Copy installed gems
          COPY --from=builder /usr/local/bundle /usr/local/bundle

          # Copy application code
          COPY --from=builder /app /app

          EXPOSE 7147

          # Swagger defaults (override with env vars in docker-compose/k8s if needed).
          # The TINA4_ prefix is REQUIRED: the un-prefixed names are the legacy
          # v2/v3.11 forms, and check_legacy_env_vars! refuses to boot when it
          # finds one, so a generated image would exit 2 during startup.
          ENV TINA4_SWAGGER_TITLE="Tina4 API"
          ENV TINA4_SWAGGER_VERSION="0.1.0"
          ENV TINA4_SWAGGER_DESCRIPTION="Auto-generated API documentation"

          # Required: WebServer#start exits 1 unless the tina4 CLI launched it
          # (--managed) or this is set. A container has no CLI supervising it.
          ENV TINA4_OVERRIDE_CLIENT=true
          ENV TINA4_DEBUG=false

          # Liveness for Docker and Swarm: GET /health with the image's own Ruby
          # (no curl or wget), exit 0 only on a 2xx, inside the 3s timeout.
          # Kubernetes uses its own probes: /health for liveness, /ready for readiness.
          HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 CMD ["ruby", "-rnet/http", "-e", "begin; r = Net::HTTP.start('127.0.0.1', 7147, open_timeout: 1, read_timeout: 1.5) { |h| h.get('/health') }; exit(r.is_a?(Net::HTTPSuccess) ? 0 : 1); rescue StandardError; exit 1; end"]

          # Start the server on all interfaces
          CMD ["bundle", "exec", "tina4ruby", "start", "-p", "7147", "-h", "0.0.0.0", "--production"]
        DOCKERFILE
      end

      # .dockerignore
      unless File.exist?(File.join(dir, ".dockerignore"))
        File.write(File.join(dir, ".dockerignore"), <<~TEXT)
          .git
          .env
          .keys/
          logs/
          sessions/
          data/queue/
          .queue/
          *.db
          *.gem
          tmp/
          spec/
          vendor/bundle
        TEXT
      end

      # Base template
      templates_dir = File.join(dir, "src", "templates")
      unless File.exist?(File.join(templates_dir, "base.twig"))
        File.write(File.join(templates_dir, "base.twig"), <<~HTML)
          <!DOCTYPE html>
          <html lang="en">
          <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>{% block title %}#{project_name}{% endblock %}</title>
            <link rel="stylesheet" href="/css/tina4.min.css">
            {% block head %}{% endblock %}
          </head>
          <body>
            {% block content %}{% endblock %}
            <script src="/js/tina4.min.js"></script>
            <script src="/js/frond.min.js"></script>
            <!-- tina4-js reactive frontend (signals, components, router).
                 Served from the framework's bundled public dir, same as
                 tina4-python/example/src/templates/base.twig:47-48 and
                 tina4-php/example/src/templates/base.twig:47-48. -->
            <script src="/js/tina4js.min.js"></script>
            {% block scripts %}{% endblock %}
          </body>
          </html>
        HTML
      end
    end
  end
end
