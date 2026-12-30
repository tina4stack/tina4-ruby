# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# ── Core (always loaded) ──────────────────────────────────────────────
require_relative "tina4/version"
require_relative "tina4/constants"
require_relative "tina4/log"
require_relative "tina4/debug"  # backward compat alias
require_relative "tina4/env"
require_relative "tina4/port_probe" # bind-only free-port probe (find_available_port)
require_relative "tina4/csp"  # per-response CSP nonce (ADR-0088) — before response
require_relative "tina4/coep" # opt-in Cross-Origin-Embedder-Policy (ADR-0097)
require_relative "tina4/csrf_cookie"  # signed CSRF cookie for anonymous form tokens (ADR-0119)
require_relative "tina4/sqlite_path_resolver"
require_relative "tina4/row_symbolizer"
require_relative "tina4/router"
require_relative "tina4/route_set"
require_relative "tina4/request"
require_relative "tina4/response"
require_relative "tina4/dispatch_pipeline"
require_relative "tina4/rack_app"
require_relative "tina4/database_adapter"
require_relative "tina4/inherited_sockets" # ADR-0074 for drivers that hide their socket
require_relative "tina4/database_url"
require_relative "tina4/database"
require_relative "tina4/database_result"
require_relative "tina4/graph"
require_relative "tina4/point"
require_relative "tina4/foreign_key_index"
require_relative "tina4/field_types"
require_relative "tina4/model_collection"
require_relative "tina4/orm"
require_relative "tina4/query_builder"
require_relative "tina4/migration"
require_relative "tina4/auto_crud"
require_relative "tina4/database/sqlite3_adapter"
require_relative "tina4/template"
require_relative "tina4/frond"
require_relative "tina4/auth"
require_relative "tina4/session"
require_relative "tina4/sso"
require_relative "tina4/middleware"
require_relative "tina4/cors"
require_relative "tina4/rate_limit_policy"
require_relative "tina4/rate_limiter"
require_relative "tina4/health"
require_relative "tina4/readiness"
require_relative "tina4/shutdown"
require_relative "tina4/background"
require_relative "tina4/localization"
require_relative "tina4/container"
require_relative "tina4/service"
require_relative "tina4/service_runner"
require_relative "tina4/tcp"
require_relative "tina4/events"
require_relative "tina4/plan"
require_relative "tina4/project_index"
require_relative "tina4/dev_admin"
require_relative "tina4/feedback"
require_relative "tina4/dev_mailbox"
require_relative "tina4/ai"
require_relative "tina4/ai_client"
require_relative "tina4/cache"
require_relative "tina4/sql_translator"
require_relative "tina4/cache_backends"
require_relative "tina4/response_cache"
require_relative "tina4/html_element"
require_relative "tina4/error_overlay"
require_relative "tina4/test_client"
require_relative "tina4/test"
require_relative "tina4/docs"
require_relative "tina4/context"
require_relative "tina4/mcp"
require_relative "tina4/realtime"

# AI-agent experience: install the constant-lookup and require-path hint hooks
# LAST, once every real Tina4::* constant and every lib/tina4/*.rb file is
# discoverable. Idempotent — safe to load lib/tina4 more than once.
require_relative "tina4/import_helper"
Tina4::ImportHelper.install

