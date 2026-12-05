# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require "digest"
require "ipaddr"
require "tmpdir"
require "net/http"
require "uri"
require "fileutils"
require "shellwords"
require "rbconfig" # RbConfig.ruby for scaffold_run's Open3.capture3 call to exe/tina4ruby
require "open3"    # scaffold_run shells to exe/tina4ruby generate <kind> <name>
require_relative "metrics"
require_relative "parse_json"
require_relative "secret_file"
require_relative "executable_path" # Tina4::ExecutablePath.find - is bundler on PATH

module Tina4
  # Thread-safe in-memory message log for dev dashboard
  class MessageLog
    Entry = Struct.new(:timestamp, :category, :level, :message, keyword_init: true)

    def initialize
      @entries = []
      @mutex = Mutex.new
    end

    def log(category, level, message)
      @mutex.synchronize do
        @entries << Entry.new(
          timestamp: Time.now.utc.iso8601(3),
          category: category.to_s,
          level: level.to_s.upcase,
          message: message.to_s
        )
        # Keep last 500 entries
        @entries.shift if @entries.size > 500
      end
    end

    def get(category: nil)
      @mutex.synchronize do
        list = category ? @entries.select { |e| e.category == category.to_s } : @entries.dup
        list.reverse.map { |e| { timestamp: e.timestamp, category: e.category, level: e.level, message: e.message } }
      end
    end

    def clear(category: nil)
      @mutex.synchronize do
        if category
          @entries.reject! { |e| e.category == category.to_s }
        else
          @entries.clear
        end
      end
    end

    def count
      @mutex.synchronize do
        counts = Hash.new(0)
        @entries.each { |e| counts[e.category] += 1 }
        counts["total"] = @entries.size
        counts
      end
    end
  end

  # Thread-safe request capture for dev dashboard
  class RequestInspector
    CapturedRequest = Struct.new(:timestamp, :method, :path, :status, :duration, keyword_init: true)

    def initialize
      @requests = []
      @mutex = Mutex.new
    end

    def capture(method:, path:, status:, duration:)
      @mutex.synchronize do
        @requests << CapturedRequest.new(
          timestamp: Time.now.utc.iso8601(3),
          method: method.to_s,
          path: path.to_s,
          status: status.to_i,
          duration: duration.to_f.round(3)
        )
        # Keep last 200 entries
        @requests.shift if @requests.size > 200
      end
    end

    def get(limit: 50)
      @mutex.synchronize do
        @requests.last([limit, @requests.size].min).reverse.map do |r|
          { timestamp: r.timestamp, method: r.method, path: r.path, status: r.status, duration_ms: r.duration }
        end
      end
    end

    def stats
      @mutex.synchronize do
        return { total: 0, avg_ms: 0.0, errors: 0, slowest_ms: 0.0 } if @requests.empty?

        durations = @requests.map(&:duration)
        error_count = @requests.count { |r| r.status >= 400 }

        {
          total: @requests.size,
          avg_ms: (durations.sum / durations.size).round(2),
          errors: error_count,
          slowest_ms: durations.max.round(2)
        }
      end
    end

    def clear
      @mutex.synchronize { @requests.clear }
    end
  end

  # Thread-safe, file-persisted error tracker for the dev dashboard Error Tracker panel.
  #
  # Errors are stored in a JSON file in the system temp directory keyed by
  # project path, so they survive across requests and server restarts.
  # Duplicate errors (same type + message + file + line) are de-duplicated —
  # the count increments and the entry is re-opened if it was resolved.
  class ErrorTracker
    MAX_ERRORS = 200
    private_constant :MAX_ERRORS

    def initialize
      @mutex  = Mutex.new
      @errors = nil  # lazy-loaded
      @registered = false
      @store_path = File.join(
        Dir.tmpdir,
        "tina4_dev_errors_#{Digest::MD5.hexdigest(Dir.pwd)}.json"
      )
    end

    # Capture a Ruby error / exception into the tracker.
    # @param error_type [String]  e.g. "RuntimeError" or "NoMethodError"
    # @param message    [String]  exception message
    # @param traceback  [String]  formatted backtrace (optional)
    # @param file       [String]  source file (optional)
    # @param line       [Integer] source line (optional)
    def capture(error_type:, message:, traceback: "", file: "", line: 0)
      @mutex.synchronize do
        load_unlocked
        fingerprint = Digest::MD5.hexdigest("#{error_type}|#{message}|#{file}|#{line}")
        now = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")

        if @errors.key?(fingerprint)
          @errors[fingerprint][:count]    += 1
          @errors[fingerprint][:last_seen] = now
          @errors[fingerprint][:resolved]  = false  # re-open resolved duplicates
        else
          @errors[fingerprint] = {
            id:          fingerprint,
            error_type:  error_type,
            message:     message,
            traceback:   traceback,
            file:        file,
            line:        line,
            first_seen:  now,
            last_seen:   now,
            count:       1,
            resolved:    false
          }
        end
        save_unlocked
      end
    end

    # Capture a Ruby exception object directly.
    def capture_exception(exc)
      capture(
        error_type: exc.class.name,
        message:    exc.message,
        traceback:  (exc.backtrace || []).first(20).join("\n"),
        file:       (exc.backtrace_locations&.first&.path || ""),
        line:       (exc.backtrace_locations&.first&.lineno || 0)
      )
    end

    # Return all errors (newest first).
    # @param include_resolved [Boolean]
    def get(include_resolved: true)
      @mutex.synchronize do
        load_unlocked
        entries = @errors.values
        entries = entries.reject { |e| e[:resolved] } unless include_resolved
        entries.sort_by { |e| e[:last_seen] }.reverse
      end
    end

    # Count of unresolved errors.
    def unresolved_count
      @mutex.synchronize do
        load_unlocked
        @errors.count { |_, e| !e[:resolved] }
      end
    end

    # Health summary (matches Python BrokenTracker interface).
    def health
      @mutex.synchronize do
        load_unlocked
        total    = @errors.size
        resolved = @errors.count { |_, e| e[:resolved] }
        unresolved = total - resolved
        { total: total, unresolved: unresolved, resolved: resolved, healthy: unresolved.zero? }
      end
    end

    # Mark a single error as resolved.
    def resolve(id)
      @mutex.synchronize do
        load_unlocked
        return false unless @errors.key?(id)

        @errors[id][:resolved] = true
        save_unlocked
        true
      end
    end

    # Remove all resolved errors.
    def clear_resolved
      @mutex.synchronize do
        load_unlocked
        @errors.reject! { |_, e| e[:resolved] }
        save_unlocked
      end
    end

    # Remove ALL errors.
    def clear_all
      @mutex.synchronize do
        @errors = {}
        save_unlocked
      end
    end

    # Register Ruby error handlers to feed the tracker.
    # Installs an at_exit hook that captures unhandled exceptions.
    # Safe to call multiple times — only registers once.
    def register
      return if @registered

      @registered = true
      tracker = self
      at_exit do
        if (exc = $!) && !exc.is_a?(SystemExit)
          tracker.capture_exception(exc)
        end
      end
    end

    # Reset (for testing).
    def reset!
      @mutex.synchronize do
        @errors = {}
        @registered = false
        File.delete(@store_path) if File.exist?(@store_path)
      end
    end

    private

    def load_unlocked
      return if @errors

      if File.exist?(@store_path)
        raw = File.read(@store_path) rescue nil
        data = raw ? (JSON.parse(raw, symbolize_names: true) rescue nil) : nil
        if data.is_a?(Array)
          # Re-key by id
          @errors = {}
          data.each { |e| @errors[e[:id]] = e if e[:id] }
        else
          @errors = {}
        end
      else
        @errors = {}
      end
    end

    def save_unlocked
      # Trim to max, keeping newest last_seen
      if @errors.size > MAX_ERRORS
        sorted = @errors.values.sort_by { |e| e[:last_seen] }.last(MAX_ERRORS)
        @errors = {}
        sorted.each { |e| @errors[e[:id]] = e }
      end

      File.write(@store_path, JSON.generate(@errors.values))
    rescue StandardError
      # Best-effort persistence — never raise in a tracker
    end
  end

  # Developer dashboard module - only active in debug mode
  module DevAdmin
    class << self
      def message_log
        @message_log ||= MessageLog.new
      end

      def request_inspector
        @request_inspector ||= RequestInspector.new
      end

      def mailbox
        @mailbox ||= DevMailbox.new
      end

      def error_tracker
        @error_tracker ||= ErrorTracker.new
      end

      # Drop the lazily-memoized dev singletons so the next access rebuilds
      # them from the CURRENT environment. The mailbox in particular resolves
      # its directory from `TINA4_MAILBOX_DIR`/`data/mailbox` at construction
      # time, so a singleton built under one env must not leak into a later
      # caller (or test) running under a different env. Safe to call anytime —
      # it only nils the caches.
      def reset_singletons!
        @message_log = nil
        @request_inspector = nil
        @mailbox = nil
        @error_tracker = nil
      end

      def enabled?
        Tina4::Env.is_truthy(ENV["TINA4_DEBUG"])
      end

      # Write `.tina4/mcp.json` so MCP-aware tools (Claude Code, Cursor) can
      # auto-discover this project's live docs server. Idempotent — no-op if
      # the file already matches the desired contents. Also appends `.tina4/`
      # to the project's `.gitignore` if a git repo is present.
      def auto_discover_mcp!(project_root: Dir.pwd)
        return if @_mcp_auto_discovered
        @_mcp_auto_discovered = true
        return unless enabled?

        port = ENV["TINA4_PORT"] || ENV["PORT"] || "7147"
        url  = "http://localhost:#{port}/__dev/mcp"
        target_dir = File.join(project_root, ".tina4")
        target = File.join(target_dir, "mcp.json")
        payload = {
          "mcpServers" => {
            "tina4-live-docs" => {
              "type" => "http",
              "url" => url,
              "description" => "Live API docs for this Tina4 project (framework + user code)",
            },
          },
        }
        begin
          FileUtils.mkdir_p(target_dir)
          existing = if File.file?(target)
                       (JSON.parse(File.read(target)) rescue {})
                     else
                       {}
                     end
          if existing != payload
            File.write(target, JSON.pretty_generate(payload))
          end

          gitignore = File.join(project_root, ".gitignore")
          if File.directory?(File.join(project_root, ".git"))
            current = File.file?(gitignore) ? File.read(gitignore) : ""
            unless current.lines.map(&:strip).include?(".tina4/") || current.lines.map(&:strip).include?(".tina4")
              prefix = (!current.empty? && !current.end_with?("\n")) ? "\n" : ""
              File.write(gitignore, "#{current}#{prefix}.tina4/\n")
            end
          end
        rescue StandardError => e
          Tina4::Log.warning("auto_discover_mcp! failed: #{e.message}") if defined?(Tina4::Log)
        end
      end

      # Handle a /__dev request; returns [status, headers, body] or nil if not a dev path
      def handle_request(env)
        return nil unless enabled?
        auto_discover_mcp!

        path = env["PATH_INFO"] || "/"
        method = env["REQUEST_METHOD"]

        # ADR-0082: ONE gate for every /__dev request, reads and writes alike -
        # Host allow-list (DNS rebinding), same-origin, loopback peer.
        # DEVADMIN-DEC-01/02 (feature 127): fail-closed same-origin + loopback
        # gate on every /__dev request, before ANY handler runs. Closes drive-by
        # CSRF (a page the developer also has open POSTing to /file/save then
        # /reload) and a network-exposed debug box. GET/HEAD/OPTIONS skip it;
        # the MCP surface keeps its own richer 404 gate (with_mcp_gate), so the
        # loopback arm skips the mcp prefixes. Mirrors Python's
        # dev_admin._dev_mutation_denial wired into _handle_dev_admin.
        denial = dev_mutation_denial(env)
        return denial if denial

        # Exact [method, path] dispatch, split by concern. Every route is an
        # exact pair (no overlaps), so the groups form a partition: the first
        # group that matches answers, and a group returns nil when it holds no
        # matching route. Behaviour is identical to the former single 138-branch
        # case — the only handler that legitimately returns nil is an MCP route
        # with the capability disabled (with_mcp_gate), for which the original
        # case also fell through to nil (RackApp then 404s it).
        dispatch_dashboard(method, path, env) ||
          dispatch_inspectors(method, path, env) ||
          dispatch_mailbox(method, path, env) ||
          dispatch_queue(method, path, env) ||
          dispatch_data(method, path, env) ||
          dispatch_config(method, path, env) ||
          dispatch_files(method, path, env) ||
          dispatch_mcp(method, path, env)
      end


      private

      # ── /__dev request dispatch (split from a single 138-CC case) ──────
      # Each dispatch_* owns one concern's exact [method, path] routes and
      # returns a Rack triple, or nil when it holds no matching route. Branch
      # bodies are the former case's, moved verbatim.

      # Dashboard shell, injected-toolbar assets, the reload trigger and the
      # core status / routes / system panels.
      def dispatch_dashboard(method, path, env)
        case [method, path]
        when ["GET", "/__dev"], ["GET", "/__dev/"]
          serve_dashboard
        when ["GET", "/__dev/js/tina4-dev-admin.min.js"]
          serve_dev_js
        when ["GET", "/__dev/split"], ["GET", "/__dev/split/"]
          serve_split
        when ["GET", "/__dev/toolbar.css"]
          # tina4stack #115: the injected toolbar's stylesheet, served as an
          # external asset so the toolbar carries no inline style= and renders
          # under the default default-src 'self' CSP. Parity with PHP/Python/Node.
          [200, { "content-type" => "text/css; charset=utf-8" }, [Tina4::RackApp.toolbar_css]]
        when ["GET", "/__dev/toolbar.js"]
          # tina4stack #115: the injected toolbar's script (version modal, dash
          # overlay, WebSocket-primary reloader), served as an external asset so
          # the toolbar carries no inline <script>/onclick and stays CSP-clean.
          [200, { "content-type" => "application/javascript; charset=utf-8" }, [Tina4::RackApp.toolbar_js]]
        when ["GET", "/__dev/api/mtime"]
          json_response({ mtime: @reload_mtime || 0, file: @reload_file || "" })
        when ["POST", "/__dev/api/reload"]
          handle_reload(env)
        when ["GET", "/__dev/api/status"]
          json_response(status_payload)
        when ["GET", "/__dev/api/routes"]
          json_response(routes_payload)
        when ["GET", "/__dev/api/system"]
          json_response(system_payload)
        when ["GET", "/__dev/api/version-check"]
          json_response(version_check_payload)
        when ["GET", "/__dev/api/git/status"]
          json_response(git_status_payload)
        end
      end

      # Observability panels: message log, request inspector and live
      # WebSocket connections. (Mailbox + error tracker live in dispatch_mailbox.)
      def dispatch_inspectors(method, path, env)
        case [method, path]
        when ["GET", "/__dev/api/messages"]
          category = query_param(env, "category")
          messages = message_log.get(category: category)
          counts = message_log.count
          json_response({ messages: messages, counts: counts })
        when ["POST", "/__dev/api/messages/clear"]
          body = read_json_body(env)
          category = body["category"] if body
          message_log.clear(category: category)
          json_response({ cleared: true })
        when ["GET", "/__dev/api/messages/search"]
          keyword = query_param(env, "q") || query_param(env, "keyword") || ""
          all_messages = message_log.get
          filtered = keyword.empty? ? all_messages : all_messages.select { |m| m[:message].to_s.downcase.include?(keyword.downcase) }
          json_response({ messages: filtered, count: filtered.size, keyword: keyword })
        when ["GET", "/__dev/api/requests"]
          limit = (query_param(env, "limit") || 50).to_i
          json_response({ requests: request_inspector.get(limit: limit), stats: request_inspector.stats })
        when ["POST", "/__dev/api/requests/clear"]
          request_inspector.clear
          json_response({ cleared: true })
        when ["GET", "/__dev/api/websockets"]
          json_response(websockets_payload)
        when ["POST", "/__dev/api/websockets/disconnect"]
          body = read_json_body(env) || {}
          json_response(websockets_disconnect(body))
        end
      end

      # Dev mailbox (email capture) and the error tracker panel.
      def dispatch_mailbox(method, path, env)
        case [method, path]
        when ["GET", "/__dev/api/mailbox"]
          messages = mailbox.inbox
          json_response({ messages: messages, count: messages.size, unread: mailbox.unread_count })
        when ["GET", "/__dev/api/mailbox/read"]
          message_id = query_param(env, "id")
          message = mailbox.read(message_id)
          if message
            json_response(message)
          else
            body = JSON.generate({ error: "Message not found", id: message_id })
            [404, { "content-type" => "application/json; charset=utf-8" }, [body]]
          end
        when ["POST", "/__dev/api/mailbox/seed"]
          body = read_json_body(env)
          count = ((body && body["count"]) || 5).to_i
          mailbox.seed(count: count)
          json_response({ seeded: count })
        when ["POST", "/__dev/api/mailbox/clear"]
          mailbox.clear
          json_response({ cleared: true })
        when ["GET", "/__dev/api/broken"]
          errors   = error_tracker.get(include_resolved: true)
          h        = error_tracker.health
          json_response({ errors: errors, count: errors.size, health: h })
        when ["POST", "/__dev/api/broken/resolve"]
          body = read_json_body(env)
          id   = body && body["id"]
          resolved = id ? error_tracker.resolve(id) : false
          json_response({ resolved: resolved, id: id })
        when ["POST", "/__dev/api/broken/clear"]
          # "Clear All" button — flush every tracked error, not only the
          # ones individually marked resolved. Matches PHP/Python.
          error_tracker.clear_all
          json_response({ cleared: true })
        end
      end

      # Queue panel: topic list, dead letters, per-topic overview and the
      # retry / purge / replay mutations.
      def dispatch_queue(method, path, env)
        case [method, path]
        when ["GET", "/__dev/api/queue/topics"]
          json_response({ topics: queue_topics })
        when ["GET", "/__dev/api/queue/dead-letters"]
          topic = query_param(env, "topic") || "default"
          jobs = begin
            queue_dead_letters(topic)
          rescue StandardError
            []
          end
          json_response({ jobs: jobs, count: jobs.size, topic: topic })
        when ["GET", "/__dev/api/queue"]
          queue_overview(env)
        when ["POST", "/__dev/api/queue/retry"]
          body = read_json_body(env) || {}
          json_response(queue_retry(body))
        when ["POST", "/__dev/api/queue/purge"]
          body = read_json_body(env) || {}
          json_response(queue_purge(body))
        when ["POST", "/__dev/api/queue/replay"]
          body = read_json_body(env) || {}
          json_response(queue_replay(body))
        end
      end

      # Data + tooling: table browser, seeding, the run-chips (migrate / test /
      # seed), the SQL console, table list, the gallery and the metrics panels.
      def dispatch_data(method, path, env)
        case [method, path]
        when ["GET", "/__dev/api/table"]
          table_name = query_param(env, "name")
          payload = table_detail_payload(table_name)
          json_response(payload.except(:status), payload[:status] || 200)
        when ["POST", "/__dev/api/seed"]
          handle_seed(env)
        when ["POST", "/__dev/api/tool"]
          body = read_json_body(env)
          tool = (body && body["tool"]) || ""
          json_response(run_tool(tool))
        # Dedicated run-chip routes (parity with the SPA's migrate/test/seed
        # chips + Python's dev-admin tools). Not MCP-gated — same as the
        # sibling /tool, /seed and /query operational routes, which are only
        # reachable at all under TINA4_DEBUG (DevAdmin.enabled?).
        when ["POST", "/__dev/api/migrate"]
          json_response(run_migrations_payload)
        when ["POST", "/__dev/api/test"]
          json_response(run_tests_payload)
        when ["POST", "/__dev/api/seed/run"]
          json_response(run_seeds_payload)
        when ["POST", "/__dev/api/query"]
          body = read_json_body(env)
          sql = (body && (body["query"] || body["sql"])) || ""
          json_response(run_query(sql))
        when ["GET", "/__dev/api/tables"]
          json_response(tables_payload)
        when ["GET", "/__dev/api/gallery"]
          json_response(gallery_list)
        when ["POST", "/__dev/api/gallery/deploy"]
          body = read_json_body(env)
          name = (body && body["name"]) || ""
          json_response(gallery_deploy(name))
        when ["GET", "/__dev/api/metrics/full"]
          metrics_full_response
        when ["GET", "/__dev/api/metrics/file"]
          metrics_file_response(env)
        end
      end

      # Grounding token panel and the database-connection editor.
      def dispatch_config(method, path, env)
        case [method, path]
        # Grounding panel — configure the tina4-coder MCP token used for
        # live-docs grounding. Self-contained (.env read/write); no proxy.
        when ["GET", "/__dev/api/grounding/status"]
          json_response(grounding_status_payload)
        when ["POST", "/__dev/api/grounding/token"]
          body = read_json_body(env) || {}
          json_response(grounding_token_save(body))
        when ["GET", "/__dev/api/connections"]
          handle_connections_get
        when ["POST", "/__dev/api/connections/test"]
          body = read_json_body(env)
          handle_connections_test(body)
        when ["POST", "/__dev/api/connections/save"]
          body = read_json_body(env)
          handle_connections_save(body)
        end
      end

      # File browser + editor (read / raw / save / rename / delete) and the
      # dependency search / install surface.
      def dispatch_files(method, path, env)
        case [method, path]
        when ["GET", "/__dev/api/files"]
          json_response(files_list(env))
        when ["GET", "/__dev/api/file"]
          rel = query_param(env, "path")
          # DEVADMIN-DEC-03: a secret path refuses with 403 (parity with Python);
          # file_read_payload also guards so the body never carries the content.
          # ADR-0082: judged on the RESOLVED path too; a path outside the
          # project is refused 403 like Python.
          payload = file_read_payload(rel)
          refused = secret_path?(rel) || resolved_secret?(rel) || payload[:error].to_s.include?("escapes project")
          json_response(payload, refused ? 403 : 200)
        when ["GET", "/__dev/api/file/raw"]
          file_raw_response(query_param(env, "path"))
        when ["POST", "/__dev/api/file/save"]
          body = read_json_body(env) || {}
          file_op_response(file_save(body))
        when ["POST", "/__dev/api/file/rename"]
          body = read_json_body(env) || {}
          file_op_response(file_rename(body))
        when ["POST", "/__dev/api/file/delete"]
          body = read_json_body(env) || {}
          file_op_response(file_delete(body))
        when ["GET", "/__dev/api/deps/search"]
          json_response(deps_search(query_param(env, "q") || query_param(env, "query") || ""))
        when ["POST", "/__dev/api/deps/install"]
          body = read_json_body(env) || {}
          json_response(deps_install(body))
        end
      end

      # The MCP surfaces (REST shim + JSON-RPC + SSE), scaffolding, and the
      # live-docs (Live API RAG) + GraphQL-schema endpoints.
      def dispatch_mcp(method, path, env)
        case [method, path]
        # All four MCP surfaces (REST shim + JSON-RPC + SSE) go through
        # with_mcp_gate: capability (Tina4.mcp_enabled?) decides whether MCP
        # runs at all (off → route behaves as unmounted, nil → RackApp 404,
        # no info leak); per-request authorisation on the RAW socket peer +
        # token decides whether THIS caller may use it (loopback always,
        # remote only with TINA4_MCP_REMOTE + a valid TINA4_MCP_TOKEN — denied
        # → 404 mcp_forbidden). The dev tools expose powerful ops (DB query,
        # file read/WRITE, route listing). Mirrors the Python master gate.
        when ["GET", "/__dev/api/mcp/tools"]
          with_mcp_gate(env) { json_response(mcp_tools_list) }
        when ["POST", "/__dev/api/mcp/call"]
          with_mcp_gate(env) do
            body = read_json_body(env) || {}
            json_response(mcp_tool_call(body))
          end
        when ["POST", "/__dev/mcp"]
          with_mcp_gate(env) { mcp_streamable(env) }
        when ["DELETE", "/__dev/mcp"]
          with_mcp_gate(env) { mcp_delete(env) }
        when ["GET", "/__dev/mcp"]
          with_mcp_gate(env) { mcp_get_405 }
        when ["POST", "/__dev/mcp/message"]
          with_mcp_gate(env) { mcp_legacy_message(env) }
        when ["GET", "/__dev/mcp/sse"]
          with_mcp_gate(env) { mcp_sse_handshake }
        when ["GET", "/__dev/api/scaffold"]
          json_response(scaffold_templates)
        when ["POST", "/__dev/api/scaffold/run"]
          body = read_json_body(env) || {}
          json_response(scaffold_run(body))
        when ["GET", "/__dev/api/docs/search"]
          json_response(docs_search_payload(env))
        when ["GET", "/__dev/api/docs/class"]
          json_response(docs_class_payload(query_param(env, "name")))
        when ["GET", "/__dev/api/docs/method"]
          json_response(docs_method_payload(query_param(env, "class"), query_param(env, "name")))
        when ["GET", "/__dev/api/docs/index"]
          json_response(docs_index_payload(query_param(env, "source")))
        when ["GET", "/__dev/api/docs/.well-known.json"]
          json_response(docs_well_known_payload)
        when ["GET", "/__dev/api/graphql/schema"]
          graphql_schema_response
        end
      end

      # POST /__dev/api/reload — external reload trigger. Bumps the mtime
      # counter, re-discovers routes, keeps the live docs index fresh, and
      # broadcasts a WebSocket reload to connected browsers.
      def handle_reload(env)
        body = read_json_body(env) || {}
        @reload_mtime = Time.now.to_i
        @reload_file = body["file"] || ""
        reload_type = body["type"] || "reload"
        Tina4::Log.info("External reload trigger: #{reload_type}#{@reload_file.empty? ? '' : " (#{@reload_file})"}")
        # Re-discover so files dropped into src/routes/ register without
        # a server restart. Idempotent — already-loaded files are skipped,
        # changed files are re-loaded (mtime-tracked).
        begin
          Tina4::Router.rescan_routes!
        rescue StandardError => e
          Tina4::Log.error("Re-discover on reload failed: #{e.message}")
        end
        # Keep the code Context index LIVE on the same reload trigger: reindex
        # just the changed file (UPSERT) so the dev-MCP code_search reflects
        # the edit immediately. Only touches an already-built index
        # (existing_context never creates one); guarded so a context failure
        # never breaks the reload.
        begin
          unless @reload_file.to_s.empty?
            ctx = Tina4::Context.existing_context
            ctx&.reindex_file(@reload_file)
          end
        rescue StandardError => e
          Tina4::Log.error("Context reindex on reload failed: #{e.message}")
        end
        # WebSocket-primary reload: push an instant message to every browser
        # connected on /__dev_reload. The toolbar client (and the dev-admin
        # dashboard) act on this immediately — the mtime poll above is only a
        # fallback for when the socket is down. CSS changes swap stylesheets;
        # everything else triggers a full page reload. We normalise the wire
        # `type` to "css"/"reload" (the clients only react to css/reload/change)
        # but still echo the caller's original type in the HTTP response.
        # Wrapped so a broadcast failure — or zero connected clients — never
        # 500s the reload endpoint.
        begin
          ws_type = reload_type == "css" ? "css" : "reload"
          Tina4::DevReload.broadcast(
            JSON.generate({ type: ws_type, file: @reload_file, mtime: @reload_mtime })
          )
        rescue StandardError => e
          Tina4::Log.error("Dev-reload WebSocket broadcast failed: #{e.message}")
        end
        json_response({ ok: true, type: reload_type })
      end

      # GET /__dev/api/queue — per-topic stats + job list. Queue#size is
      # keyword-only; the rescue swallows a backend error into empty stats.
      def queue_overview(env)
        topic = query_param(env, "topic") || "default"
        stats = { pending: 0, completed: 0, failed: 0, reserved: 0 }
        jobs = []
        begin
          if defined?(Tina4::Queue)
            queue = Tina4::Queue.new(backend: :file, topic: topic)
            # Queue#size is keyword-only (def size(status:)). Calling it
            # positionally raises ArgumentError, which the rescue below
            # swallows — silently zeroing every stat. Use keyword form.
            stats = {
              pending: queue.size(status: "pending"),
              completed: queue.size(status: "completed"),
              failed: queue.size(status: "failed"),
              reserved: queue.size(status: "reserved"),
            }
            jobs = queue_jobs(topic, query_param(env, "status"))
          end
        rescue StandardError
          # fall through to empty stats
        end
        json_response({ jobs: jobs, stats: stats })
      end

      # POST /__dev/api/seed — seed fake rows into a table via the shared
      # resilient seed_table helper.
      def handle_seed(env)
        body = read_json_body(env)
        table_name = (body && body["table"]) || ""
        count = (body && body["count"]) || 10
        seed = body && body["seed"]
        seed = (Integer(seed) rescue nil) unless seed.nil?
        clear = body && (body["clear"] == true || body["clear"].to_s == "true")
        strict = body && (body["strict"] == true || body["strict"].to_s == "true")
        json_response(seed_table_data(table_name, count.to_i, seed: seed, clear: clear, strict: strict))
      end

      # GET /__dev/api/metrics/full — native metrics (ADR-0002). No fallback:
      # a missing/stale CLI is a 503 naming the install command, never zeros
      # that read as a healthy codebase.
      def metrics_full_response
        json_response(Tina4::Metrics.full_analysis)
      rescue Tina4::MetricsEngineError => e
        json_response({ "error" => e.message }, 503)
      end

      # GET /__dev/api/metrics/file — metrics for one file. A bad path is the
      # caller's mistake (404); anything else is the engine being unavailable
      # (503).
      def metrics_file_response(env)
        file_path = (query_param(env, "path") || "").to_s
        # ADR-0082: the path must resolve inside the project or the last scan
        # root; an absolute path elsewhere is refused before the engine runs.
        scan_root = Tina4::Metrics.instance_variable_get(:@last_scan_root)
        resolved = begin
          safe_project_path(file_path, extra_roots: [scan_root])
        rescue ArgumentError
          # A RELATIVE path may be retried against the last scan root; an
          # absolute path that resolved outside the project is simply outside -
          # never re-based under the scan root (File.join would fold it into a
          # bogus in-root path that 404s instead of refusing 403). Parity with
          # Python/Node: outside -> 403.
          if scan_root && !file_path.empty? && !File.absolute_path?(file_path)
            begin
              safe_project_path(File.join(scan_root, file_path), extra_roots: [scan_root])
            rescue ArgumentError
              nil
            end
          end
        end
        return json_response({ "error" => "Path outside project" }, 403) if !file_path.empty? && resolved.nil?

        json_response(Tina4::Metrics.file_detail(file_path.empty? ? file_path : resolved))
      rescue Tina4::MetricsEngineError => e
        bad_path = e.message.include?("no such file") ||
                   e.message.include?("not a file") ||
                   e.message.include?("needs a path")
        json_response({ "error" => e.message }, bad_path ? 404 : 503)
      end

      # GET /__dev/api/graphql/schema — introspect every ORM subclass into a
      # GraphQL schema + SDL.
      def graphql_schema_response
        gql = Tina4::GraphQL.new
        # Auto-discover and register all ORM subclasses
        ObjectSpace.each_object(Class).select { |c| c < Tina4::ORM }.each do |model_class|
          gql.from_orm(model_class.new)
        end
        json_response({ schema: gql.introspect, sdl: gql.schema_sdl })
      rescue => e
        json_response({ error: e.message }, 400)
      end

      def query_param(env, key)
        qs = env["QUERY_STRING"] || ""
        params = URI.decode_www_form(qs).to_h rescue {}
        params[key]
      end

      def read_json_body(env)
        input = env["rack.input"]
        return nil unless input
        input.rewind if input.respond_to?(:rewind)
        raw = input.read
        return nil if raw.nil? || raw.empty?
        Tina4.parse_json(raw) rescue nil
      end

      def json_response(data, status = 200)
        body = JSON.generate(data)
        [status, { "content-type" => "application/json; charset=utf-8" }, [body]]
      end

      # A version check that did not happen says so.
      #
      # This used to fall back to latest = current on any failure, and the
      # toolbar renders that as a green "Latest: vX — You are up to date!". A
      # developer several releases behind, on a machine with no route out, was
      # told the opposite of the truth — and the toolbar's own "Could not check
      # for updates" branch could never fire, because the failure arrived as a
      # success.
      #
      # latest is nil when the check could not be made, and error says why. The
      # registry URL is TINA4_VERSION_CHECK_URL when set (a mirror, or a test's
      # own server), else RubyGems.
      def version_check_payload
        current = Tina4::VERSION
        url = ENV.fetch("TINA4_VERSION_CHECK_URL",
                        "https://rubygems.org/api/v1/versions/tina4ruby/latest.json")
        begin
          uri = URI.parse(url)
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = (uri.scheme == "https")
          http.open_timeout = 5
          http.read_timeout = 5
          resp = http.request(Net::HTTP::Get.new(uri))
          unless resp.is_a?(Net::HTTPSuccess)
            return { current: current, latest: nil,
                     error: "RubyGems answered #{resp.code}" }
          end
          latest = Tina4.parse_json(resp.body)["version"]
          # Reaching RubyGems is not the same as learning the version: an
          # answer with none in it is the same lie by another route.
          if latest.nil? || latest.to_s.empty?
            return { current: current, latest: nil,
                     error: "RubyGems did not report a version" }
          end
        rescue StandardError => e
          return { current: current, latest: nil,
                   error: "#{e.class}: #{e.message}" }
        end
        { current: current, latest: latest }
      end

      def serve_dashboard
        spa = '<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1.0"><title>Tina4 Dev Admin</title></head><body><div id="app" data-framework="ruby" data-color="#ef4444"></div><script src="/__dev/js/tina4-dev-admin.min.js"></script></body></html>'
        [200, { "content-type" => "text/html; charset=utf-8" }, [spa]]
      end

      def serve_dev_js
        js_path = File.join(File.dirname(__FILE__), "public", "js", "tina4-dev-admin.min.js")
        if File.file?(js_path)
          [200, { "content-type" => "application/javascript; charset=utf-8" }, [File.read(js_path)]]
        else
          [404, { "content-type" => "text/plain" }, ["tina4-dev-admin.min.js not found"]]
        end
      end

      # Detached split view — dashboard/editor LEFT, live app preview RIGHT.
      # Served from the SHARED asset (the same tina4-dev-admin-split.html the
      # python/php/node frameworks serve); a plain shell, no toolbar injected.
      def serve_split
        path = File.join(File.dirname(__FILE__), "public", "js", "tina4-dev-admin-split.html")
        if File.file?(path)
          [200, { "content-type" => "text/html; charset=utf-8" }, [File.read(path)]]
        else
          [404, { "content-type" => "text/plain" }, ["tina4-dev-admin-split.html not found"]]
        end
      end

      def status_payload
        db_table_count = 0
        begin
          db = Tina4.database
          db_table_count = db.tables.size if db
        rescue
          # ignore
        end

        {
          framework: "tina4-ruby",
          version: Tina4::VERSION,
          ruby_version: RUBY_VERSION,
          platform: RUBY_PLATFORM,
          debug: ENV["TINA4_DEBUG"] || "false",
          log_level: ENV["TINA4_LOG_LEVEL"] || "ERROR",
          # REDACTED, not raw. Measured 2026-08-02: this served
          # TINA4_DATABASE_URL verbatim, so GET /__dev/api/status answered any
          # caller that could reach the debug port with the database password.
          # It is a display field - nothing round-trips it back - so the safe
          # form is strictly better here. (The connections EDITOR at
          # /__dev/api/connections still returns the raw URL on purpose: it
          # populates a form that is saved back to .env, and redacting it there
          # would write *** into the file. That one needs an unchanged-sentinel
          # design, in all four frameworks.)
          database: (ENV["TINA4_DATABASE_URL"].to_s.empty? ? "not configured" : Tina4::DatabaseUrl.redact(ENV["TINA4_DATABASE_URL"])),
          db_tables: db_table_count,
          uptime: (Time.now - (defined?(@boot_time) && @boot_time ? @boot_time : (@boot_time = Time.now))).round(1),
          route_count: Tina4::Router.routes.size,
          request_stats: request_inspector.stats,
          message_counts: message_log.count,
          health: error_tracker.health
        }
      end

      def routes_payload
        internal_prefixes = ["/__dev", "/health", "/swagger"]
        routes = Tina4::Router.routes
          .reject { |route| internal_prefixes.any? { |prefix| route.path.start_with?(prefix) } }
          .map do |route|
          handler_name = ""
          mod = ""
          if route.handler.is_a?(Proc)
            source = route.handler.source_location
            if source
              handler_name = "#{File.basename(source[0])}:#{source[1]}"
              mod = File.dirname(source[0])
            end
          end
          {
            method: route.method,
            pattern: route.path,
            path: route.path,
            middleware: route.respond_to?(:middleware_count) ? route.middleware_count : 0,
            cache: route.respond_to?(:cached?) ? route.cached? : false,
            # What the gates enforce (Route#requires_auth?). Read auth_handler
            # only, so every plain write route showed as open.
            secure: route.requires_auth?,
            auth_required: route.requires_auth?,
            handler: handler_name,
            module: mod
          }
        end
        { routes: routes, count: routes.size }
      end

      # Current resident set size of THIS process in KB: VmRSS from
      # /proc/self/status on Linux, `ps -o rss=` on macOS. nil where the OS
      # exposes neither (e.g. Windows) or the read fails. Never the peak.
      def current_rss_kb
        kb = if RUBY_PLATFORM.include?("darwin")
               `ps -o rss= -p #{Process.pid}`.strip.to_i
             elsif RUBY_PLATFORM.include?("linux")
               File.read("/proc/self/status")[/VmRSS:\s+(\d+)/, 1].to_i
             end
        kb && kb.positive? ? kb : nil
      rescue StandardError
        nil
      end

      def system_payload
        gc = GC.stat
        rss_kb = current_rss_kb
        mem = rss_kb || 0

        os_release = (`uname -r`.strip rescue "unknown")
        host_name = (`hostname`.strip rescue "unknown")

        {
          ruby_version: RUBY_VERSION,
          ruby_engine: RUBY_ENGINE,
          os: "#{RUBY_PLATFORM} #{os_release}",
          architecture: RUBY_PLATFORM,
          # The dashboard's "Memory" figure: the process's current RSS in MB
          # (parity with tina4-python / tina4-nodejs). nil when unmeasurable,
          # so the dashboard shows "?" rather than a made-up number.
          memory_mb: rss_kb ? (rss_kb / 1024.0).round(1) : nil,
          memory: {
            current_mb: (mem / 1024.0).round(1),
            peak_mb: "N/A",
            limit: "N/A"
          },
          server: {
            software: "Ruby/#{Tina4::HttpServer::SOFTWARE}",
            hostname: host_name,
            document_root: Tina4.root_dir || Dir.pwd
          },
          framework: {
            name: "tina4-ruby",
            version: Tina4::VERSION,
            route_count: Tina4::Router.routes.size
          },
          extensions: $LOADED_FEATURES.map { |f| File.basename(f, ".rb") }.uniq.sort.first(50),
          gc: {
            count: gc[:count],
            heap_allocated_pages: gc[:heap_allocated_pages],
            heap_live_slots: gc[:heap_live_slots],
            total_allocated_objects: gc[:total_allocated_objects],
            total_freed_objects: gc[:total_freed_objects]
          },
          pid: Process.pid,
          thread_count: Thread.list.size,
          env: ENV["TINA4_ENV"] || ENV["RACK_ENV"] || ENV["RUBY_ENV"] || "development",
          db_tables: (begin; db = Tina4.database; db ? db.tables.size : 0; rescue; 0; end),
          db_connected: (begin; db = Tina4.database; !db.nil?; rescue; false; end)
        }
      end

      # Run a named developer tool. `test`/`migrate`/`seed` reuse the same
      # real code paths as the dedicated run-chip routes above (no stubs), so
      # the legacy POST /tool surface and the new chips stay in lockstep.
      def run_tool(tool)
        case tool
        when "routes"
          routes = Tina4::Router.routes.map { |r| { method: r.method, path: r.path } }
          { tool: tool, output: JSON.pretty_generate(routes) }
        when "test"
          r = run_tests_payload
          { tool: tool, output: r[:output].to_s, exit_code: r[:code], ok: r[:ok] }
        when "migrate"
          r = run_migrations_payload
          lines = []
          lines << "Applied: #{Array(r[:applied]).join(', ')}" unless Array(r[:applied]).empty?
          lines << "Skipped: #{Array(r[:skipped]).join(', ')}" unless Array(r[:skipped]).empty?
          failed_names = Array(r[:failed]).map { |f| f.is_a?(Hash) ? f[:name] : f }
          lines << "Failed: #{failed_names.join(', ')}" unless failed_names.empty?
          lines << "No pending migrations" if lines.empty? && r[:error].nil?
          lines << "Error: #{r[:error]}" if r[:error]
          { tool: tool, output: lines.join("\n"), result: r }
        when "seed"
          r = run_seeds_payload
          { tool: tool, output: "Seeded #{r[:seeded]} file(s), #{r[:failed]} failed", result: r }
        else
          { tool: tool, output: "Unknown tool: #{tool}" }
        end
      end

      # ── Run-chip implementations (Tier 1) ──────────────────────────

      # POST /__dev/api/migrate — run pending migrations via the REAL
      # Tina4::Migration runner (the same path `tina4ruby migrate` uses).
      # `skipped` are pending files that never ran because an earlier
      # migration in the batch failed (the runner stops on first failure).
      def run_migrations_payload
        db = Tina4.database
        return { applied: [], skipped: [], failed: [], error: "No database configured" } unless db

        require_relative "migration"
        migration = Tina4::Migration.new(db)
        pending_before = (migration.status[:pending] rescue [])
        results = Array(migration.migrate)

        applied = results.select { |r| r[:status] == "success" }.map { |r| r[:name] }
        failed  = results.select { |r| r[:status] == "failed" }
                         .map { |r| { name: r[:name], error: r[:error] } }
        handled = results.map { |r| r[:name] }
        skipped = pending_before - handled
        { applied: applied, skipped: skipped, failed: failed }
      rescue => e
        { applied: [], skipped: [], failed: [], error: e.message }
      end

      # POST /__dev/api/test — run the project RSpec suite. Prefers
      # `bundle exec rspec` when a Gemfile + bundler are present.
      def run_tests_payload
        root = Dir.pwd
        runner = if File.exist?(File.join(root, "Gemfile")) && Tina4::ExecutablePath.find("bundle")
                   %w[bundle exec rspec --no-color]
                 else
                   %w[rspec --no-color]
                 end
        # An argument vector run through `ruby -S`, never a shell string: see
        # git_output for why a backtick string fails on Windows.
        output, status = Open3.capture2e(RbConfig.ruby, "-S", *runner, chdir: root)
        code = status.exitstatus.to_i
        { ok: code.zero?, code: code, output: output.strip }
      rescue => e
        { ok: false, code: -1, output: e.message }
      end

      # POST /__dev/api/seed/run — run every seed file in seeds/ for real
      # (each file `load`ed in the project context, exactly like `tina4ruby
      # seed`). Stops at the first file that raises and names it (ADR-0108).
      def run_seeds_payload
        seed_folder = File.join(Dir.pwd, "seeds")
        return { seeded: 0, failed: 0, error: "No seeds folder" } unless Dir.exist?(seed_folder)

        # ADR-0108: the same runner as `tina4ruby seed`; the first failing file
        # stops the run and is reported by name. seeder.rb is autoloaded only
        # through Tina4::FakeData, so load it before calling Tina4.seed_dir.
        require_relative "seeder"
        executed = Tina4.seed_dir(seed_folder: seed_folder)
        { seeded: executed.length, failed: 0 }
      rescue Tina4::SeedError => e
        { seeded: e.completed.length, failed: 1, error: "#{File.basename(e.seed_file)}: #{e.cause&.message}" }
      rescue => e
        { seeded: 0, failed: 0, error: e.message }
      end

      # ── Grounding panel (Tier 2) ───────────────────────────────────

      # Resolve an env value: live process ENV first (a just-saved token is
      # reflected there), then the project .env. Returns nil when unset.
      def grounding_env_value(key)
        live = ENV[key]
        return live unless live.nil? || live.empty?

        env_path = File.join(Dir.pwd, ".env")
        return nil unless File.file?(env_path)

        File.readlines(env_path).each do |line|
          line = line.strip
          next if line.empty? || line.start_with?("#") || !line.include?("=")
          k, v = line.split("=", 2)
          next unless k.strip == key
          return (v || "").strip.gsub(/\A["']|["']\z/, "")
        end
        nil
      end

      # GET /__dev/api/grounding/status
      def grounding_status_payload
        token = grounding_env_value("TINA4_MCP_TOKEN").to_s
        url = grounding_env_value("TINA4_MCP_URL").to_s
        url = "https://mcp.tina4.com" if url.empty?
        configured = !token.empty?
        # source: the developer's own token → "personal"; otherwise the coder
        # runs on the shared FREE-TOKEN trial the Rust agent falls back to →
        # "free", which drives the "register" nudge. (Disabling the free rung
        # is an agent-side concern.)
        source = configured ? "personal" : "free"
        { configured: configured, source: source, last4: configured ? token[-4..].to_s : "", url: url }
      end

      # POST /__dev/api/grounding/token — upsert TINA4_MCP_TOKEN into the
      # project .env (empty token clears it). Reflects into the live process
      # ENV so a subsequent status read returns the new state immediately.
      def grounding_token_save(body)
        token = (body && body["token"]).to_s.strip
        env_path = File.join(Dir.pwd, ".env")
        SecretFile.update(env_path) do |content|
          lines = content.lines(chomp: true)
          found = false
          new_lines = lines.map do |line|
            stripped = line.strip
            if !stripped.empty? && !stripped.start_with?("#") && stripped.include?("=") &&
               stripped.split("=", 2).first.strip == "TINA4_MCP_TOKEN"
              found = true
              "TINA4_MCP_TOKEN=#{token}"
            else
              line
            end
          end
          new_lines << "TINA4_MCP_TOKEN=#{token}" unless found
          new_lines.join("\n") + "\n"
        end

        if token.empty?
          ENV.delete("TINA4_MCP_TOKEN")
        else
          ENV["TINA4_MCP_TOKEN"] = token
        end
        configured = !token.empty?
        { ok: true, configured: configured, last4: configured ? token[-4..].to_s : "" }
      rescue => e
        { ok: false, error: e.message }
      end

      # ── Queue panel: the list must describe the set the stats count ──
      #
      # Every reader below goes through Tina4::Queue.base_path / .topic_path,
      # or through the backend itself — the SAME answers the lite backend
      # writes to and Queue#size counts. These handlers used to re-derive the
      # path as
      # Dir.pwd/data/queue, which no Ruby app ever wrote to, so the topic list
      # could not name a real topic and the job list described a store that was
      # not the one being counted.
      #
      # Each job appears EXACTLY ONCE, in the bucket its OWN stat counts it in:
      #
      #   stats.pending   <- <base>/<topic>/*.queue-data
      #   stats.reserved  <- <base>/<topic>/reserved/*.queue-data
      #   stats.failed    <- <base>/dead_letter/*.queue-data tagged with topic
      #   stats.completed <- always 0; the file backend deletes on complete
      #
      # so sum(stats) == jobs.length by construction on a quiescent store, and
      # every ?status= filter returns exactly what its own stat counts.

      # Topic directories in the real store. The shared dead-letter directory
      # is a sibling of the topic directories, not a topic.
      def queue_topics
        base = Tina4::Queue.base_path
        return ["default"] unless Dir.exist?(base)

        topics = Dir.children(base)
                    .select { |entry| File.directory?(File.join(base, entry)) }
                    .reject { |entry| entry == Tina4::Queue::DEAD_LETTER_DIRNAME }
                    .sort
        topics.empty? ? ["default"] : topics
      rescue StandardError
        ["default"]
      end

      # Jobs for +topic+, optionally narrowed to one bucket.
      def queue_jobs(topic, status_filter = nil)
        wanted = status_filter.to_s.strip
        topic_dir = Tina4::Queue.topic_path(topic)
        jobs = []
        jobs.concat(read_queue_dir(topic_dir, "pending")) if wanted.empty? || wanted == "pending"
        if wanted.empty? || wanted == "reserved"
          jobs.concat(read_queue_dir(File.join(topic_dir, "reserved"), "reserved"))
        end
        jobs.concat(queue_dead_letters(topic)) if wanted.empty? || wanted == "failed" || wanted == "dead"
        jobs
      end

      # Read one queue directory the way Queue#size COUNTS it. size globs the
      # files without parsing them, so a job file that cannot be parsed still
      # counts — and must therefore still be LISTED, or the panel shows a total
      # it cannot account for. Listing it is also the only way an operator ever
      # learns the file is there.
      def read_queue_dir(dir, status)
        return [] unless Dir.exist?(dir)

        Tina4::Queue.job_files(dir).filter_map do |file|
          begin
            JSON.parse(File.read(file)).merge("status" => status)
          rescue JSON::ParserError
            { "id" => File.basename(file, Tina4::Queue::JOB_EXTENSION), "status" => status,
              "error" => "unreadable job file" }
          rescue Errno::ENOENT
            nil # consumed between the glob and the read
          end
        end
      end

      # Every dead letter for +topic+ — the same set stats.failed counts.
      #
      # max_retries: 0 is the established "no attempt-count filter" spelling
      # (the `tina4ruby queue retry` command uses it for the same reason). The
      # DEFAULT filters on the max_retries of the Queue this dev admin happened
      # to construct, which is 3 and has nothing to do with the app's: an app
      # configured max_retries: 1 dead-letters a job at ONE attempt, and every
      # one of those was counted by stats.failed and never listed.
      def queue_dead_letters(topic)
        dev_queue(topic).dead_letters(max_retries: 0).map { |job| job.merge("status" => "dead_letter") }
      end

      # ── Queue run-chips (Tier 3) ───────────────────────────────────

      # A file-backed dev Queue for +topic+ (matches the GET /queue handler).
      def dev_queue(topic)
        require_relative "queue" unless defined?(Tina4::Queue)
        Tina4::Queue.new(backend: :file, topic: topic)
      end

      # POST /__dev/api/queue/retry — revive failed/dead-letter jobs back to
      # pending (real mutation via Queue#retry_failed).
      def queue_retry(body)
        topic = (body["topic"] || "default").to_s
        queue = dev_queue(topic)
        retried = queue.respond_to?(:retry_failed) ? queue.retry_failed : 0
        { retried: retried, topic: topic }
      rescue => e
        { retried: 0, error: e.message }
      end

      # POST /__dev/api/queue/purge — delete jobs by status (default
      # "completed"). Pass {"status": "pending"} to drop queued jobs.
      # Real mutation via Queue#purge; returns the number removed.
      def queue_purge(body)
        topic = (body["topic"] || "default").to_s
        status = (body["status"] || "completed").to_s
        queue = dev_queue(topic)
        removed = queue.respond_to?(:purge) ? queue.purge(status) : 0
        { purged: true, removed: removed, status: status, topic: topic }
      rescue => e
        { purged: false, error: e.message }
      end

      # POST /__dev/api/queue/replay — re-queue a specific job by id from the
      # dead-letter/failed store (real mutation via Queue#retry(job_id)).
      def queue_replay(body)
        topic = (body["topic"] || "default").to_s
        job_id = body["id"]
        return { replayed: false, error: "Missing job id" } if job_id.nil? || job_id.to_s.empty?

        delay = (body["delay"] || 0).to_i
        queue = dev_queue(topic)
        result = queue.respond_to?(:retry) ? queue.retry(job_id, delay_seconds: delay) : false
        { replayed: result, id: job_id, topic: topic }
      rescue => e
        { replayed: false, error: e.message }
      end

      # ── WebSocket introspection (Tier 3) ───────────────────────────

      # The live WebSocket managers to introspect. In tina4-ruby app routes
      # share the process-wide engine (Tina4::WebSocket.current) while the
      # dev-reload channel keeps its own manager (Tina4::DevReload) — both
      # hold real, live connections, so the panel enumerates both.
      def ws_managers
        managers = []
        if defined?(Tina4::WebSocket) && Tina4::WebSocket.current
          managers << Tina4::WebSocket.current
        end
        managers << Tina4::DevReload.manager if defined?(Tina4::DevReload)
        managers.compact
      end

      # GET /__dev/api/websockets — enumerate real live connections.
      def websockets_payload
        seen = {}
        ws_managers.each do |mgr|
          conns = mgr.respond_to?(:connections) ? mgr.connections : {}
          conns.each do |id, conn|
            next if seen.key?(id)
            seen[id] = {
              id: id.to_s,
              path: (conn.respond_to?(:path) ? conn.path : "/").to_s,
              ip: ws_conn_ip(conn),
              rooms: (conn.respond_to?(:rooms) ? conn.rooms.to_a : []),
              last_activity: (conn.respond_to?(:last_activity) ? conn.last_activity : nil),
              closed: (conn.respond_to?(:closed?) ? conn.closed? : false),
            }
          end
        end
        list = seen.values
        { connections: list, count: list.size }
      rescue => e
        { connections: [], count: 0, error: e.message }
      end

      # Best-effort peer IP off the connection params (nil-safe).
      def ws_conn_ip(conn)
        return "" unless conn.respond_to?(:params) && conn.params
        (conn.params["ip"] || conn.params[:ip] || "").to_s
      end

      # POST /__dev/api/websockets/disconnect — actually close + unregister
      # the given connection id across the live managers.
      def websockets_disconnect(body)
        id = body["id"]
        return { disconnected: false, error: "id required" } if id.nil? || id.to_s.empty?

        disconnected = false
        ws_managers.each do |mgr|
          conns = mgr.respond_to?(:connections) ? mgr.connections : {}
          next unless conns.key?(id)

          begin
            mgr.close(id) if mgr.respond_to?(:close)
          rescue StandardError
            # closing a half-dead socket must not abort the unregister below
          end
          if mgr.respond_to?(:unregister_connection)
            mgr.unregister_connection(id)
          else
            conns.delete(id)
          end
          disconnected = true
        end
        { disconnected: disconnected, id: id }
      rescue => e
        { disconnected: false, error: e.message }
      end

      def run_query(sql)
        sql = sql.to_s.strip
        return { error: "No SQL provided" } if sql.empty?

        db = Tina4.database
        return { error: "No database configured" } unless db

        # Split multiple statements on semicolons
        statements = sql.split(";").map(&:strip).reject(&:empty?)

        begin
          if statements.size == 1
            first_word = statements[0].split(/[\s\t\n\r]+/, 2).first.to_s.upcase
            if %w[SELECT PRAGMA EXPLAIN SHOW DESCRIBE].include?(first_word)
              result = db.fetch(statements[0])
              rows = result.respond_to?(:to_a) ? result.to_a : (result.is_a?(Array) ? result : [])
              columns = rows.first.is_a?(Hash) ? rows.first.keys.map(&:to_s) : []
              return { columns: columns, rows: rows, count: rows.size }
            end
          end

          # Execute all statements (single write or multi-statement batch).
          # db.execute() now RAISES on a SQL error (it no longer returns false),
          # so a bad statement is caught by the rescue below and surfaced as a
          # clean { error: } payload — the dead "if result == false" check is
          # gone. true is returned for plain writes; a DatabaseResult for
          # RETURNING/CALL/EXEC (which carries affected_rows).
          total_affected = 0
          statements.each do |stmt|
            result = db.execute(stmt)
            total_affected += (result.respond_to?(:affected_rows) ? result.affected_rows : 0)
          end

          { affected: total_affected, success: true }
        rescue => e
          { error: db.get_error || e.message }
        end
      end

      def tables_payload
        db = Tina4.database
        return { error: "No database configured", tables: [] } unless db

        begin
          table_list = db.tables
          { tables: table_list }
        rescue => e
          { error: e.message, tables: [] }
        end
      end

      def table_detail_payload(table_name)
        return { error: "No table name provided" } if table_name.nil? || table_name.strip.empty?

        db = Tina4.database
        return { error: "No database configured" } unless db

        begin
          # ADR-0082: only a name the database itself reports is accepted, and
          # it is quoted as an identifier - never spliced raw into SQL.
          return { error: "unknown table", status: 404 } unless Array(db.tables).map(&:to_s).include?(table_name)

          quoted = if db.respond_to?(:driver_name) && db.driver_name.to_s.include?("mysql")
                     "`#{table_name.gsub('`', '``')}`"
                   else
                     "\"#{table_name.gsub('"', '""')}\""
                   end
          columns = db.columns(table_name)
          result = db.fetch("SELECT * FROM #{quoted}", [], limit: 20)
          rows = result.respond_to?(:to_a) ? result.to_a : (result.is_a?(Array) ? result : [])
          { table: table_name, columns: columns, rows: rows, count: rows.size }
        rescue => e
          { error: e.message }
        end
      end

      def seed_table_data(table_name, count, seed: nil, clear: false, strict: false)
        return { error: "No table name provided" } if table_name.nil? || table_name.strip.empty?

        db = Tina4.database
        return { error: "No database configured" } unless db

        begin
          # Force-load the seeder: Tina4.seed_table is defined in
          # lib/tina4/seeder.rb, reachable only via the Tina4::FakeData autoload,
          # which a bare Tina4.seed_table call never trips (mirrors Python's
          # explicit `from tina4_python.seeder import seed_table`).
          require_relative "seeder"
          # SEED-TABLE-SEED-INERT: seed_table no longer takes seed: (it has no
          # generators of its own). Build the field map from the introspected
          # columns using a CALLER-SEEDED FakeData closed over per generator —
          # the same "auto_field_map(db, table, fake)" pattern Python/Node use
          # for their dev-admin seed endpoints — so reproducibility comes from
          # the closure, not a dead keyword.
          fake = Tina4::FakeData.new(seed: seed)
          field_map = Tina4._normalize_columns(db.columns(table_name)).each_with_object({}) do |(col_name, type_sym), map|
            # Thread the TABLE name so a generic name column on a product-ish
            # table seeds a product name (parity with the seed_table path).
            map[col_name] = -> { fake.for_field({ type: type_sym }, col_name, table_name) }
          end
          # Delegate to the shared resilient seed_table helper so the endpoint
          # gets the exact same per-row wrap (P1) — no unhandled row failure can
          # crash the endpoint — plus clear/strict (P2/P1).
          summary = Tina4.seed_table(
            table_name, field_map,
            count: count, clear: clear, strict: strict
          )
          {
            table: table_name,
            seeded: summary.seeded,
            failed: summary.failed,
            errors: summary.errors
          }
        rescue => e
          { error: e.message }
        end
      end

      def handle_connections_get
        env_path = File.join(Dir.pwd, ".env")
        url = ""
        username = ""
        password = ""
        if File.file?(env_path)
          File.readlines(env_path).each do |line|
            line = line.strip
            next if line.empty? || line.start_with?("#") || !line.include?("=")
            key, val = line.split("=", 2)
            key = key.strip
            val = (val || "").strip.gsub(/\A["']|["']\z/, "")
            # v3.12+ env vars are TINA4_-prefixed; the boot guard refuses to
            # start with bare DATABASE_URL set, so the dashboard must read
            # and write the prefixed names.
            case key
            when "TINA4_DATABASE_URL" then url = val
            when "TINA4_DATABASE_USERNAME" then username = val
            when "TINA4_DATABASE_PASSWORD" then password = val.empty? ? "" : "***"
            end
          end
        end
        json_response({ url: url, username: username, password: password })
      end

      def handle_connections_test(body)
        url = (body && body["url"]) || ""
        username = (body && body["username"]) || ""
        password = (body && body["password"]) || ""
        return json_response({ success: false, error: "No connection URL provided" }) if url.empty?
        begin
          db = Tina4::Database.new(url, username: username, password: password)
          version = "Connected"
          table_count = 0
          begin
            tables = db.tables
            table_count = tables.is_a?(Array) ? tables.size : 0
          rescue => e
            table_count = 0
          end
          begin
            url_lower = url.downcase
            if url_lower.include?("sqlite")
              row = db.fetch_one("SELECT sqlite_version() as v")
              version = "SQLite #{row && row[:v] || row && row['v']}" if row
            elsif url_lower.include?("postgres")
              row = db.fetch_one("SELECT version() as v")
              version = (row && (row[:v] || row["v"]) || "PostgreSQL").to_s.split(",").first if row
            elsif url_lower.include?("mysql")
              row = db.fetch_one("SELECT version() as v")
              version = "MySQL #{row && row[:v] || row && row['v']}" if row
            elsif url_lower.include?("mssql") || url_lower.include?("sqlserver")
              row = db.fetch_one("SELECT @@VERSION as v")
              version = (row && (row[:v] || row["v"]) || "MSSQL").to_s.split("\n").first if row
            elsif url_lower.include?("firebird")
              row = db.fetch_one("SELECT rdb$get_context('SYSTEM', 'ENGINE_VERSION') as v FROM rdb$database")
              version = "Firebird #{row && row[:v] || row && row['v']}" if row
            end
          rescue => e
            # Keep version as "Connected"
          end
          db.close if db.respond_to?(:close)
          json_response({ success: true, version: version, tables: table_count })
        rescue => e
          json_response({ success: false, error: e.message })
        end
      end

      def handle_connections_save(body)
        url = (body && body["url"]) || ""
        username = (body && body["username"]) || ""
        password = (body && body["password"]) || ""
        return json_response({ success: false, error: "No connection URL provided" }) if url.empty?
        begin
          env_path = File.join(Dir.pwd, ".env")
          SecretFile.update(env_path) do |content|
            lines = content.lines(chomp: true)
            # v3.12+ env vars are TINA4_-prefixed; saving bare DATABASE_URL
            # would trip the framework's legacy-env boot guard on next start.
            keys_found = {
              "TINA4_DATABASE_URL" => false,
              "TINA4_DATABASE_USERNAME" => false,
              "TINA4_DATABASE_PASSWORD" => false,
            }
            new_lines = []
            lines.each do |line|
              stripped = line.strip
              if stripped.empty? || stripped.start_with?("#") || !stripped.include?("=")
                new_lines << line
                next
              end
              key = stripped.split("=", 2).first.strip
              case key
              when "TINA4_DATABASE_URL"
                new_lines << "TINA4_DATABASE_URL=#{url}"
                keys_found["TINA4_DATABASE_URL"] = true
              when "TINA4_DATABASE_USERNAME"
                new_lines << "TINA4_DATABASE_USERNAME=#{username}"
                keys_found["TINA4_DATABASE_USERNAME"] = true
              when "TINA4_DATABASE_PASSWORD"
                new_lines << "TINA4_DATABASE_PASSWORD=#{password}"
                keys_found["TINA4_DATABASE_PASSWORD"] = true
              else
                new_lines << line
              end
            end
            values = {
              "TINA4_DATABASE_URL" => url,
              "TINA4_DATABASE_USERNAME" => username,
              "TINA4_DATABASE_PASSWORD" => password,
            }
            keys_found.each do |key, found|
              new_lines << "#{key}=#{values[key]}" unless found
            end
            new_lines.join("\n") + "\n"
          end
          json_response({ success: true })
        rescue => e
          json_response({ success: false, error: e.message })
        end
      end

      def gallery_list
        gallery_dir = File.join(File.dirname(__FILE__), "gallery")
        items = []
        if Dir.exist?(gallery_dir)
          Dir.children(gallery_dir).sort.each do |entry|
            entry_path = File.join(gallery_dir, entry)
            meta_file = File.join(entry_path, "meta.json")
            next unless File.directory?(entry_path) && File.file?(meta_file)

            meta = JSON.parse(File.read(meta_file)) rescue next
            meta["id"] = entry
            src_dir = File.join(entry_path, "src")
            if Dir.exist?(src_dir)
              meta["files"] = Dir.glob(File.join(src_dir, "**", "*"))
                                 .select { |f| File.file?(f) }
                                 .map { |f| f.sub("#{src_dir}/", "") }
            end
            items << meta
          end
        end
        { gallery: items, count: items.size }
      end

      def gallery_deploy(name)
        return { error: "No gallery item specified" } if name.to_s.empty?

        gallery_src = File.join(File.dirname(__FILE__), "gallery", name, "src")
        return { error: "Gallery item '#{name}' not found" } unless Dir.exist?(gallery_src)

        require "fileutils"
        project_src = File.join(Tina4.root_dir || Dir.pwd, "src")
        copied = []
        Dir.glob(File.join(gallery_src, "**", "*")).each do |src_file|
          next unless File.file?(src_file)

          rel = src_file.sub("#{gallery_src}/", "")
          dest = File.join(project_src, rel)
          FileUtils.mkdir_p(File.dirname(dest))
          FileUtils.cp(src_file, dest)
          copied << rel
        end

        # Re-discover routes so new files are immediately available
        begin
          routes_dir = File.join(Tina4.root_dir || Dir.pwd, "src", "routes")
          Tina4::Router.load_routes(routes_dir) if Dir.exist?(routes_dir)
        rescue => e
          Tina4::Log.warning("Gallery route reload: #{e.message}")
        end

        { deployed: name, files: copied }
      end

      # ADR-0082: resolve the path the way the OS will open it (".." collapsed,
      # symlinks followed on the deepest existing part) and require it inside an
      # allowed root, with a trailing separator so /app never contains /app-x.
      def safe_project_path(rel_path, extra_roots: [])
        root = real_path_of(File.expand_path(Dir.pwd))
        resolved = real_path_of(File.expand_path(rel_path.to_s, root))
        roots = [root] + extra_roots.compact.map { |r| real_path_of(File.expand_path(r.to_s)) }
        unless resolved && roots.any? { |r| r && (resolved == r || resolved.start_with?(r.chomp("/") + "/")) }
          raise ArgumentError, "path escapes project directory"
        end
        resolved
      end

      # Real path of +path+: the deepest existing ancestor is realpath'd and the
      # not-yet-existing tail (a new file being saved) is appended. A dangling
      # symlink is followed to the place a write through it would land, the way
      # McpDevTools.real_path_of does. nil when it cannot be resolved (a link
      # loop, or an unreadable link), so the caller refuses it.
      def real_path_of(path, hops = 0)
        existing = path
        tail = []
        until File.exist?(existing) || File.symlink?(existing) || existing == File.dirname(existing)
          tail.unshift(File.basename(existing))
          existing = File.dirname(existing)
        end
        return File.join(File.realpath(existing), *tail) if File.exist?(existing)
        return nil if hops >= 40

        # A dangling symlink. Its target is joined as text, not normalised, so a
        # ".." after a linked component is resolved the way the OS will follow it.
        target = File.readlink(existing)
        base = target.start_with?("/") ? target : File.join(File.dirname(existing), target)
        real_path_of(File.join(base, *tail), hops + 1)
      rescue SystemCallError
        nil
      end

      # Project-relative form of a resolved path, for the secret denylist.
      def project_relative(resolved)
        root = real_path_of(File.expand_path(Dir.pwd))
        resolved == root ? "" : resolved.delete_prefix(root.chomp("/") + "/")
      end

      # Noise dirs + hidden dot-entries are hidden from the file browser,
      # except the env files — verbatim parity with PHP/Python dev-admin.
      DEV_FILES_IGNORED = %w[__pycache__ node_modules vendor .git venv .venv dist target .tina4].freeze

      def dev_files_hidden?(name)
        return true if DEV_FILES_IGNORED.include?(name)
        # DEVADMIN-DEC-03: hide dotfiles INCLUDING .env (it carries TINA4_SECRET,
        # the DB password and the MCP token). The .env.example template is
        # placeholder-only and stays visible.
        name.start_with?(".") && name != ".env.example"
      end

      # Same 4-status mapping Python/PHP use for a porcelain code.
      def dev_git_status_label(code)
        return "untracked" if code == "??"
        return "modified" if code.include?("M")
        return "added" if code.include?("A")
        return "deleted" if code.include?("D")
        "clean"
      end

      # Branch + porcelain status map for the file browser (mirrors PHP/Python
      # dev-admin). Paths git reports are relative to the repo root (always
      # forward-slash); the project root may sit inside a larger repo, so the
      # toplevel is returned too for rebasing. Empty on any error / no git.
      def dev_git_info(root)
        inside = git_output(root, "rev-parse", "--is-inside-work-tree").strip
        return { branch: "", git_root: nil, status: {} } unless inside == "true"

        branch = git_output(root, "rev-parse", "--abbrev-ref", "HEAD").strip
        top = git_output(root, "rev-parse", "--show-toplevel").strip
        git_root = top.empty? ? nil : top.tr("\\", "/").sub(%r{/+\z}, "")

        status = {}
        git_output(root, "status", "--porcelain", "-uall").each_line do |line|
          line = line.chomp
          next if line.length < 4
          code = line[0, 2].strip
          path = line[3..].to_s.strip
          if (idx = path.index(" -> ")) # rename/copy — keep destination
            path = path[(idx + 4)..]
          end
          next if path.nil? || path.empty?
          status[path] = code
        end
        { branch: branch, git_root: git_root, status: status }
      rescue StandardError
        { branch: "", git_root: nil, status: {} }
      end

      def files_list(env)
        # Response shape matches tina4-python / tina4-php 1:1 so the dev-admin
        # SPA works against every framework: each entry carries `is_dir`,
        # `has_children`, `git_status` and `size`; the payload carries `branch`.
        rel = query_param(env, "path") || "."
        root = File.expand_path(Dir.pwd)
        git = dev_git_info(root)

        # Missing/invalid paths return an empty-but-valid shape (not an error
        # body): the SPA restores expanded-folder state from localStorage and
        # non-existent folders would otherwise spam the console.
        target = begin
          safe_project_path(rel)
        rescue StandardError
          nil
        end
        unless target && File.directory?(target)
          return { path: rel, branch: git[:branch], entries: [], error: "not a directory" }
        end

        root_fwd = root.tr("\\", "/")
        cwd_in_git = ""
        if git[:git_root] && git[:git_root] != root_fwd && root_fwd.start_with?(git[:git_root])
          cwd_in_git = root_fwd[git[:git_root].length..].to_s.sub(%r{\A/+}, "")
          cwd_in_git += "/" unless cwd_in_git.empty?
        end

        entries = Dir.children(target).sort.filter_map do |name|
          next if dev_files_hidden?(name)
          full = File.join(target, name)
          entry_rel = full[root.length..].to_s.sub(%r{\A/+}, "").tr("\\", "/")
          # DEVADMIN-DEC-03: never surface secret material in the listing
          # (.pem/.key, id_rsa, secrets/, .git/). The dotfile filter above
          # already drops .env; this covers non-dotfile secrets too.
          next if secret_path?(entry_rel)
          is_dir = File.directory?(full)

          # git status for this entry (same mapping PHP/Python use)
          git_path = cwd_in_git + entry_rel
          label = "clean"
          if (code = git[:status][git_path])
            label = dev_git_status_label(code)
          elsif is_dir
            prefix = "#{git_path}/" # propagate dirty status from any child
            hit = git[:status].find { |gf, _| gf.start_with?(prefix) }
            label = (hit && hit[1] == "??") ? "untracked" : "modified" if hit
          end

          # has_children: does the dir contain anything visible?
          has_children = nil
          if is_dir
            has_children = begin
              Dir.children(full).any? { |c| !dev_files_hidden?(c) }
            rescue StandardError
              false
            end
          end

          {
            name: name,
            path: entry_rel,
            is_dir: is_dir,
            has_children: has_children,
            git_status: label,
            size: is_dir ? nil : (File.size(full) rescue 0)
          }
        end

        { path: rel, branch: git[:branch], entries: entries, count: entries.size }
      end

      # Map a relative path to a CodeMirror language string. IDENTICAL in
      # coverage to the Python master (tina4_python/dev_admin lang_map). The
      # dev-admin SPA reads the "language" field to pick its grammar.
      def dev_admin_language(rel)
        base = File.basename(rel.to_s).downcase
        return "dockerfile" if %w[dockerfile dockerfile.dev dockerfile.prod].include?(base)
        return "env" if base == ".env" || base == ".env.example"

        ext_map = {
          ".py" => "python", ".php" => "php", ".rb" => "ruby",
          ".ts" => "typescript", ".js" => "javascript", ".jsx" => "javascript",
          ".tsx" => "typescript", ".json" => "json", ".html" => "html",
          ".twig" => "html", ".css" => "css", ".scss" => "css",
          ".md" => "markdown", ".sql" => "sql", ".yaml" => "yaml",
          ".yml" => "yaml", ".toml" => "toml", ".xml" => "html",
          ".env" => "env",
          ".sh" => "shell", ".bash" => "shell",
          ".bat" => "shell", ".cmd" => "shell", ".ps1" => "shell",
          ".rs" => "rust", ".go" => "go", ".java" => "java",
          ".txt" => "text", ".csv" => "text", ".log" => "text",
          ".gemspec" => "ruby", ".rake" => "ruby",
          ".svg" => "svg"
        }
        ext_map.fetch(File.extname(base).downcase, "text")
      end

      # Validate and read one descriptor; never reopen a checked pathname.
      def read_project_bytes(target)
        flags = File::RDONLY
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        flags |= Tina4::SecretFile::OPEN_NONBLOCK
        File.open(target, flags) do |file|
          file.binmode
          info = file.stat
          raise ArgumentError, "Not a regular file" unless info.file?
          file.read || "".b
        end
      end

      def file_read_payload(rel)
        return { error: "path required" } if rel.nil? || rel.empty?
        # DEVADMIN-DEC-03: never serve secret material (.env, keys, secrets/).
        # The dispatch statuses this 403; the guard here keeps the helper safe
        # for any other caller too. The secret content never enters the payload.
        if secret_path?(rel) || resolved_secret?(rel)
          return { error: "Refused: secret file", path: rel.to_s, content: "", language: "text", bytes: 0 }
        end
        begin
          target = safe_project_path(rel)
          data = read_project_bytes(target)
          content = data.dup.force_encoding(Encoding::UTF_8).scrub
          { path: rel, content: content, bytes: data.bytesize, language: dev_admin_language(rel) }
        rescue => e
          { error: e.message }
        end
      end

      def file_raw_response(rel)
        return json_response({ error: "path required" }) if rel.nil? || rel.empty?
        # DEVADMIN-DEC-03: never serve secret material (.env, keys, secrets/).
        return json_response({ error: "Refused: secret file" }, 403) if secret_path?(rel) || resolved_secret?(rel)
        begin
          target = safe_project_path(rel)
          content = read_project_bytes(target)
          ct = case File.extname(target).downcase
               when ".css" then "text/css"
               when ".js"  then "application/javascript"
               when ".json" then "application/json"
               when ".html", ".htm" then "text/html"
               when ".png" then "image/png"
               when ".jpg", ".jpeg" then "image/jpeg"
               when ".gif" then "image/gif"
               when ".svg" then "image/svg+xml"
               else "text/plain; charset=utf-8"
               end
          [200, { "content-type" => ct }, [content]]
        rescue ArgumentError => e
          json_response({ error: e.message }, 403)
        rescue => e
          json_response({ error: e.message })
        end
      end

      def file_save(body)
        rel     = body["path"].to_s
        content = body["content"].to_s
        return { error: "path required" } if rel.empty?
        begin
          target = safe_project_path(rel)
          existed = File.exist?(target)
          FileUtils.mkdir_p(File.dirname(target))
          File.write(target, content, encoding: "utf-8")
          Tina4::Plan.record_action(existed ? "patched" : "created", rel) if defined?(Tina4::Plan)
          { saved: rel, bytes: content.bytesize }
        rescue => e
          { error: e.message }
        end
      end

      def file_rename(body)
        from = body["from"].to_s
        to   = body["to"].to_s
        return { error: "from/to required" } if from.empty? || to.empty?
        begin
          src = safe_project_path(from)
          dst = safe_project_path(to)
          return { error: "Source not found" } unless File.exist?(src)
          FileUtils.mkdir_p(File.dirname(dst))
          File.rename(src, dst)
          { renamed: { from: from, to: to } }
        rescue => e
          { error: e.message }
        end
      end

      def file_delete(body)
        rel = body["path"].to_s
        return { error: "path required" } if rel.empty?
        begin
          target = safe_project_path(rel)
          return { error: "Not found" } unless File.exist?(target)
          if File.directory?(target)
            FileUtils.rm_rf(target)
          else
            File.delete(target)
          end
          { deleted: rel }
        rescue => e
          { error: e.message }
        end
      end

      def deps_search(query)
        return { results: [], count: 0, error: "query required" } if query.to_s.strip.empty?
        begin
          uri = URI.parse("https://rubygems.org/api/v1/search.json?query=#{URI.encode_www_form_component(query)}")
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = 5
          http.read_timeout = 8
          resp = http.request(Net::HTTP::Get.new(uri))
          if resp.is_a?(Net::HTTPSuccess)
            gems = Tina4.parse_json(resp.body)
            results = gems.first(20).map do |g|
              { name: g["name"], version: g["version"], info: g["info"].to_s[0, 200] }
            end
            { results: results, count: results.size }
          else
            { results: [], count: 0, error: "rubygems returned #{resp.code}" }
          end
        rescue => e
          { results: [], count: 0, error: e.message }
        end
      end

      def deps_install(body)
        name = body["name"].to_s.strip
        return { ok: false, error: "name required" } if name.empty?
        version = body["version"].to_s.strip
        dev = [true, "true", 1, "1"].include?(body["dev"])
        gemfile = File.join(Dir.pwd, "Gemfile")
        return { ok: false, error: "No Gemfile at project root" } unless File.exist?(gemfile)

        # Prefer `bundle add` — it updates the Gemfile AND installs the gem, so a
        # dev dep is deployed (not just recorded). Fall back to appending to the
        # Gemfile when bundler isn't available.
        if Tina4::ExecutablePath.find("bundle")
          cmd = ["bundle", "add", name]
          cmd += ["--version", version] unless version.empty?
          cmd += ["--group", "development"] if dev
          # Argument vector through `ruby -S bundle` (never bundle.bat, never a
          # shell string): the name and version reach bundler as data on every
          # platform, cmd.exe never re-parses them.
          out, status = Open3.capture2e(RbConfig.ruby, "-S", *cmd, chdir: Dir.pwd)
          return { ok: true, gem: name, output: out.strip } if status.success?
          return { ok: false, error: out.strip }
        end

        content = File.read(gemfile)
        if content.include?("gem \"#{name}\"") || content.include?("gem '#{name}'")
          return { ok: true, gem: name, note: "already in Gemfile" }
        end
        entry = dev ? "\ngroup :development do\n  gem \"#{name}\"\nend\n" : "\ngem \"#{name}\"\n"
        File.open(gemfile, "a") { |f| f.write(entry) }
        { ok: true, gem: name, note: "added to Gemfile; run `bundle install`" }
      end

      # stdout of `git <args>` run IN *dir*; "" when git fails or is absent.
      # An argument vector with chdir:, never a shell string: a Ruby backtick
      # runs cmd.exe on Windows, which has no /dev/null (so `2>/dev/null` made
      # every one of these calls fail there) and does not honour the POSIX
      # quoting Shellwords produces.
      def git_output(dir, *args)
        out, _err, status = Open3.capture3("git", *args, chdir: dir)
        status.success? ? out : ""
      rescue SystemCallError
        ""
      end

      def git_status_payload
        begin
          root = Dir.pwd
          inside = git_output(root, "rev-parse", "--is-inside-work-tree").strip
          return { error: "Not a git repository" } if inside != "true"
          branch = git_output(root, "branch", "--show-current").strip
          status = git_output(root, "status", "--porcelain").strip.split("\n").reject(&:empty?)
          recent = git_output(root, "log", "--oneline", "-5").strip.split("\n").reject(&:empty?)
          { branch: branch, status: status, recent_commits: recent }
        rescue => e
          { error: "git unavailable: #{e.message}" }
        end
      end

      # Gate an MCP surface. Yields to the handler block only for an authorised
      # caller. Returns:
      #   nil            — capability off (route behaves as unmounted → 404, no
      #                    "MCP exists" info leak; matches PHP not mounting it)
      #   mcp_forbidden  — capability on but this caller is denied (explicit 404)
      #   block result   — authorised caller proceeds
      def with_mcp_gate(env)
        return nil unless Tina4.mcp_enabled?
        return mcp_forbidden unless mcp_request_allowed?(env)

        yield
      end

      # 404 payload for a disallowed MCP request (parity with Python/PHP).
      def mcp_forbidden
        [404, { "content-type" => "application/json; charset=utf-8" },
         [JSON.generate({ "error" => "MCP forbidden" })]]
      end

      # Per-request MCP authorisation using the RAW socket peer.
      #
      # Reads env["REMOTE_ADDR"] (never X-Forwarded-For — spoofable) and the
      # token, then delegates to Tina4.request_allowed?. Loopback is always
      # allowed; a remote caller needs TINA4_MCP_REMOTE=true plus a valid
      # token. Mirrors the Python dev_admin _mcp_request_allowed.
      def mcp_request_allowed?(env)
        remote_ip = (env["REMOTE_ADDR"] || "").to_s
        Tina4.request_allowed?(remote_ip, has_valid_token: mcp_token_ok?(env))
      end

      # Whether the request carried a token matching TINA4_MCP_TOKEN.
      #
      # Token transports (in order): Authorization: Bearer, X-MCP-Token.
      # MCP transport retains its accepted API_KEY fallback; dedicated dev access does not.
      # With no configured token this returns false, so a
      # remote caller can never present a "valid" token by accident.
      def mcp_token_ok?(env, dedicated: false)
        # Dedicated non-MCP access never falls back to the application API key.
        expected = ENV["TINA4_MCP_TOKEN"]
        expected = ENV["TINA4_API_KEY"] if !dedicated && (expected.nil? || expected.empty?)
        return false if expected.nil? || expected.empty?

        provided = ""
        auth = (env["HTTP_AUTHORIZATION"] || "").to_s
        provided = auth[7..].to_s.strip if auth.downcase.start_with?("bearer ")
        provided = (env["HTTP_X_MCP_TOKEN"] || "").to_s if provided.empty?
        provided = (env["HTTP_X_API_KEY"] || "").to_s if !dedicated && provided.empty?
        return false if provided.empty?

        secure_equal?(expected.to_s, provided)
      end

      # Constant-time string comparison (length check first so the
      # fixed-length compare never raises on a mismatch).
      def secure_equal?(expected, provided)
        return false unless expected.bytesize == provided.bytesize

        OpenSSL.fixed_length_secure_compare(expected, provided)
      rescue StandardError
        # Fallback for very old OpenSSL without fixed_length_secure_compare.
        res = 0
        expected.bytes.zip(provided.bytes) { |a, b| res |= (a ^ b.to_i) }
        res.zero?
      end

      # ── Dev-admin mutation security (feature 127, DEVADMIN-DEC-01/02/03) ──
      # The dashboard writes files, runs SQL and installs gems, so it must
      # assume the developer ALSO browses the web. Two fail-closed gates guard
      # every /__dev request, and a secret denylist guards the file-read surface.
      # Mirrors tina4_python/dev_admin _dev_same_origin_ok / _dev_mutation_denial
      # / _is_secret_path.
      DEV_SAFE_METHODS = %w[GET HEAD OPTIONS].freeze
      # The MCP surface carries its own richer loopback+token gate
      # (with_mcp_gate -> 404), so the REST loopback arm skips these prefixes and
      # lets the MCP gate govern (keeps a disallowed mcp/call a 404, not a 403).
      DEV_MCP_PREFIXES = ["/__dev/api/mcp", "/__dev/mcp"].freeze

      # Static dev-toolbar assets that carry no secrets and expose no actions, so
      # the peer gate does not cover them: wherever the toolbar is injected its
      # stylesheet and script must load (issue #279). Host + same-origin still apply.
      DEV_PUBLIC_ASSETS = ["/__dev/toolbar.css", "/__dev/toolbar.js"].freeze
      # Private-key / credential basenames the file endpoints must never serve.
      DEV_SECRET_BASENAMES = %w[.env .envrc id_rsa id_dsa id_ecdsa id_ed25519].freeze
      DEV_SECRET_SUFFIXES = %w[.pem .key .pfx .p12 .keystore .jks].freeze

      # DEVADMIN-DEC-01: fail-closed same-origin check for a dev-admin mutation.
      #
      # A drive-by CSRF is a BROWSER cross-origin request, and a modern browser
      # always sends Sec-Fetch-Site (and any browser sends Origin on a
      # cross-origin POST), so:
      #   - Sec-Fetch-Site present -> trust the browser's own classification
      #     (cross-site and same-site refused; same-origin / none allowed).
      #   - Origin present -> always require matching scheme, host and port.
      #   - else neither -> not a browser cross-origin request at all (curl, a
      #     test client, a server-side caller); it cannot be a drive-by, so it
      #     is allowed here and the loopback gate still constrains the peer.
      def dev_same_origin_ok?(env)
        sfs = (env["HTTP_SEC_FETCH_SITE"] || "").strip.downcase
        # ADR-0082: same-site is a different origin (a sibling subdomain).
        return false unless sfs.empty? || %w[same-origin none].include?(sfs)

        origin = (env["HTTP_ORIGIN"] || "").strip
        unless origin.empty?
          host = (env["HTTP_HOST"] || "").strip
          begin
            given = URI.parse(origin)
            scheme = Tina4::Request.secure_scheme?(env) ? "https" : "http"
            expected = URI.parse("#{scheme}://#{host}")
            return !host.empty? && given.scheme == expected.scheme &&
              given.host&.downcase == expected.host&.downcase && given.port == expected.port &&
              given.userinfo.nil? && given.query.nil? && given.fragment.nil? && [nil, "", "/"].include?(given.path)
          rescue URI::InvalidURIError
            return false
          end
        end
        true
      end

      # Return a 403 Rack triple to REFUSE a dev-admin write, or nil to allow.
      #
      # Independent fail-closed boundaries on every /__dev request:
      #   DEC-01  same-origin (all writes, incl. mcp/call) - drive-by CSRF.
      #   DEC-02  loopback peer (all writes EXCEPT the MCP surface, which carries
      #           its own gate) - a network-exposed debug box.
      # Uses the RAW socket peer (env["REMOTE_ADDR"]), never X-Forwarded-For.
      def dev_mutation_denial(env)
        path = (env["PATH_INFO"] || "").to_s
        return nil unless path.start_with?("/__dev")

        # Tokens never bypass the Host and Origin boundaries.
        return dev_refused("dev-admin: refused (host not allowed)") unless dev_host_allowed?(env)
        return dev_refused("dev-admin: refused (cross-origin request)") unless dev_same_origin_ok?(env)

        # The static toolbar assets are exempt from the peer gate (#279): they
        # carry no secrets and the toolbar needs them wherever it is injected.
        # Host + same-origin above still apply.
        return nil if DEV_PUBLIC_ASSETS.include?(path)

        unless path.start_with?(*DEV_MCP_PREFIXES)
          remote_ip = (env["REMOTE_ADDR"] || "").to_s
          unless dev_peer_allowed?(remote_ip) || mcp_token_ok?(env, dedicated: true)
            return dev_refused("dev-admin: refused (non-loopback peer)")
          end
        end
        nil
      end

      # ADR-0082: the Host header must name the loopback machine or the
      # configured TINA4_HOST, so a rebound DNS name cannot reach /__dev. A
      # missing Host is not a browser request; the peer gate governs it.
      def dev_host_allowed?(env)
        host = (env["HTTP_HOST"] || "").to_s.strip.downcase
        return true if host.empty?

        name = if host.start_with?("[")
                 host.include?("]") ? host[1...host.index("]")] : host
               elsif host.count(":") == 1
                 host.split(":", 2).first
               else
                 host
               end
        allowed = %w[localhost 127.0.0.1 ::1]
        configured = ENV["TINA4_HOST"].to_s.strip.downcase.delete("[]")
        allowed << configured unless configured.empty?
        allowed.include?(name)
      end
      public :dev_host_allowed?

      # True when raw peer +ip+ falls inside +entry+ (a bare IP or a CIDR). IPv4
      # and IPv6; an IPv4-mapped IPv6 peer (::ffff:a.b.c.d) is matched as IPv4.
      def ip_in_cidr?(ip, entry)
        ip = ip.to_s.strip
        ip = ip[7..] if ip.downcase.start_with?("::ffff:") # mapped -> compare as IPv4
        net = IPAddr.new(entry.to_s.strip)
        addr = IPAddr.new(ip)
        return false unless net.family == addr.family # v4 peer never matches a v6 CIDR
        net.include?(addr)
      rescue IPAddr::Error, ArgumentError
        false
      end
      public :ip_in_cidr?

      # True when the RAW socket peer may reach /__dev: loopback always, plus any
      # IP/CIDR in TINA4_DEV_ALLOWED_PEERS (comma-separated, opt-in, default none).
      # Reads the real socket peer ONLY, never a forwarded header, so it cannot be
      # spoofed by X-Forwarded-For. The documented way to reach the dev dashboard
      # from a Docker dev box, where requests arrive from the container-network
      # gateway rather than loopback (issue #279).
      def dev_peer_allowed?(remote_ip)
        return true if Tina4.is_loopback?(remote_ip)

        configured = ENV["TINA4_DEV_ALLOWED_PEERS"].to_s.strip
        return false if configured.empty?

        configured.split(",").any? { |entry| !entry.strip.empty? && ip_in_cidr?(remote_ip, entry) }
      end
      public :dev_peer_allowed?

      # True when the toolbar may be injected for this viewer - the Host allow-list
      # and the raw-peer gate both pass. A viewer the /__dev gate would refuse gets
      # NO toolbar markup, so its stylesheet and script are never requested only to
      # 403 (issue #279).
      def dev_toolbar_allowed?(env)
        return false unless dev_host_allowed?(env)

        dev_peer_allowed?((env["REMOTE_ADDR"] || "").to_s)
      end
      public :dev_toolbar_allowed?

      def dev_refused(message)
        [403, { "content-type" => "application/json; charset=utf-8" },
         [JSON.generate({ "ok" => false, "error" => message })]]
      end

      # DEVADMIN-DEC-03: true when +rel+ names secret material the file endpoints
      # must never serve - .env / .env.* (the .env.example template is allowed),
      # anything under .git/ or secrets/, and private-key material.
      # A file operation refused for leaving the project answers 403 (parity
      # with Python); other failures keep their 200 + error body.
      def file_op_response(payload)
        json_response(payload, payload[:error].to_s.include?("escapes project") ? 403 : 200)
      end

      # ADR-0082: the secret denylist judged on the RESOLVED path, so ".env/.",
      # ".env/x/.." or a symlink to .env cannot slip past the raw-string check.
      def resolved_secret?(rel)
        secret_path?(project_relative(safe_project_path(rel)))
      rescue ArgumentError
        false
      end

      def secret_path?(rel)
        norm = rel.to_s.tr("\\", "/").gsub(%r{\A/+|/+\z}, "").downcase
        return false if norm.empty?

        parts = norm.split("/")
        return true if parts.any? { |p| p == ".git" || p == "secrets" }

        base = parts.last
        return false if base == ".env.example"
        return true if base == ".env" || base.start_with?(".env.")
        return true if DEV_SECRET_BASENAMES.include?(base)

        base.end_with?(*DEV_SECRET_SUFFIXES)
      end

      def mcp_tools_list
        return { tools: [], count: 0 } unless defined?(Tina4::McpServer)
        server = Tina4._default_mcp_server
        list = server.tools.values.map do |t|
          { name: t["name"], description: t["description"], schema: t["inputSchema"] }
        end
        { tools: list, count: list.size }
      end

      def mcp_tool_call(body)
        tool_name = body["name"].to_s
        args      = body["arguments"] || {}
        return { error: "tool name required" } if tool_name.empty?
        return { error: "MCP not loaded" } unless defined?(Tina4::McpServer)
        server = Tina4._default_mcp_server
        payload = JSON.generate({
          "jsonrpc" => "2.0",
          "id"      => 1,
          "method"  => "tools/call",
          "params"  => { "name" => tool_name, "arguments" => args }
        })
        raw = server.handle_message(payload)
        return {} if raw.nil? || raw.empty?
        Tina4.parse_json(raw)
      end

      # Native MCP JSON-RPC endpoint (POST /__dev/mcp[/message]). Real MCP
      # clients POST a JSON-RPC 2.0 request; we hand the parsed body straight
      # to the default server's dispatch_http and echo the response. A
      # notification (no id) yields an empty 202 Accepted (the MCP Streamable
      # HTTP contract), mirroring the Python master, PHP and Node.
      # Streamable HTTP POST /__dev/mcp — the current MCP transport. initialize
      # issues an Mcp-Session-Id; an unknown session on a non-initialize request
      # is a 404; a notification is 202; anything else answers inline (200).
      def mcp_streamable(env)
        server = Tina4._default_mcp_server
        out = server.dispatch_http(read_json_body(env) || {}, mcp_session_id(env))
        mcp_triple(out)
      end

      # Legacy HTTP+SSE POST /__dev/mcp/message — inline, session-lenient.
      def mcp_legacy_message(env)
        server = Tina4._default_mcp_server
        out = server.dispatch_http(read_json_body(env) || {}, "")
        mcp_triple(out)
      end

      # DELETE /__dev/mcp — terminate the session (Streamable HTTP spec).
      def mcp_delete(env)
        Tina4._default_mcp_server.close_session(mcp_session_id(env))
        [204, {}, []]
      end

      # GET /__dev/mcp — a server->client stream we do not open here.
      def mcp_get_405
        [405,
         { "allow" => "POST, DELETE", "content-type" => "application/json; charset=utf-8" },
         [McpProtocol.encode_error(nil, McpProtocol::INVALID_REQUEST, "Method Not Allowed")]]
      end

      # Read the Mcp-Session-Id request header (Rack: HTTP_MCP_SESSION_ID).
      def mcp_session_id(env)
        (env["HTTP_MCP_SESSION_ID"] || "").to_s
      end

      # Turn a dispatch_http result hash into a Rack [status, headers, body].
      def mcp_triple(out)
        headers = { "content-type" => "application/json; charset=utf-8" }.merge(out[:headers] || {})
        body = out[:body].to_s
        [out[:status], headers, body.empty? ? [] : [body]]
      end

      # SSE handshake (GET /__dev/mcp/sse). Tells the client where to POST
      # JSON-RPC messages via the standard `endpoint` event, then the client
      # switches to POST /__dev/mcp/message. Body + content-type match Python.
      def mcp_sse_handshake
        body = "event: endpoint\ndata: /__dev/mcp/message\n\n"
        [200, { "content-type" => "text/event-stream" }, [body]]
      end

      def scaffold_templates
        # Expose built-in scaffold targets for the dev-admin UI.
        { templates: [
          { id: "route",      label: "Route file",           target: "src/routes" },
          { id: "model",      label: "ORM model",            target: "src/orm" },
          { id: "migration",  label: "SQL migration",        target: "migrations" },
          { id: "middleware", label: "Middleware class",     target: "src/app" }
        ] }
      end

      # scaffold_run — shells to `exe/tina4ruby generate <kind> <name>` so the
      # dev-admin endpoint emits the ADR-0063 resolution envelope through the
      # SAME code path the CLI + MCP go through, instead of the old inline
      # File.write branches that skipped every marker + envelope. Mirrors PHP
      # (Tina4/DevAdmin.php:2506-2520, shell_exec 'php bin/tina4php generate ...')
      # and Node (packages/core/src/devAdmin.ts:handleScaffoldRun, execFileSync
      # 'npx tina4nodejs generate ...'). The captured stdout+stderr is returned
      # as `output`, matching PHP/Node's shape.
      #
      # ADR-0063: the four resolution-aware verbs (route / model / migration /
      # middleware) are the whitelist here — the same set the CLI declares in
      # cli.rb's `resolution_aware`. An unknown kind returns {ok:false,error}
      # instead of shelling to the CLI with an invalid subcommand.
      SCAFFOLD_ALLOWED_KINDS = %w[route model migration middleware].freeze

      def scaffold_run(body)
        require "open3"

        kind = body["kind"].to_s.strip.downcase
        name = body["name"].to_s.strip

        return { ok: false, error: "kind + name required" } if kind.empty? || name.empty?
        unless SCAFFOLD_ALLOWED_KINDS.include?(kind)
          return { ok: false, error: "unknown kind: #{kind}" }
        end
        # Same name validation the PHP + Node dev-admin endpoints apply —
        # keeps a shell-metacharacter payload out of the generator arg.
        unless name =~ /\A[A-Za-z][\w]*\z/
          return { ok: false, error: "name must match [A-Za-z][A-Za-z0-9_]*" }
        end

        project = Dir.pwd
        exe = File.join(project, "exe", "tina4ruby")

        stdout, stderr, status = Open3.capture3(
          RbConfig.ruby, exe, "generate", kind, name,
          chdir: project
        )

        ok = status.exitstatus == 0
        {
          ok: ok,
          kind: kind,
          name: name,
          output: stdout.to_s + stderr.to_s,
          error: (ok ? nil : (stderr.to_s.strip.empty? ? "generate exited #{status.exitstatus}" : stderr.to_s.strip))
        }.compact
      end

      # ── Live Docs (Live API RAG) ─────────────────────────────────

      def docs_search_payload(env)
        q = (query_param(env, "q") || "").to_s
        k = (query_param(env, "k") || "5").to_i
        source = (query_param(env, "source") || "all").to_s
        include_private = %w[1 true yes].include?((query_param(env, "include_private") || "").to_s.downcase)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        results = Tina4::Docs.cached(Dir.pwd).search(
          q, k: k, source: source, include_private: include_private
        )
        took_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0).round(2)
        { ok: true, query: q, results: results, took_ms: took_ms }
      end

      def docs_class_payload(name)
        spec = Tina4::Docs.cached(Dir.pwd).class_spec(name.to_s)
        return { ok: false, error: "class not found: #{name}" } if spec.nil?
        { ok: true, class: spec }
      end

      def docs_method_payload(class_fqn, name)
        spec = Tina4::Docs.cached(Dir.pwd).method_spec(class_fqn.to_s, name.to_s)
        return { ok: false, error: "method not found: #{class_fqn}##{name}" } if spec.nil?
        { ok: true, method: spec }
      end

      def docs_index_payload(source)
        idx = Tina4::Docs.cached(Dir.pwd).index
        idx = idx.select { |e| e[:source] == source } if source && %w[framework user vendor].include?(source.to_s)
        { ok: true, count: idx.size, entries: idx }
      end

      def docs_well_known_payload
        {
          ok: true,
          service: "tina4-live-docs",
          version: Tina4::VERSION,
          framework: "tina4-ruby",
          endpoints: {
            search: "/__dev/api/docs/search?q=<query>&k=<int>&source=<framework|user|all>&include_private=<bool>",
            class:  "/__dev/api/docs/class?name=<fqn>",
            method: "/__dev/api/docs/method?class=<fqn>&name=<method>",
            index:  "/__dev/api/docs/index?source=<framework|user|all>",
          },
          mcp: { url: "/__dev/api/mcp", tools: %w[api_search api_class api_method] },
          spec: "https://tina4.com — Live API RAG plan/v3/22-LIVE-API-RAG.md",
        }
      end
    end
  end
end