module Tina4
  # Bind address, with the framework name winning over the bare one.
  #
  # TINA4_HOST > HOST (deprecated) > default. See resolve_bind_port.
  def self.resolve_bind_host(default = "0.0.0.0")
    tina4_host = ENV["TINA4_HOST"]
    return tina4_host if tina4_host && !tina4_host.empty?

    legacy = ENV["HOST"]
    if legacy && !legacy.empty?
      warn_deprecated_bind_var("HOST", "TINA4_HOST", legacy)
      return legacy
    end
    default
  end

  # Bind port, with the framework name winning over the bare one.
  #
  # TINA4_PORT > PORT (deprecated) > default. Bare PORT is a name anything can
  # set - a shared CI runner, a PaaS, another tool - and it should never
  # outrank the framework's own variable. It is still honoured so no deployment
  # breaks; the warning is what drives the move. Removal is 3.14.
  def self.resolve_bind_port(default = 7147)
    tina4_port = ENV["TINA4_PORT"]
    return tina4_port.to_i if tina4_port && tina4_port.match?(/\A\d+\z/)

    legacy = ENV["PORT"]
    if legacy && legacy.match?(/\A\d+\z/)
      warn_deprecated_bind_var("PORT", "TINA4_PORT", legacy)
      return legacy.to_i
    end
    default
  end

  # Warn ONCE per variable. Repeated on every call it is noise people filter.
  def self.warn_deprecated_bind_var(old_name, new_name, value)
    @warned_bind_vars ||= {}
    return if @warned_bind_vars[old_name]

    @warned_bind_vars[old_name] = true
    Tina4::Log.warning(
      "#{old_name} is deprecated and will be removed in 3.14 - use " \
      "#{new_name} instead (using #{value} from #{old_name})"
    )
  end

  # ── Lazy-loaded: database drivers ─────────────────────────────────────
  module Drivers
    autoload :SchemaSplit,    File.expand_path("tina4/drivers/schema_split", __dir__)
    autoload :SqliteDriver,   File.expand_path("tina4/drivers/sqlite_driver", __dir__)
    autoload :PostgresDriver, File.expand_path("tina4/drivers/postgres_driver", __dir__)
    autoload :MysqlDriver,    File.expand_path("tina4/drivers/mysql_driver", __dir__)
    autoload :MssqlDriver,    File.expand_path("tina4/drivers/mssql_driver", __dir__)
    autoload :FirebirdDriver, File.expand_path("tina4/drivers/firebird_driver", __dir__)
    autoload :MongodbDriver,  File.expand_path("tina4/drivers/mongodb_driver", __dir__)
    autoload :MongodbReadiness, File.expand_path("tina4/drivers/mongodb_readiness", __dir__)
    autoload :OdbcDriver,     File.expand_path("tina4/drivers/odbc_driver", __dir__)
  end

  # ── Lazy-loaded: session handlers ─────────────────────────────────────
  module SessionHandlers
    autoload :FileHandler,  File.expand_path("tina4/session_handlers/file_handler", __dir__)
    autoload :RedisHandler, File.expand_path("tina4/session_handlers/redis_handler", __dir__)
    autoload :MongoHandler,  File.expand_path("tina4/session_handlers/mongo_handler", __dir__)
    autoload :ValkeyHandler,   File.expand_path("tina4/session_handlers/valkey_handler", __dir__)
    autoload :MemcachedHandler, File.expand_path("tina4/session_handlers/memcached_handler", __dir__)
    autoload :DatabaseHandler, File.expand_path("tina4/session_handlers/database_handler", __dir__)
  end

  # ── Lazy-loaded: queue backends ───────────────────────────────────────
  module QueueBackends
    autoload :LiteBackend,     File.expand_path("tina4/queue_backends/lite_backend", __dir__)
    autoload :RabbitmqBackend, File.expand_path("tina4/queue_backends/rabbitmq_backend", __dir__)
    autoload :KafkaBackend,    File.expand_path("tina4/queue_backends/kafka_backend", __dir__)
    autoload :MongoBackend,    File.expand_path("tina4/queue_backends/mongo_backend", __dir__)
  end

  # ── Lazy-loaded: web server ───────────────────────────────────────────
  autoload :WebServer, File.expand_path("tina4/webserver", __dir__)
  autoload :HttpServer, File.expand_path("tina4/http_server", __dir__)
  autoload :FormParser, File.expand_path("tina4/form_parser", __dir__)

  # ── Lazy-loaded: optional modules ─────────────────────────────────────
  autoload :Swagger,             File.expand_path("tina4/swagger", __dir__)
  autoload :Crud,                File.expand_path("tina4/crud", __dir__)
  autoload :CRUD,                File.expand_path("tina4/crud", __dir__)
  autoload :API,                 File.expand_path("tina4/api", __dir__)
  autoload :APIResponse,         File.expand_path("tina4/api", __dir__)
  autoload :Ssrf,                File.expand_path("tina4/ssrf", __dir__)
  autoload :SsrfError,           File.expand_path("tina4/ssrf", __dir__)
  autoload :GraphQLType,         File.expand_path("tina4/graphql", __dir__)
  autoload :GraphQLSchema,       File.expand_path("tina4/graphql", __dir__)
  autoload :GraphQLParser,       File.expand_path("tina4/graphql", __dir__)
  autoload :GraphQLExecutor,     File.expand_path("tina4/graphql", __dir__)
  autoload :GraphQLError,        File.expand_path("tina4/graphql", __dir__)
  autoload :GraphQL,             File.expand_path("tina4/graphql", __dir__)
  autoload :WebSocket,           File.expand_path("tina4/websocket", __dir__)
  autoload :WebSocketConnection, File.expand_path("tina4/websocket", __dir__)
  autoload :DevReload,           File.expand_path("tina4/websocket", __dir__)
  autoload :WebSocketBackplane,  File.expand_path("tina4/websocket_backplane", __dir__)
  autoload :RedisBackplane,      File.expand_path("tina4/websocket_backplane", __dir__)
  autoload :NATSBackplane,       File.expand_path("tina4/websocket_backplane", __dir__)
  # MQTT 3.1.1 — zero-dependency IoT client (socket + pack/unpack only).
  # Autoloaded, not required: an app that never talks to a broker pays nothing.
  autoload :Mqtt,                File.expand_path("tina4/mqtt", __dir__)
  autoload :MqttError,           File.expand_path("tina4/mqtt", __dir__)
  autoload :MqttTimeoutError,    File.expand_path("tina4/mqtt", __dir__)
  autoload :MqttMessage,         File.expand_path("tina4/mqtt_message", __dir__)
  autoload :Push,                File.expand_path("tina4/push", __dir__)
  autoload :PushError,           File.expand_path("tina4/push", __dir__)
  autoload :Testing,             File.expand_path("tina4/testing", __dir__)
  # Queue / Messenger / DocStore were the last three optional subsystems still
  # loaded eagerly, so every `require "tina4"` paid for a queue backend, an
  # SMTP/IMAP client and a JSON1 document store even in an app that talks to
  # none of them. Every reference to them across the framework is inside a
  # method body (CLI commands, dev-admin handlers, MCP tools), so autoload
  # resolves them on first real use. `defined?(Tina4::Queue)` still answers
  # "constant" against an autoload entry WITHOUT triggering the load, so the
  # `if defined?(Tina4::Queue)` guards in dev_admin keep working and stay lazy.
  # queue.rb defines Job as well as Queue -- BOTH need an entry. An autoload
  # table is explicit where a `require` was implicit, so every constant a
  # newly-lazy file defines has to be listed or it becomes a NameError. Missing
  # Job here took the whole spec suite down to 0 examples.
  autoload :Queue,               File.expand_path("tina4/queue", __dir__)
  autoload :Job,                 File.expand_path("tina4/queue", __dir__)
  autoload :Messenger,           File.expand_path("tina4/messenger", __dir__)
  autoload :MessengerError,      File.expand_path("tina4/messenger", __dir__)
  autoload :MessengerConnectionError, File.expand_path("tina4/messenger", __dir__)

  # Factory for a Messenger configured from the environment.
  #
  # Defined HERE, eagerly, and not in messenger.rb: `autoload` only fires on a
  # CONSTANT reference, and a module function is not a constant. A cold
  # `require "tina4"; Tina4.create_messenger` therefore raised NoMethodError until
  # something else happened to touch Tina4::Messenger first -- the documented entry
  # point was unreachable on a fresh process. Naming the constant below is what
  # triggers the autoload.
  def self.create_messenger(**options)
    Tina4::Messenger.create_messenger(**options)
  end

  # ── dotenv surface, at the top level ──────────────────────────────
  #
  # Python, PHP and Node all expose these as plain module/namespace functions.
  # Ruby had them only as Tina4::Env.*, so the obvious cross-framework call
  # (Tina4.load_env) raised NoMethodError - a parity defect by the audit's rule
  # that a concept carries one name in all four, differing only in casing.
  #
  # These are thin delegators, defined EAGERLY for the same reason
  # create_messenger above is: `autoload` fires on a CONSTANT reference, and a
  # module function is not a constant, so a cold `require "tina4"` would
  # otherwise leave the documented entry point unreachable until something else
  # happened to touch Tina4::Env first. Naming Tina4::Env inside each body is
  # what triggers the autoload.
  #
  # Tina4::Env.* stays as the implementation namespace (PHP keeps Env:: the same
  # way). Neither is an alias of the other - one is the surface, one is the home.

  # Load .env.local then .env from a ROOT DIRECTORY (canonical in all four).
  def self.load_env(root = nil)
    root.nil? ? Tina4::Env.load_env : Tina4::Env.load_env(root)
  end

  def self.get_env(key, default = nil)
    Tina4::Env.get_env(key, default)
  end

  # Raises KeyError naming EVERY missing variable; returns the requested map.
  def self.require_env(*keys)
    Tina4::Env.require_env(*keys)
  end

  def self.has_env?(key)
    Tina4::Env.has_env?(key)
  end

  def self.all_env
    Tina4::Env.all_env
  end

  def self.reset_env
    Tina4::Env.reset_env
  end

  def self.truthy?(value)
    Tina4::Env.is_truthy(value)
  end

  # TINA4_TRUSTED_PROXIES holds an entry that cannot work (ADR-0049).
  class TrustedProxyConfigError < ArgumentError; end

  # Parsed TINA4_TRUSTED_PROXIES, cached on the raw env string so a change is
  # picked up but the parse does not run per request. [raw_value, networks]
  @trusted_proxy_cache = [nil, [].freeze]

  # Parse TINA4_TRUSTED_PROXIES. Raises Tina4::TrustedProxyConfigError.
  #
  # A comma list ("10.0.0.0/8, 192.168.1.5, ::1, fd00::/8") or a JSON array of
  # strings. Empty or unset means trust NOTHING, the secure default. Every
  # entry must be an exact address or a CIDR range: an empty member, a port,
  # brackets, a zone id, a hostname, a zero-padded octet, an out-of-range
  # prefix or a value mixing the two forms stops the boot (ADR-0049 supersedes
  # ADR-0019's skip-and-log), because a silently skipped entry leaves a real
  # proxy untrusted and looks like the whole site over-limiting. A CIDR with
  # host bits set names its network: 10.0.0.5/8 is 10.0.0.0/8.
  def self.parse_trusted_proxies(raw)
    text = raw.to_s.strip
    return [].freeze if text.empty?

    entries = if text.start_with?("[")
                parsed = begin
                  JSON.parse(text)
                rescue JSON::ParserError
                  nil
                end
                unless parsed.is_a?(Array) && parsed.all? { |entry| entry.is_a?(String) }
                  raise TrustedProxyConfigError,
                        "TINA4_TRUSTED_PROXIES=#{raw.inspect} is not valid: a list must be a JSON array of " \
                        'address or CIDR strings, e.g. ["10.0.0.0/8", "fd00::/8"].'
                end
                parsed
              else
                text.split(",", -1).map(&:strip)
              end
    entries.map do |entry|
      proxy_network(entry) || raise(
        TrustedProxyConfigError,
        "TINA4_TRUSTED_PROXIES=#{raw.inspect} is not valid: #{entry.inspect} is not an IP address or CIDR " \
        "range. Use exact addresses or networks, e.g. 10.0.0.0/8, 192.168.1.5, fd00::/8 (no ports, " \
        "brackets, zone ids or empty entries)."
      )
    end.freeze
  end

  # One trusted-proxy entry as a network (IPAddr), or nil when it is malformed.
  def self.proxy_network(entry)
    return nil if entry.empty? || entry.include?("%")

    head, slash, prefix = entry.partition("/")
    address = strict_ip(head)
    return nil if address.nil?
    return address.mask(address.ipv4? ? 32 : 128) if slash.empty?
    return nil unless prefix.match?(/\A[0-9]+\z/) && prefix.to_i <= (address.ipv4? ? 32 : 128)

    address.mask(prefix.to_i)
  end

  # Exactly one IP address as an IPAddr, or nil (ADR-0049). For configuration
  # and forwarded headers: no brackets, ports, zone ids, prefixes, hostnames,
  # surrounding blanks or zero-padded octets. IPv4-mapped IPv6 is unmapped.
  def self.strict_ip(value)
    text = value.to_s
    return nil if text.empty? || text != text.strip || text.match?(%r{[\[\]%/]})

    unmapped(IPAddr.new(text))
  rescue IPAddr::Error, ArgumentError
    nil
  end

  # An IPv4-mapped IPv6 address as its IPv4 form, so one client has one key.
  def self.unmapped(address)
    address.ipv6? && address.ipv4_mapped? ? address.native : address
  end

  # A SOCKET PEER as an IPAddr, or nil. The transport's own peer address is
  # read leniently (the "[::1]" bracket form, a zone id); configuration and
  # forwarded headers go through strict_ip, which refuses both.
  def self.peer_ip(value)
    text = normalise_ip(value)
    return nil if text.empty? || text.include?("/")

    unmapped(IPAddr.new(text))
  rescue IPAddr::Error, ArgumentError
    nil
  end

  # The canonical text of an address: IPv6 compressed lower case, IPv4-mapped
  # unmapped, so "2001:DB8:0:0:0:0:0:1" and "2001:db8::1" are one client.
  def self.canonical_ip(value)
    peer_ip(value)&.to_s || ""
  end

  # The configured trusted-proxy networks, from TINA4_TRUSTED_PROXIES.
  #
  # The boot validates the setting (an invalid one stops it); this is the
  # per-request read, cached on the raw string. Should the environment change
  # to an invalid value after boot, nothing is trusted - the safe reading -
  # and that is logged once.
  def self.trusted_proxy_networks
    raw = ENV["TINA4_TRUSTED_PROXIES"].to_s
    cached_raw, cached_networks = @trusted_proxy_cache
    return cached_networks if raw == cached_raw

    networks = begin
      parse_trusted_proxies(raw)
    rescue TrustedProxyConfigError => e
      Tina4::Log.error("#{e.message} Trusting no proxy.")
      [].freeze
    end
    @trusted_proxy_cache = [raw, networks]
    networks
  end

  # Is this address a configured trusted proxy?
  def self.trusted_proxy?(address)
    networks = trusted_proxy_networks
    return false if networks.empty?

    parsed = peer_ip(address)
    !parsed.nil? && networks.any? { |network| network.include?(parsed) }
  end

  # The canonical client address (ADR-0049), or "" when the peer is unknown.
  # The ONE resolver behind Tina4::Request#ip and the rate limiter's key.
  #
  # X-Forwarded-For is set by whoever sends it, so it is consulted only when
  # the raw socket peer is listed in TINA4_TRUSTED_PROXIES; otherwise the peer
  # IS the client. From a trusted peer every comma member must be exactly one
  # IP address: one malformed member (empty, a port, brackets, a zone id, a
  # hostname) voids the whole chain and the peer is used, so a malformed value
  # can never choose a rate-limit bucket. For a valid chain the RIGHTMOST hop
  # that is not itself a trusted proxy wins (a client can prepend; the proxy
  # appends); when every hop is trusted, the leftmost. With no X-Forwarded-For,
  # one valid X-Real-IP is used.
  def self.client_ip(peer, forwarded_for, real_ip)
    peer_address = peer_ip(peer)
    return "" if peer_address.nil?

    networks = trusted_proxy_networks
    return peer_address.to_s unless networks.any? { |network| network.include?(peer_address) }

    forwarded = forwarded_for.to_s
    unless forwarded.strip.empty?
      hops = forwarded.split(",", -1).map { |member| strict_ip(member.strip) }
      return peer_address.to_s if hops.any?(&:nil?)

      client = hops.reverse.find { |hop| networks.none? { |network| network.include?(hop) } }
      return (client || hops.first).to_s
    end

    real = real_ip.to_s.strip
    return peer_address.to_s if real.empty?

    (strict_ip(real) || peer_address).to_s
  end

  # Strip the decorations a peer address can arrive with: the "[::1]" bracket
  # form and an IPv6 zone id ("fe80::1%eth0").
  def self.normalise_ip(value)
    value = value.to_s.strip
    value = value[1...value.index("]")].to_s if value.start_with?("[") && value.include?("]")
    value = value.split("%", 2).first.to_s if value.include?("%")
    value
  end

  def self.env_bool(name, default: false)
    Tina4::Env.bool(name, default: default)
  end

  def self.env_int(name, default: 0)
    Tina4::Env.int(name, default: default)
  end

  def self.env_float(name, default: 0.0)
    Tina4::Env.float(name, default: default)
  end

  def self.env_str(name, default: "")
    Tina4::Env.str(name, default: default)
  end
  autoload :IMAP_CONNECTION_ERRORS, File.expand_path("tina4/messenger", __dir__)
  autoload :DocStore,            File.expand_path("tina4/docstore", __dir__)
  autoload :FakeData,            File.expand_path("tina4/seeder", __dir__)
  autoload :SeedError,           File.expand_path("tina4/seeder", __dir__)
  autoload :WSDL,                File.expand_path("tina4/wsdl", __dir__)
  # Validator is a counted framework feature and belongs on the main
  # `require "tina4"` surface like every other subsystem — PHP reaches
  # Tina4\Validator through composer's autoloader, Node exports Validator from
  # packages/core/src/index.ts, and Python resolves tina4_python.validator as a
  # submodule with no extra wiring. Ruby was the odd one out: validator.rb was
  # neither required nor autoloaded, so Tina4::Validator raised NameError after a
  # clean boot. Autoloaded (not eagerly required) so it still costs nothing until
  # a route actually validates. (feature-recount D5)
  autoload :Validator,           File.expand_path("tina4/validator", __dir__)
  BANNER = <<~'BANNER'

  ______ _             __ __
 /_  __/(_)___  ____ _/ // /
  / /  / / __ \/ __ `/ // /_
 / /  / / / / / /_/ /__  __/
/_/  /_/_/ /_/\__,_/  /_/
  BANNER

  # Environment variables that mean "this is a CI run" - the ADR-0070 union
  # across the four frameworks and the CLI. No one is there to see a tab.
  CI_ENV_VARS = %w[CI CONTINUOUS_INTEGRATION GITHUB_ACTIONS GITLAB_CI BUILDKITE
                   JENKINS_URL TF_BUILD TEAMCITY_VERSION].freeze
  # A CI variable set to one of these does not mean CI (ADR-0070 ci_false).
  CI_FALSE_VALUES = %w[false 0 no off].freeze

  # A file under src/ failed to load during a STRICT discovery pass - the boot
  # pass outside debug (ADR-0112, tina4-python#336). The original error is
  # `cause`; `file` names the file.
  class DiscoveryError < StandardError
    attr_reader :file

    def initialize(file, error)
      @file = file
      super("Refusing to start: #{file} failed to load (#{error.class}: #{error.message}). " \
            "A production boot stops on a file that cannot load, so the app never serves without it. " \
            "Fix the file, or set TINA4_STRICT_DISCOVER=false to serve without it (ADR-0112).")
    end
  end

  class << self
    attr_accessor :root_dir
    attr_reader :database

    # Bind a database connection.
    #   bind_database(db)                  → sets the global default (Tina4.database)
    #   bind_database(db, name: :analytics) → registers a named connection
    # A model with `self.db = :analytics` resolves from this named registry;
    # otherwise models fall back to the global default / TINA4_DATABASE_URL.
    def bind_database(db, name: nil)
      if name.nil?
        @database = db
      else
        (@databases ||= {})[name.to_sym] = db
      end
      db
    end

    # Named connection registry. bind_database(db, name:) populates it;
    # models with a Symbol/String `self.db` resolve against it.
    def databases = (@databases ||= {})

    # Build the startup banner's optional surface lines (issue #99).
    #
    # Only advertise a surface that is actually REACHABLE. In production, or with
    # TINA4_DEBUG off, /swagger and /__dev return 404 -- printing them anyway
    # both misleads an operator into believing a dev surface is exposed and sends
    # a developer to a dead link.
    #
    # Kept as a pure function of (port, two booleans) so the contract is unit
    # testable without booting a server and grepping stdout. Parity: Python
    # banner_surface_lines, PHP App::bannerSurfaceLines, Node bannerSurfaceLines.
    #
    # @return [Array<String>] zero, one or two ready-to-puts banner rows.
    def banner_surface_lines(port, swagger_enabled:, dev_admin_enabled:)
      lines = []
      lines << "  Swagger:   http://localhost:#{port}/swagger" if swagger_enabled
      lines << "  Dashboard: http://localhost:#{port}/__dev" if dev_admin_enabled
      lines
    end

    def print_banner(host: "0.0.0.0", port: 7147, server_name: nil)
      # TINA4_SUPPRESS — short-circuit ALL banner output for headless / CI runs.
      return if Tina4::Env.is_truthy(ENV["TINA4_SUPPRESS"])

      is_tty = $stdout.respond_to?(:isatty) && $stdout.isatty
      color = is_tty ? "\e[31m" : ""
      reset = is_tty ? "\e[0m" : ""

      is_debug = Tina4::Env.is_truthy(ENV["TINA4_DEBUG"])
      log_level = (ENV["TINA4_LOG_LEVEL"] || "ALL").upcase
      display = (host == "0.0.0.0" || host == "::") ? "localhost" : host

      # Auto-detect server name if not provided: Puma only when production
      # would actually pick it (ADR-0067), otherwise Tina4's own server.
      if server_name.nil?
        server_name = if !is_debug && !builtin_webserver_pinned? && puma_available?
                        "puma"
                      else
                        Tina4::HttpServer::SOFTWARE
                      end
      end

      puts "#{color}#{BANNER}#{reset}"
      puts "  TINA4 — The Intelligent Native Application 4ramework"
      puts "  Simple. Fast. Human. | Built for AI. Built for you."
      puts ""
      puts "  Server:    http://#{display}:#{port} (#{server_name})"
      # Only advertise a surface that is actually reachable (issue #99).
      banner_surface_lines(
        port,
        swagger_enabled: Tina4::Swagger.enabled?,
        dev_admin_enabled: is_debug
      ).each { |line| puts line }
      puts "  Debug:     #{is_debug ? 'ON' : 'OFF'} (Log level: #{log_level})"
      puts ""
    rescue
      puts "#{color}TINA4 Ruby v#{VERSION}#{reset}"
    end

    def initialize!(root_dir = Dir.pwd)
      @root_dir = root_dir

      # No banner here. The server start prints it (start_puma_server,
      # WebServer#start) once the bind host and port are resolved; printed from
      # here it named print_banner's defaults, localhost:7147, whatever the
      # server really bound. Python prints it from run() for the same reason.

      # Load environment. Precedence: real-env > .env.local > .env
      # (.env.local loads first, both first-wins, so a real env var always wins).
      Tina4::Env.load_env(root_dir)

      # Setup debug logging.
      #
      # No argument here, deliberately (ADR-0041). This used to pass `root_dir`,
      # and since Ruby correctly lets an explicit argument beat the environment,
      # that had two measured consequences in every booted Ruby app:
      # TINA4_LOG_DIR was ENTIRELY DEAD -- the documented variable could not
      # move the logs anywhere -- and because root_dir is an existing directory
      # it became the log directory itself, so tina4.log and error.log were
      # written into the PROJECT ROOT rather than the documented logs/.
      # root_dir is the framework's default, not a user instruction, so it
      # belongs below the environment. Resolution is now TINA4_LOG_DIR, then
      # logs/, matching Python and Node.
      Tina4::Log.configure
      Tina4::Log.info("Tina4 Ruby v#{VERSION} initializing...")

      # Fail-safe dev secret: in dev (and NOT CI/prod) mint a per-machine
      # random TINA4_SECRET into gitignored .env.local if it is blank; in
      # CI/prod with a blank secret, emit the actionable warning. Runs once at
      # boot after env load, before any auth use. Never crashes boot.
      Tina4::Auth.ensure_dev_secret(root_dir)

      # Point RS256 at <root>/.keys without creating anything: an
      # operator-provisioned key pair keeps working, and a blank secret no
      # longer mints one implicitly (ADR-0079 s2).
      Tina4::Auth.keys_root = root_dir

      # Refuse to serve with a secret anyone can reproduce: blank outside dev,
      # or set but shorter than 32 bytes in any mode (ADR-0079 s2). Raises
      # Tina4::Auth::InsecureSecretError naming TINA4_SECRET.
      Tina4::Auth.require_boot_secret!

      # Rate limiting (ADR-0049): off by default; TINA4_RATE_LIMIT=true turns
      # it on at 240 requests per 60 s per client address, a number sets the
      # limit. The policy is read and checked once, here - the limit, the
      # window, TINA4_RATE_LIMIT_URL and TINA4_TRUSTED_PROXIES, the topology,
      # and (when on) that a shared provider answers - so a value that cannot
      # work raises RateLimitConfigError and stops the boot before anything
      # listens. The dispatcher's rate_limit stage then counts each request
      # before CORS preflight, route matching and the auth gate.
      Tina4::RateLimitPolicy.load!

      # CORS: the six TINA4_CORS_* settings are resolved once, here, after .env:
      # a value that cannot work - '*' with credentials included - raises
      # Tina4::CorsConfigError naming it and stops the boot (ADR-0048). The
      # policy is applied to every response by the dispatch pipeline.
      Tina4::CorsMiddleware.config = Tina4::CorsPolicy.resolve

      # Auto-attach CSRF protection when TINA4_CSRF is enabled (OFF by default).
      # Mirrors the Python master's attach_csrf_from_env -- the env flag is the
      # switch; unset means no CSRF gate. Idempotent, so a re-init is safe.
      Tina4::CsrfMiddleware.attach_from_env

      # Security headers: register in the default chain UNCONDITIONALLY
      # (secure-by-default, SECHDR-DEC-01). Unlike CSRF this needs no opt-in -- a
      # default app ships X-Frame-Options/X-Content-Type-Options/CSP/etc. with no
      # code change. HSTS stays HTTPS-only. Idempotent.
      Tina4::SecurityHeadersMiddleware.attach

      # Load translations
      Tina4::Localization.load(root_dir)

      # Auto-wire t() into template globals if locales were loaded
      autowire_i18n_template_global

      # Connect database if configured
      setup_database

      # Framework routes FIRST, then the app's. Routes resolve in registration
      # order, so anything registered later cannot shadow these. Health and
      # readiness are not routes at all: they are the system tier, answered
      # before routing (Tina4::Health, ADR-0046).
      register_builtin_routes!

      # Auto-discover routes. Outside debug this pass is strict (ADR-0112,
      # tina4-python#336): a file that fails to load raises
      # Tina4::DiscoveryError out of initialize!, like the insecure-secret
      # refusal above, so the process exits 1 instead of serving without it.
      auto_discover(root_dir, strict: strict_discover?)

      # Configuration-first OIDC mounts after application discovery so a
      # canonical-path collision fails loudly rather than being shadowed.
      Tina4::Sso.mount_configured

      # Apply pending DB migrations on startup (non-breaking — see method doc).
      # Runs AFTER route discovery / DB bind, BEFORE serving.
      auto_migrate_on_startup!(root_dir)

      Tina4::Log.info("Tina4 initialized successfully")
    end

    # Initialize and start the web server.
    # This is the primary entry point for app.rb files:
    #   Tina4.initialize!(__dir__)
    #   Tina4.run!
    # Or combined: Tina4.run!(__dir__)
    def find_available_port(start, max_tries = 10)
      require "socket"
      max_tries.times do |offset|
        port = start + offset
        return port if Tina4::PortProbe.free?("127.0.0.1", port) # bind-only, never listens
      end
      start
    end

    # Open the app in a browser only when ALL of these hold (ADR-0070):
    #   * development: TINA4_DEBUG is truthy - never production or Puma
    #   * TINA4_NO_BROWSER is not truthy (true/1/yes/on, trimmed, any case)
    #   * --no-browser was not passed, and no_browser: true was not given
    #   * no CI variable vetoes (see ci_run?)
    # open_browser used to check none of it, so every app.rb booted through
    # run! - and every spec that did so - popped a real tab.
    def browser_launch_allowed?(argv: ARGV, no_browser: false)
      return false if no_browser
      return false unless Tina4::Env.is_truthy(ENV["TINA4_DEBUG"])
      return false if Tina4::Env.is_truthy(ENV["TINA4_NO_BROWSER"])
      return false if argv.include?("--no-browser")

      !ci_run?
    end

    # A CI variable vetoes when it is set to a non-empty value (after
    # trimming) that is not one of CI_FALSE_VALUES, case-insensitively - so
    # CI=woodpecker vetoes and CI=false does not (ADR-0070).
    def ci_run?
      CI_ENV_VARS.any? do |name|
        value = ENV[name].to_s.strip.downcase
        !value.empty? && !CI_FALSE_VALUES.include?(value)
      end
    end

    # TINA4_BROWSER_COMMAND names the launcher to run instead of the OS default
    # (open / start / xdg-open); it receives the URL as its only argument.
    def open_browser(url, no_browser: false)
      return unless browser_launch_allowed?(no_browser: no_browser)

      require "rbconfig"
      command = ENV["TINA4_BROWSER_COMMAND"].to_s.strip
      Thread.new do
        sleep 2
        if !command.empty? then system(command, url)
        else
          case RbConfig::CONFIG["host_os"]
          when /darwin/i then system("open", url)
          when /mswin|mingw/i then system("start", url)
          else system("xdg-open", url)
          end
        end
      end
    end

    # The framework's own routes, in ONE place. Both entry points call this:
    # Tina4.run! (app.rb) and the CLI's cmd_start. Anything added here is
    # available however the app was launched -- which is the whole point.
    #
    # Health and readiness are not among them: they are SYSTEM routes the
    # dispatcher answers before the route table (Tina4::Health, ADR-0046), so
    # a Router.clear!, a catch-all or a repeated registration cannot touch them.
    def register_builtin_routes!
      Tina4::Frond.register_live_endpoint!
    end

    # no_browser: true keeps the browser shut (Python run(no_browser=True));
    # false never forces one open (ADR-0070).
    def run!(root_dir = nil, port: nil, host: nil, debug: nil, no_browser: false)
      # Handle legacy call: run!(port: 7147) where root_dir receives the hash
      if root_dir.is_a?(Hash)
        port ||= root_dir[:port]
        host ||= root_dir[:host]
        debug = root_dir[:debug] if debug.nil? && root_dir.key?(:debug)
        no_browser ||= root_dir[:no_browser]
        root_dir = nil
      end
      root_dir ||= Dir.pwd

      # An explicit argument beats the environment (ADR-0041), so it goes into
      # the framework's own variables, which outrank everything else. Written
      # into the bare PORT/HOST it lost to TINA4_PORT/TINA4_HOST and warned the
      # app about a deprecated variable it never set.
      ENV["TINA4_PORT"] = port.to_s if port
      ENV["TINA4_HOST"] = host.to_s if host
      ENV["TINA4_DEBUG"] = debug.to_s unless debug.nil?

      initialize!(root_dir) unless @root_dir

      # Built-in routes now register inside initialize!, BEFORE route discovery,
      # so they cannot be shadowed by an app catch-all. Kept here as a safety net
      # for a caller that reaches run! without initialize! having run (the guard
      # above skips it when @root_dir is already set). register! is idempotent
      # and Router.add replaces in place, so a second call is a no-op.
      #
      # They used to be registered ONLY by the CLI's cmd_start, so an app booted
      # the documented way -- `Tina4.run!` from app.rb, which is what
      # `tina4 init ruby` scaffolds -- served 404 on /health while the identical
      # code under `tina4ruby serve` served 200.
      register_builtin_routes!

      # TINA4_HOST/TINA4_PORT BEFORE the bare names, not after.
      #
      # This had both the wrong way round: ENV.fetch("PORT", ...) returns PORT
      # whenever it is set, so a stray OS-level HOST or PORT outranked the
      # framework's own variable - the one the CLI documents and prefers, and
      # the one Tina4::WebServer a few files away already reads first. Two code
      # paths in one framework disagreeing about the same variable.
      #
      # Bare HOST/PORT stay honoured so nothing breaks, and warn so the
      # migration happens. Removal is 3.14.
      host = Tina4.resolve_bind_host
      port = Tina4.resolve_bind_port(7147)

      actual_port = find_available_port(port)
      if actual_port != port
        Tina4::Log.info("Port #{port} in use, using #{actual_port}")
        port = actual_port
      end

      display_host = (host == "0.0.0.0" || host == "::") ? "localhost" : host
      url = "http://#{display_host}:#{port}"

      # Every route is registered now: fix the health/readiness settings for
      # this server, refuse an app route on a reserved path, start the uptime
      # clock. Raises Tina4::SystemRouteError, which stops the boot (ADR-0046).
      Tina4::Health.boot!

      # A middleware without a hook would never run: a guard that guards nothing.
      # Raises Tina4::MiddlewareConfigError, which stops the boot (ADR-0123).
      Tina4::Middleware.assert_hooks!

      app = Tina4::RackApp.new(root_dir: root_dir)
      is_debug = Tina4::Env.is_truthy(ENV["TINA4_DEBUG"])

      # Puma when the APPLICATION bundles it (ADR-0067), otherwise the
      # built-in server - in development AND production, as in Python.
      if !is_debug && !builtin_webserver_pinned? && puma_available?
        start_puma_server(app, host: host, port: port)
        return
      end

      open_browser(url, no_browser: no_browser)
      server = Tina4::WebServer.new(app, host: host, port: port)
      server.start
    end

    # TINA4_DEFAULT_WEBSERVER=TRUE pins Tina4's BUILT-IN server even when the
    # application bundles Puma, which production would otherwise pick
    # (ADR-0067). Unset/FALSE: Puma if it is loadable, else the built-in server.
    #
    # This is NOT the remedy for a production shutdown problem - an operator
    # must never have to give up Puma to get their database connections closed.
    # It exists so CI can pin the built-in server deterministically without
    # having to switch TINA4_DEBUG on to get there.
    def builtin_webserver_pinned?
      Tina4::Env.is_truthy(ENV["TINA4_DEFAULT_WEBSERVER"])
    end

    # Is Puma loadable? Puma is NOT a Tina4 dependency (ADR-0067): it is used
    # only when the application installs it (under Bundler, when its Gemfile
    # lists it). Separate from start_puma_server so the caller can fall back to
    # the built-in server BEFORE any side effect (opening a browser) happens.
    def puma_available?
      require "puma"
      require "puma/configuration"
      require "puma/launcher"
      true
    rescue LoadError
      false
    end

    # Boot the production server (Puma) with Tina4's shutdown contract wired in.
    #
    # Feature 39's OUTCOMES are the framework's contract whichever server owns
    # the socket; the MECHANISM differs per server. Puma already stops
    # accepting and drains in-flight requests properly, so that is CONFIGURED,
    # not reimplemented (ADR-0047):
    #
    #   * Puma's force_shutdown_after gets the DRAIN (TINA4_SHUTDOWN_TIMEOUT
    #     minus the cleanup reserve), not the total: the hooks and the resource
    #     close run after Puma returns and need the reserve left over. Puma
    #     takes fractional seconds, so the drain is passed exactly.
    #   * raise_exception_on_sigterm false -> Puma's default is true, which
    #     re-raises SignalException after the graceful stop and terminates the
    #     process BY the signal. The contract is a clean exit 0.
    #
    # What Puma cannot know about is ours, and runs in the ensure inside the
    # reserve: the Tina4.on_shutdown hooks (newest first, database still open),
    # RFC 6455 1001 to live WebSocket peers, background tasks, and every
    # database connection. Tina4 installs no INT/TERM trap here: Puma owns them.
    def start_puma_server(app, host:, port:)
      # A bad TINA4_SHUTDOWN_TIMEOUT stops the boot before Puma binds.
      budget = Tina4::Shutdown.boot_budget!
      Tina4::Shutdown.setup(trap_signals: false)

      config = Puma::Configuration.new do |user_config|
        user_config.bind "tcp://#{host}:#{port}"
        user_config.app app
        user_config.threads 0, 16
        user_config.workers 0
        user_config.environment "production"
        user_config.log_requests false
        user_config.quiet
        user_config.force_shutdown_after budget.drain_seconds
        user_config.raise_exception_on_sigterm false
      end

      print_banner(host: host, port: port, server_name: "puma")
      seconds = ->(value) { Tina4::Shutdown.format_seconds(value) }
      Tina4::Log.info("Production server: puma (TINA4_SHUTDOWN_TIMEOUT=#{seconds.(budget.timeout_seconds)}s " \
                      "drain_seconds=#{seconds.(budget.drain_seconds)} " \
                      "reserve_seconds=#{seconds.(budget.reserve_seconds)})")
      begin
        Puma::Launcher.new(config).run
      ensure
        Tina4::Shutdown.complete_after_external_drain("puma")
      end
    end

    # DSL methods for route registration
    # GET is public by default (matching tina4_python behavior)
    # POST/PUT/PATCH/DELETE are secured by default by TWO gates: the auth: handler
    # (bearer auth unless auth: false) and the route's own auth_required flag.
    # auth: false drops only the handler; a write route is public only once
    # .no_auth also clears the flag:
    #   Tina4.post("/login", auth: false) { |request, response| ... }.no_auth
    # max_body_size: caps the route's request body in bytes, in place of
    # TINA4_MAX_UPLOAD_SIZE (ADR-0121); the same as chaining .max_body_size(n).
    def get(path, auth: nil, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = auth == false ? nil : auth
      Tina4::Router.add("GET", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                            max_body_size: max_body_size)
    end

    def post(path, auth: :default, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = resolve_auth(auth)
      Tina4::Router.add("POST", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                             max_body_size: max_body_size)
    end

    def put(path, auth: :default, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = resolve_auth(auth)
      Tina4::Router.add("PUT", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                            max_body_size: max_body_size)
    end

    def patch(path, auth: :default, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = resolve_auth(auth)
      Tina4::Router.add("PATCH", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                              max_body_size: max_body_size)
    end

    def delete(path, auth: :default, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = resolve_auth(auth)
      Tina4::Router.add("DELETE", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                               max_body_size: max_body_size)
    end

    # Registers one route per method and returns them as a Tina4::RouteSet, so a
    # chained modifier (.role, .secure, .no_auth, ...) reaches all five.
    def any(path, auth: false, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = resolve_auth(auth)
      # Checked once up front, so a bad value registers none of the five.
      Tina4::Route.valid_body_limit(max_body_size) unless max_body_size.equal?(Tina4::Route::NO_BODY_LIMIT)
      routes = %w[GET POST PUT PATCH DELETE].map do |method|
        Tina4::Router.add(method, path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                               max_body_size: max_body_size)
      end
      Tina4::RouteSet.new(routes)
    end

    def options(path, &block)
      Tina4::Router.add("OPTIONS", path, block)
    end

    # Explicit secure variants (always secured, regardless of HTTP method)
    def secure_get(path, auth: nil, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = auth || Tina4::Auth.default_secure_auth
      Tina4::Router.add("GET", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                            max_body_size: max_body_size)
    end

    def secure_post(path, auth: nil, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = auth || Tina4::Auth.default_secure_auth
      Tina4::Router.add("POST", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                             max_body_size: max_body_size)
    end

    def secure_put(path, auth: nil, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = auth || Tina4::Auth.default_secure_auth
      Tina4::Router.add("PUT", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                            max_body_size: max_body_size)
    end

    def secure_patch(path, auth: nil, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = auth || Tina4::Auth.default_secure_auth
      Tina4::Router.add("PATCH", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                              max_body_size: max_body_size)
    end

    def secure_delete(path, auth: nil, swagger_meta: {}, max_body_size: Tina4::Route::NO_BODY_LIMIT, &block)
      auth_handler = auth || Tina4::Auth.default_secure_auth
      Tina4::Router.add("DELETE", path, block, auth_handler: auth_handler, swagger_meta: swagger_meta,
                                               max_body_size: max_body_size)
    end

    # Route groups
    def group(prefix, auth: nil, &block)
      Tina4::Router.group(prefix, auth_handler: auth, &block)
    end

    # WebSocket route registration. PUBLIC by default (mirrors GET). Pass
    # secure: true OR chain .secure on the returned route to require a valid JWT
    # on the upgrade.
    def websocket(path, secure: false, &block)
      Tina4::Router.websocket(path, secure: secure, &block)
    end

    # Register a SECURED WebSocket route — declarative sibling of
    # Tina4.websocket(...).secure, mirroring secure_get/secure_post.
    def secure_websocket(path, &block)
      Tina4::Router.secure_websocket(path, &block)
    end

    # Middleware hooks
    def before(pattern = nil, &block)
      Tina4::Middleware.before(pattern, &block)
    end

    def after(pattern = nil, &block)
      Tina4::Middleware.after(pattern, &block)
    end

    # Template globals
    def template_global(key, value)
      Tina4::Template.add_global(key, value)
    end

    # Inline test DSL
    def describe(name, &block)
      Tina4::Testing.describe(name, &block)
    end

    # Translation shortcut
    def t(key, **options)
      Tina4::Localization.t(key, **options)
    end

    # Service runner DSL
    def service(name, options = {}, &block)
      Tina4::ServiceRunner.register(name, nil, options, &block)
    end

    # Register a periodic background task.
    # Mirrors Python's tina4_python.core.server.background(fn, interval) and
    # PHP's $app->background($callback, $interval).
    #
    #   Tina4.background(interval: 5.0) { drain_queue }
    #   Tina4.background(method(:health_check), interval: 30.0)
    def background(callback = nil, interval: 1.0, &block)
      Tina4::Background.register(callback, interval: interval, &block)
    end

    # Run the block (or callable) when this process shuts down gracefully
    # (ADR-0047). Hooks run once, newest first, before Tina4 closes its own
    # resources, so the database is still open; one that raises is logged and
    # the next still runs. Returns a handle whose #remove takes the
    # registration back; registering once shutdown has begun raises.
    #
    #   handle = Tina4.on_shutdown { flush_metrics }
    #   handle.remove
    def on_shutdown(callable = nil, &block)
      Tina4::Shutdown.on_shutdown(callable, &block)
    end

    # True once this process has begun its graceful shutdown.
    def shutting_down?
      Tina4::Shutdown.shutting_down?
    end

    # DI container shortcuts
    def register(name, instance = nil, &block)
      Tina4::Container.register(name, instance, &block)
    end

    def singleton(name, &block)
      Tina4::Container.singleton(name, &block)
    end

    def resolve(name)
      Tina4::Container.get(name)
    end

    # Apply pending DB migrations on startup — NON-BREAKING. Public so it can be
    # called explicitly (and unit-tested) as `Tina4.auto_migrate_on_startup!`.
    #
    # When a migrations/ folder exists (with at least one .sql file) and
    # TINA4_AUTO_MIGRATE is not disabled, pending migrations are applied during
    # boot so the schema is current with no manual `tina4ruby migrate` step. A
    # failure here is logged LOUD and the service STILL starts — a bad migration
    # must never take the backend down. (The explicit `tina4ruby migrate` CLI
    # stays fail-fast so CI still gets a non-zero exit.)
    #
    # Disable with TINA4_AUTO_MIGRATE=false (also 0/no/off) — e.g. multi-instance
    # production that migrates as a separate deploy step (concurrent first-apply
    # can race).
    def auto_migrate_on_startup!(root_dir = Dir.pwd)
      # Gate 1: a migrations folder with at least one .sql file must exist.
      migrations_dir = resolve_startup_migrations_dir(root_dir)
      return unless migrations_dir

      # Gate 2: TINA4_AUTO_MIGRATE not disabled (default "true"; false/0/no/off off).
      unless Tina4::Env.is_truthy(ENV.fetch("TINA4_AUTO_MIGRATE", "true"))
        Tina4::Log.debug("TINA4_AUTO_MIGRATE is off — skipping startup migrations")
        return
      end

      # Gate 3: a database must be resolvable.
      db = Tina4.database
      unless db
        # Only an unset TINA4_DATABASE_URL is "no database configured". A set
        # one that Database.new could not open must say so, or the operator
        # chases a missing setting that is in fact present.
        configured_url = ENV["TINA4_DATABASE_URL"].to_s.strip
        if configured_url.empty?
          Tina4::Log.debug("Startup migrations skipped (no database configured)")
        else
          cause = @database_setup_error ? ": #{@database_setup_error}" : ""
          Tina4::Log.debug("Startup migrations skipped (database configured but could not connect to " \
                           "#{Tina4::DatabaseUrl.without_credentials(configured_url)})#{cause}")
        end
        return
      end

      begin
        migration = Tina4::Migration.new(db, migrations_dir: migrations_dir)
        results = migration.run
        applied = Array(results).count { |r| r[:status] == "success" }
        Tina4::Log.info("Applied #{applied} pending migration(s) on startup") if applied.positive?
        # A migration that records as "failed" surfaces in `run`'s results but
        # does NOT raise from the runner; treat a recorded failure as loud-log too.
        if Array(results).any? { |r| r[:status] == "failed" }
          Tina4::Log.error(
            "Startup auto-migration failed — the service is starting anyway. " \
            "Run `tina4ruby migrate` to retry."
          )
        end
      rescue => e
        # NON-BREAKING: never re-raise out of the startup hook.
        Tina4::Log.error(
          "Startup auto-migration failed: #{e.message} — the service is starting " \
          "anyway. Run `tina4ruby migrate` to retry."
        )
      end
    end

    private

    # Resolve the migrations directory for startup auto-migration, returning it
    # only when it exists AND contains at least one .sql file. Prefers
    # src/migrations, falls back to migrations/ (mirrors Migration#resolve_migrations_dir).
    def resolve_startup_migrations_dir(root_dir)
      %w[src/migrations migrations].each do |rel|
        dir = File.join(root_dir, rel)
        next unless Dir.exist?(dir)
        return dir unless Dir.glob(File.join(dir, "*.sql")).empty?
      end
      nil
    end

    # Resolve auth option for route registration
    # :default => use bearer auth (default for POST/PUT/PATCH/DELETE)
    # false    => no auth handler (the route's auth_required stays: chain .no_auth)
    # nil      => no auth
    # Proc/Lambda => custom auth handler
    def resolve_auth(auth)
      case auth
      when :default
        Tina4::Auth.default_secure_auth
      when false, nil
        nil
      else
        auth  # Custom auth handler (proc/lambda)
      end
    end

    def autowire_i18n_template_global
      # Only register if translations were actually loaded
      return if Tina4::Localization.translations.empty?

      # Don't overwrite a user-registered t() global
      return if Tina4::Template.globals.key?("t") || Tina4::Frond.class_globals.key?("t")

      # Templates call t("key") or t("key", {"name" => n}): Frond passes the
      # params map positionally, so the global takes it as a positional hash.
      Tina4::Template.add_global("t", lambda { |key, params = nil, locale: nil, **interpolations|
        Tina4::Localization.t(key, locale: locale, **(params || {}), **interpolations)
      })
      Tina4::Log.debug("Auto-wired i18n t() as template global")
    end

    def setup_database
      db_url = ENV["TINA4_DATABASE_URL"]
      @database_setup_error = nil
      if db_url && !db_url.empty?
        safe_url = Tina4::DatabaseUrl.without_credentials(db_url)
        begin
          database = bind_database(Tina4::Database.new(db_url))
          # A pool opens its first connection at construction exactly as the
          # single connection does (ADR-0074), so both report the same way.
          if !database.connected
            # Database.new logs-and-degrades on a failed connect instead of
            # raising, so only claim a connection the database itself reports.
            Tina4::Log.warning("Database not connected: #{safe_url}")
          end
          # A successful single connection was already logged, with this URL, by
          # Database#connect - one "Database connected" line, not two.
        rescue => e
          # GHSA-h2mr-m3v3-cq8c: this logged e.message RAW. Whatever raised here
          # (a driver, the sqlite path resolver) can quote the URL or a part of
          # it, so the logged line is the scrubbed one too.
          @database_setup_error = Tina4::DatabaseUrl.scrub_message(e.message, db_url, safe_url)
                                                    .gsub(%r{://[^/\s@]*@}, "://")
          Tina4::Log.error("Database connection failed: #{@database_setup_error}")
        end
      end
    end

    # Whether the BOOT discovery pass stops on the first file that fails to
    # load (ADR-0112): strict outside debug, lenient in debug, and
    # TINA4_STRICT_DISCOVER set to any value overrides that either way.
    def strict_discover?
      raw = ENV.fetch("TINA4_STRICT_DISCOVER", "").strip
      return Tina4::Env.is_truthy(raw) unless raw.empty?

      !Tina4::ErrorOverlay.is_debug_mode
    end

    # Load every route/API/ORM file. A file that fails to load - any error
    # Ruby raises while loading it, a SyntaxError or LoadError included - is
    # logged and marked (Router.record_broken_route_import), and discovery
    # moves on. With strict: true (the boot pass outside debug, ADR-0112) it raises
    # Tina4::DiscoveryError instead, naming the file, with the original error
    # as its cause.
    def auto_discover(root_dir, strict: false)
      # src/ prefixed directories take priority over root-level ones
      discover_dirs = %w[src/routes routes src/api api src/orm orm]
      discover_dirs.each do |dir|
        full_dir = File.join(root_dir, dir)
        next unless Dir.exist?(full_dir)

        Dir.glob(File.join(full_dir, "**/*.rb")).sort.each do |file|
          begin
            load file
            Tina4::Log.debug("Auto-loaded: #{file}")
          rescue ScriptError, StandardError => e
            Tina4::Log.error("Failed to load #{file}: #{e.message}")
            Tina4::Router.record_broken_route_import(file, e)
            raise Tina4::DiscoveryError.new(file, e) if strict
          end
        end
      end
    end
  end
end
