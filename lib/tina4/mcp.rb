# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Tina4 MCP Server -- Model Context Protocol for AI tool integration.
#
# Built-in MCP server for dev tools + developer API for custom MCP servers.
#
# Usage (developer):
#
#     mcp = Tina4::McpServer.new("/my-mcp", name: "My App Tools")
#
#     Tina4.mcp_tool("lookup_invoice", description: "Find invoice by number", server: mcp) do |invoice_no:|
#       db.fetch_one("SELECT * FROM invoices WHERE invoice_no = ?", [invoice_no])
#     end
#
#     Tina4.mcp_resource("app://schema", description: "Database schema", server: mcp) do
#       db.tables
#     end
#
# Built-in dev tools auto-register when TINA4_DEBUG=true and running on localhost.

require "json"
require "socket"
require "fileutils"
require "open3"
require "securerandom"
require_relative "parse_json"

module Tina4
  # ── JSON-RPC 2.0 codec ────────────────────────────────────────────
  module McpProtocol
    # Standard JSON-RPC 2.0 error codes
    PARSE_ERROR       = -32_700
    INVALID_REQUEST   = -32_600
    METHOD_NOT_FOUND  = -32_601
    INVALID_PARAMS    = -32_602
    INTERNAL_ERROR    = -32_603

    # Encode a successful JSON-RPC 2.0 response.
    def self.encode_response(request_id, result)
      JSON.generate({
        "jsonrpc" => "2.0",
        "id"      => request_id,
        "result"  => result
      })
    end

    # Encode a JSON-RPC 2.0 error response.
    def self.encode_error(request_id, code, message, data = nil)
      error = { "code" => code, "message" => message }
      error["data"] = data unless data.nil?
      JSON.generate({
        "jsonrpc" => "2.0",
        "id"      => request_id,
        "error"   => error
      })
    end

    # Encode a JSON-RPC 2.0 notification (no id).
    def self.encode_notification(method, params = nil)
      msg = { "jsonrpc" => "2.0", "method" => method }
      msg["params"] = params unless params.nil?
      JSON.generate(msg)
    end

    # Decode a JSON-RPC 2.0 request.
    #
    # @return [Array<(String, Hash, Object)>] method, params, request_id
    # @raise [ArgumentError] if the message is malformed
    def self.decode_request(data)
      case data
      when String
        begin
          msg = Tina4.parse_json(data)
        rescue JSON::ParserError => e
          raise ArgumentError, "Invalid JSON: #{e.message}"
        end
      when Hash
        msg = data
      else
        raise ArgumentError, "Message must be a String or Hash"
      end

      raise ArgumentError, "Message must be a JSON object" unless msg.is_a?(Hash)
      raise ArgumentError, "Missing or invalid jsonrpc version" unless msg["jsonrpc"] == "2.0"

      method = msg["method"]
      raise ArgumentError, "Missing or invalid method" if method.nil? || !method.is_a?(String) || method.empty?

      params     = msg.fetch("params", {})
      request_id = msg["id"] # nil for notifications

      [method, params, request_id]
    end
  end

  # ── Type mapping ──────────────────────────────────────────────────
  TYPE_MAP = {
    "String"    => "string",
    "Integer"   => "integer",
    "Float"     => "number",
    "Numeric"   => "number",
    "TrueClass" => "boolean",
    "FalseClass"=> "boolean",
    "Array"     => "array",
    "Hash"      => "object"
  }.freeze

  # Extract JSON Schema input schema from a Ruby method's parameters.
  def self.schema_from_method(method_obj)
    properties = {}
    required   = []

    method_obj.parameters.each do |kind, name|
      next if name == :self
      name_s = name.to_s

      # Default type is "string" -- Ruby doesn't have inline type annotations
      prop = { "type" => "string" }

      case kind
      when :req, :keyreq
        required << name_s
      when :opt, :key
        # Has a default -- we cannot inspect the default value easily in Ruby,
        # so we just mark it as optional (no "default" key)
      end

      properties[name_s] = prop
    end

    schema = { "type" => "object", "properties" => properties }
    schema["required"] = required unless required.empty?
    schema
  end

  # Readable name for one attached route middleware (class, instance, string
  # spec or lambda) -- what route_list reports under "middleware".
  def self.middleware_label(attached)
    case attached
    when ::String then attached
    when ::Module then attached.name || attached.inspect
    when ::Proc, ::Method then "proc"
    else attached.class.name || attached.inspect
    end
  end

  # Informational only — whether the CONFIGURED host looks local.
  #
  # NOT the security gate. This reads TINA4_HOST_NAME (the configured bind
  # address), which on a 0.0.0.0 bind looks "local" while still accepting
  # remote clients. Trust decisions use {request_allowed?} with the RAW
  # socket peer instead. Kept for diagnostics / back-compat.
  def self.is_localhost?
    host = ENV.fetch("TINA4_HOST_NAME", "localhost:7145").split(":").first
    ["localhost", "127.0.0.1", "0.0.0.0", "::1", ""].include?(host)
  end

  # Whether an address is a loopback (in-process / same-host) peer.
  #
  # Operates on the RAW socket peer, never X-Forwarded-For. Empty means an
  # in-process / synthetic request (no socket) and is trusted. The `::ffff:`
  # IPv4-mapped prefix is stripped. NOTE: 0.0.0.0 is a BIND address, never a
  # client address, so it is deliberately NOT loopback.
  #
  # Python master parity: tina4_python.mcp.is_loopback.
  def self.is_loopback?(ip)
    # An empty or missing peer is UNKNOWN and is not loopback: a runtime path
    # that lost its socket address must fail closed (ADR-0079 s4).
    return false if ip.nil? || ip.to_s.empty?

    addr = ip.to_s.strip.downcase
    addr = addr[7..] if addr.start_with?("::ffff:")
    addr == "::1" || addr == "localhost" || addr.start_with?("127.")
  end

  # Capability gate — whether the MCP subsystem may run at all.
  #
  # Pure capability, host-INDEPENDENT (Python master parity):
  #   1. TINA4_MCP set explicitly → use it (sysadmin override, any host).
  #   2. Else TINA4_DEBUG truthy → MCP is a capability of this deployment.
  #   3. Otherwise off.
  #
  # This NO LONGER consults the host. A debug box bound to 0.0.0.0 still "has"
  # the capability, but {request_allowed?} is what decides whether a given
  # CALLER may use it — loopback always, remote only with an explicit opt-in
  # plus a valid token. Splitting capability from per-request authorisation
  # closes the hole where a 0.0.0.0 bind auto-exposed DB/file tools to remote
  # unauthenticated callers (pre-3.13.40 is_localhost? treated 0.0.0.0 local).
  def self.mcp_enabled?
    explicit = ENV["TINA4_MCP"]
    if explicit && !explicit.empty?
      return truthy?(explicit)
    end

    truthy?(ENV["TINA4_DEBUG"])
  end

  # Per-request authorisation — whether THIS caller may use MCP.
  #
  # @param remote_ip [String] raw socket peer (env["REMOTE_ADDR"]), never XFF.
  # @param has_valid_token [Boolean] true when the request carried a token
  #   matching TINA4_MCP_TOKEN.
  #
  # Rules (Python master parity, tina4_python.mcp.is_request_allowed):
  #   - Capability off ({mcp_enabled?} false) → deny.
  #   - Loopback peer → allow.
  #   - Remote peer → only when TINA4_MCP_REMOTE is truthy AND a valid token
  #     was presented. No configured token ⇒ remote can never pass.
  def self.request_allowed?(remote_ip, has_valid_token: false)
    return false unless mcp_enabled?
    return true if is_loopback?(remote_ip)

    truthy?(ENV["TINA4_MCP_REMOTE"]) && has_valid_token
  end

  # `truthy?` above is Tina4.truthy? (lib/tina4.rb) -> Tina4::Env.is_truthy.
  # This file used to define its OWN Tina4.truthy? here. Both defined the same
  # method on the same module, and because mcp.rb is required BEFORE the
  # definition in tina4.rb, this one was silently overwritten - dead code
  # sitting on the MCP remote-access gate. It only ever looked correct because
  # the two copies happened to hold the same table.

  # Resolve the dedicated MCP port. Defaults to (server port + 2000) — keeps
  # MCP tooling reachable on a stable, predictable channel separate from the
  # main HTTP port and the AI test port (port + 1000).
  def self.mcp_port
    explicit = ENV["TINA4_MCP_PORT"]
    return explicit.to_i if explicit && !explicit.empty? && explicit.to_i > 0

    base_port = (ENV["TINA4_PORT"] || ENV["PORT"] || "7147").to_i
    base_port + 2000
  end

  # ── McpServer ─────────────────────────────────────────────────────
  class McpServer
    # MCP protocol versions this server can speak, newest first. The 2025-*
    # versions are the Streamable HTTP era; 2024-11-05 is the legacy HTTP+SSE
    # transport we still accept for older clients (Claude Desktop et al.).
    SUPPORTED_PROTOCOL_VERSIONS = %w[2025-06-18 2025-03-26 2024-11-05].freeze
    LATEST_PROTOCOL_VERSION = SUPPORTED_PROTOCOL_VERSIONS.first

    attr_reader :path, :name, :version

    # Class-level registry of all MCP server instances
    @instances = []
    class << self
      attr_reader :instances
    end

    def initialize(path, name: "Tina4 MCP", version: "1.0.0")
      @path        = path.chomp("/")
      @name        = name
      @version     = version
      @tools       = {}
      @resources   = {}
      @initialized = false
      # Streamable HTTP sessions: id => opened-at epoch. `initialize` mints one
      # (returned in the Mcp-Session-Id header); a request bearing an unknown id
      # gets a 404 so the client re-initializes.
      @sessions    = {}
      self.class.instances << self
    end

    # Register a tool callable.
    #
    # @param name [String]
    # @param handler [Method, Proc, #call] the callable
    # @param description [String]
    # @param schema [Hash, nil] override auto-detected schema
    def register_tool(name, handler, description = "", schema = nil)
      schema ||= Tina4.schema_from_method(handler)
      @tools[name] = {
        "name"        => name,
        "description" => description.empty? ? name : description,
        "inputSchema" => schema,
        "handler"     => handler
      }
    end

    # Register a resource URI.
    def register_resource(uri, handler, description = "", mime_type = "application/json")
      @resources[uri] = {
        "uri"         => uri,
        "name"        => description.empty? ? uri : description,
        "description" => description.empty? ? uri : description,
        "mimeType"    => mime_type,
        "handler"     => handler
      }
    end

    # Process an incoming JSON-RPC message and return the response string.
    def handle_message(raw_data)
      begin
        method, params, request_id = McpProtocol.decode_request(raw_data)
      rescue ArgumentError => e
        return McpProtocol.encode_error(nil, McpProtocol::PARSE_ERROR, e.message)
      end

      handler_method = {
        "initialize"                 => :_handle_initialize,
        "notifications/initialized"  => :_handle_initialized,
        "tools/list"                 => :_handle_tools_list,
        "tools/call"                 => :_handle_tools_call,
        "resources/list"             => :_handle_resources_list,
        "resources/read"             => :_handle_resources_read,
        "ping"                       => :_handle_ping
      }[method]

      if handler_method.nil?
        return McpProtocol.encode_error(request_id, McpProtocol::METHOD_NOT_FOUND, "Method not found: #{method}")
      end

      begin
        result = send(handler_method, params)
        return "" if request_id.nil? # Notification -- no response
        McpProtocol.encode_response(request_id, result)
      rescue => e
        McpProtocol.encode_error(request_id, McpProtocol::INTERNAL_ERROR, e.message)
      end
    end

    # ── Streamable HTTP transport ─────────────────────────────────────
    # Session lifecycle + protocol negotiation shared by every transport
    # entry point so the wire behaviour is identical across all 4 frameworks.

    # Mint a new session id and remember it. Called on `initialize`.
    def open_session
      sid = SecureRandom.hex(16)
      @sessions[sid] = Time.now.to_f
      sid
    end

    # True when +session_id+ was issued by this server and is still open.
    def is_valid_session(session_id)
      !session_id.to_s.empty? && @sessions.key?(session_id)
    end

    # Forget a session (client DELETE or SSE stream close). Returns true when a
    # live session was actually removed.
    def close_session(session_id)
      !@sessions.delete(session_id).nil?
    end

    # Pick the protocol version to run on. Echo the client's requested version
    # when we support it (proper negotiation), else fall back to the newest
    # version we speak so an unversioned/old client still connects.
    def negotiate_protocol_version(requested)
      return requested if SUPPORTED_PROTOCOL_VERSIONS.include?(requested)

      LATEST_PROTOCOL_VERSION
    end

    # Transport-agnostic Streamable HTTP POST handler. Every transport calls
    # this so the wire behaviour stays identical:
    #   - `initialize` mints a session id, returned in the Mcp-Session-Id header.
    #   - a non-initialize request carrying an unknown session id is a 404
    #     (JSON-RPC error) so the client knows to re-initialize.
    #   - a notification / response-only POST (no id) yields 202 with an empty
    #     body.
    #   - anything else returns 200 with the JSON-RPC response as
    #     application/json (the MCP Streamable HTTP spec permits a POST that
    #     resolves to a single response to answer inline).
    # Returns { status:, headers:, body: }.
    def dispatch_http(raw_data, session_id = "")
      is_init = peek_method(raw_data) == "initialize"
      if !is_init && !session_id.to_s.empty? && !is_valid_session(session_id)
        return {
          status: 404,
          headers: {},
          body: McpProtocol.encode_error(nil, McpProtocol::INVALID_REQUEST, "session not found")
        }
      end

      body = handle_message(raw_data)
      headers = {}
      headers["Mcp-Session-Id"] = open_session if is_init
      return { status: 202, headers: headers, body: "" } if body.nil? || body.empty?

      { status: 200, headers: headers, body: body }
    end

    # Register HTTP routes for this MCP server on the Tina4 router. Custom
    # (developer-created) MCP servers use this; the built-in dev server mounts
    # the same transport via DevAdmin's dispatcher.
    def register_routes(router = nil)
      server    = self
      base_path = @path
      msg_path  = "#{@path}/message"
      sse_path  = "#{@path}/sse"

      # Streamable HTTP (current transport) — single POST endpoint.
      Tina4::Router.post(base_path) do |request, response|
        out = server.dispatch_http(request.body, (request.header("mcp-session-id") || "").to_s)
        out[:headers].each { |k, v| response.header(k, v) }
        response.call(out[:body], out[:status], "application/json")
      end

      # DELETE terminates the session (Streamable HTTP spec).
      Tina4::Router.delete(base_path) do |request, response|
        server.close_session((request.header("mcp-session-id") || "").to_s)
        response.call("", 204)
      end

      # GET on the endpoint is a server->client stream we do not open here.
      Tina4::Router.get(base_path) do |_request, response|
        response.header("allow", "POST, DELETE")
        response.call({ "error" => "Method Not Allowed" }, 405, "application/json")
      end

      # Legacy HTTP+SSE POST target — inline, session-lenient.
      Tina4::Router.post(msg_path) do |request, response|
        out = server.dispatch_http(request.body, "")
        out[:headers].each { |k, v| response.header(k, v) }
        response.call(out[:body], out[:status], "application/json")
      end

      # Legacy HTTP+SSE handshake — one-shot endpoint event.
      Tina4::Router.get(sse_path) do |request, response|
        endpoint_url = "#{request.url.sub(%r{/sse\z}, "")}/message"
        sse_data = "event: endpoint\ndata: #{endpoint_url}\n\n"
        response.call(sse_data, 200, "text/event-stream")
      end
    end

    # Write/update .claude/settings.json with this MCP server config.
    def write_claude_config(port = 7145)
      config_dir = File.join(Dir.pwd, ".claude")
      FileUtils.mkdir_p(config_dir)
      config_file = File.join(config_dir, "settings.json")

      config = {}
      if File.exist?(config_file)
        begin
          config = JSON.parse(File.read(config_file))
        rescue JSON::ParserError, IOError
          # ignore corrupt file
        end
      end

      config["mcpServers"] ||= {}
      server_key = @name.downcase.gsub(" ", "-")
      config["mcpServers"][server_key] = {
        "type" => "http",
        "url"  => "http://localhost:#{port}#{@path}"
      }

      File.write(config_file, JSON.pretty_generate(config) + "\n")
    end

    # Access registered tools (for testing)
    def tools
      @tools
    end

    # Access registered resources (for testing)
    def resources
      @resources
    end

    private

    # Read the JSON-RPC `method` from a raw request without dispatching. Used by
    # the transport to spot `initialize` (mint a session) before handing the
    # message to handle_message. Accepts a parsed Hash or a raw JSON string.
    def peek_method(raw_data)
      obj = if raw_data.is_a?(Hash)
              raw_data
            else
              str = raw_data.to_s
              str.empty? ? {} : (Tina4.parse_json(str) rescue nil)
            end
      obj.is_a?(Hash) ? obj["method"] : nil
    end

    def _handle_initialize(params)
      @initialized = true
      requested = params.is_a?(Hash) ? params["protocolVersion"] : nil
      {
        "protocolVersion" => negotiate_protocol_version(requested),
        "capabilities"    => {
          "tools"     => { "listChanged" => false },
          "resources" => { "subscribe" => false, "listChanged" => false }
        },
        "serverInfo" => {
          "name"    => @name,
          "version" => @version
        }
      }
    end

    def _handle_initialized(_params)
      nil
    end

    def _handle_ping(_params)
      {}
    end

    def _handle_tools_list(_params)
      tools_list = @tools.values.map do |t|
        {
          "name"        => t["name"],
          "description" => t["description"],
          "inputSchema" => t["inputSchema"]
        }
      end
      { "tools" => tools_list }
    end

    def _handle_tools_call(params)
      tool_name = params["name"]
      raise ArgumentError, "Missing tool name" if tool_name.nil? || tool_name.empty?

      tool = @tools[tool_name]
      raise ArgumentError, "Unknown tool: #{tool_name}" if tool.nil?

      arguments = params.fetch("arguments", {})
      arguments = {} if arguments.nil?
      handler   = tool["handler"]

      # Validate against the tool's input schema BEFORE invoking, so a missing
      # or unknown argument is an actionable message, never a raw Ruby
      # ArgumentError. Python parity (tina4_python.mcp).
      argument_error = validate_tool_arguments(tool_name, tool["inputSchema"], arguments)
      return mcp_text_content(argument_error) if argument_error

      # Call the handler -- support both keyword and positional args
      result = _invoke_handler(handler, arguments)

      mcp_text_content(result)
    end

    # Format a tool result as MCP content.
    def mcp_text_content(result)
      text = case result
             when String then result
             when Hash, Array then JSON.pretty_generate(result)
             else result.to_s
             end
      { "content" => [{ "type" => "text", "text" => text }] }
    end

    # Returns nil when the arguments satisfy the schema, else an
    # { "error" => "missing required argument 'p' (tool takes p1, p2)" } hash
    # (or "unknown argument ..." with the same shape).
    def validate_tool_arguments(tool_name, schema, arguments)
      return { "error" => "arguments for #{tool_name} must be an object" } unless arguments.is_a?(Hash)

      properties = (schema || {}).fetch("properties", {}).keys
      takes = "(#{tool_name} takes #{properties.join(', ')})"

      missing = (schema || {}).fetch("required", []).find { |name| !arguments.key?(name) }
      return { "error" => "missing required argument '#{missing}' #{takes}" } if missing

      unknown = arguments.keys.map(&:to_s).find { |name| !properties.include?(name) }
      return { "error" => "unknown argument '#{unknown}' #{takes}" } if unknown

      nil
    end

    def _handle_resources_list(_params)
      resources_list = @resources.values.map do |r|
        {
          "uri"         => r["uri"],
          "name"        => r["name"],
          "description" => r["description"],
          "mimeType"    => r["mimeType"]
        }
      end
      { "resources" => resources_list }
    end

    def _handle_resources_read(params)
      uri = params["uri"]
      raise ArgumentError, "Missing resource URI" if uri.nil? || uri.empty?

      resource = @resources[uri]
      raise ArgumentError, "Unknown resource: #{uri}" if resource.nil?

      result = resource["handler"].call

      text = case result
             when String then result
             when Hash, Array then JSON.pretty_generate(result)
             else result.to_s
             end

      {
        "contents" => [{
          "uri"      => uri,
          "mimeType" => resource["mimeType"],
          "text"     => text
        }]
      }
    end

    # Invoke a handler with arguments, supporting keyword args, positional args, and procs.
    def _invoke_handler(handler, arguments)
      if handler.is_a?(Proc) || handler.is_a?(Method)
        params = handler.parameters
        has_keywords = params.any? { |kind, _| [:key, :keyreq, :keyrest].include?(kind) }

        if has_keywords
          # Convert string keys to symbols for keyword args
          kwargs = arguments.transform_keys(&:to_sym)
          handler.call(**kwargs)
        elsif params.any? { |kind, _| [:req, :opt].include?(kind) }
          # Positional args -- pass values in parameter order
          args = params.select { |kind, _| [:req, :opt].include?(kind) }
                       .map { |_, name| arguments[name.to_s] }
          handler.call(*args)
        else
          handler.call
        end
      else
        handler.call(**arguments.transform_keys(&:to_sym))
      end
    end
  end

  # ── Decorator-style API ───────────────────────────────────────────

  @_default_mcp_server = nil

  # The default dev MCP server, mounted at /__dev/mcp. Built lazily on first
  # access and pre-loaded with the built-in dev tools (database_query,
  # file_read, route_list, …) so both the REST shim (/__dev/api/mcp/*) and
  # the JSON-RPC + SSE endpoints (/__dev/mcp[/message], /__dev/mcp/sse)
  # share one fully-populated tool registry.
  def self._default_mcp_server
    @_default_mcp_server ||= begin
      # VERSION-DEC-01 (feature 130): the built-in dev server's serverInfo
      # must report the SAME version every other surface does (health,
      # banner, dashboard), not the constructor's generic "1.0.0" default --
      # found by direct verification against this live source, not assumed
      # correct from the "Ruby is the reference" default. A user's OWN custom
      # McpServer.new(path, name: ...) (no version: kwarg) is unaffected --
      # that default stays "1.0.0" for app authors who have not set their own
      # tool-server version.
      server = McpServer.new("/__dev/mcp", name: "Tina4 Dev Tools", version: Tina4::VERSION)
      McpDevTools.register(server)
      server
    end
  end

  # Register a block as an MCP tool.
  #
  #   Tina4.mcp_tool("lookup_invoice", description: "Find invoice by number") do |invoice_no:|
  #     db.fetch_one("SELECT * FROM invoices WHERE invoice_no = ?", [invoice_no])
  #   end
  def self.mcp_tool(name, description: "", server: nil, &block)
    target = server || _default_mcp_server
    handler = block
    tool_desc = description.empty? ? name : description
    target.register_tool(name, handler, tool_desc)
    handler
  end

  # Register a block as an MCP resource.
  #
  #   Tina4.mcp_resource("app://tables", description: "Database tables") do
  #     db.tables
  #   end
  def self.mcp_resource(uri, description: "", mime_type: "application/json", server: nil, &block)
    target = server || _default_mcp_server
    target.register_resource(uri, block, description, mime_type)
    block
  end

  # ── Built-in dev tools ────────────────────────────────────────────
  module McpDevTools
    # Where +path+ will land once every symlink in it is followed, including the
    # parts that do not exist yet: a NEW file is created through its deepest
    # existing parent, and a dangling symlink through the place it names. nil
    # when that cannot be worked out (a link loop, an unreadable link).
    # Does +path+, once its symlinks are followed, land outside +project_root+?
    # A root that no longer exists holds nothing to link through, so nothing
    # under it is judged.
    def self.lands_outside?(path, project_root)
      real_root = File.realpath(project_root)
      real = real_path_of(path)
      real_prefix = "#{real_root.chomp(File::SEPARATOR)}#{File::SEPARATOR}"
      !(real && (real == real_root || real.start_with?(real_prefix)))
    rescue SystemCallError
      false
    end

    def self.real_path_of(path, hops = 0)
      probe = path
      probe = File.dirname(probe) until File.exist?(probe) || File.symlink?(probe) || File.dirname(probe) == probe
      return File.realpath(probe) if File.exist?(probe)
      return nil if hops >= 40

      # A dangling symlink. Its target is joined as text, not normalised, so a
      # ".." after a linked component is resolved the way the OS will follow it.
      target = File.readlink(probe)
      base = target.start_with?(File::SEPARATOR) ? target : "#{File.dirname(probe)}#{File::SEPARATOR}#{target}"
      real_path_of("#{base}#{path[probe.length..]}", hops + 1)
    rescue SystemCallError
      nil
    end

    # Register all 24 built-in dev tools on the given McpServer.
    def self.register(server)
      project_root = File.expand_path(Dir.pwd)

      # ── Helpers ────────────────────────────────────────
      # Append a structured line to `.tina4/agent.log` AND echo to STDERR.
      # Mirrors the Python `_agent_log` helper so a single log file
      # captures every agent action regardless of which side of the
      # stack performed it. Cheap — never blocks the caller on I/O
      # failure.
      agent_log = lambda do |category, message|
        begin
          log_dir = File.join(project_root, ".tina4")
          FileUtils.mkdir_p(log_dir)
          log_path = File.join(log_dir, "agent.log")
          ts = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
          File.open(log_path, "a") { |f| f.write("#{ts} [#{category}] #{message}\n") }
        rescue
          # logging must never fail the actual call
        end
        warn "  [agent #{category}] #{message}"
      end

      # Paths that look like prose rather than filesystem paths. AI
      # agents occasionally pass natural language ("The plan requires
      # implementing...") as `path` to file_write and produce folders
      # with prose for names. Returns an error string on rejection,
      # nil on acceptance.
      sane_path_segment = /\A[A-Za-z0-9._\-]+\z/
      looks_like_prose = lambda do |rel_path|
        if rel_path.nil? || rel_path.strip.empty?
          break "path is empty"
        end
        if rel_path.length > 300
          break "path too long (#{rel_path.length} chars); use a real filename"
        end
        bad_sequences = ["`", "\n", "\t", "  ", " — ", " (", " [", "?", "*", "<", ">", "|"]
        bad_hit = bad_sequences.find { |bad| rel_path.include?(bad) }
        if bad_hit
          break "path contains illegal character sequence #{bad_hit.inspect} — looks like prose, not a filename"
        end
        segment_error = nil
        rel_path.split("/").each do |seg|
          next if seg.empty? || seg == "." || seg == ".."
          if seg.length > 80
            segment_error = "path segment too long: #{seg[0, 60].inspect}… — use a short filename"
            break
          end
          unless sane_path_segment.match?(seg)
            segment_error = "path segment #{seg.inspect} contains disallowed characters — stick to [A-Za-z0-9._-]"
            break
          end
        end
        segment_error
      end

      # Rewrite bare top-level Tina4-conventional directories into
      # their `src/<dir>/` canonical form. The framework's
      # auto-discovery only scans `src/`, so a file at
      # `templates/foo.twig` is dead weight — the framework never
      # loads it. Mirrors normalize_coder_path() in the Python agent.
      normalize_coder_path = lambda do |rel_path|
        passthrough_prefixes = ["src/", "migrations/", "plan/", "tests/",
                                "test/", ".tina4/"]
        passthrough_files = %w[app.py app.ts app.rb index.php composer.json
                               package.json Gemfile pyproject.toml
                               requirements.txt .env .env.example]
        if passthrough_prefixes.any? { |p| rel_path.start_with?(p) }
          next rel_path
        end
        if passthrough_files.include?(rel_path)
          next rel_path
        end
        %w[routes orm templates seeds controllers models middleware].each do |d|
          if rel_path.start_with?("#{d}/")
            rewritten = "src/#{rel_path}"
            agent_log.call("write.path_normalized", "#{rel_path} → #{rewritten}")
            return rewritten
          end
        end
        rel_path
      end

      # Copy `target` into `.tina4/backups/` with a timestamped name.
      # Returns the relative backup path on success, nil on failure.
      agent_backup = lambda do |target|
        begin
          next nil unless File.file?(target)
          backup_dir = File.join(project_root, ".tina4", "backups")
          FileUtils.mkdir_p(backup_dir)
          rel = if target.start_with?("#{project_root}/")
                  target.sub("#{project_root}/", "")
                else
                  File.basename(target)
                end
          safe = rel.gsub("/", "__").gsub("\\", "__")
          ts = Time.now.utc.strftime("%Y-%m-%dT%H-%M-%SZ")
          backup_name = "#{safe}.#{ts}.bak"
          backup_path = File.join(backup_dir, backup_name)
          File.binwrite(backup_path, File.binread(target))
          ".tina4/backups/#{backup_name}"
        rescue => e
          agent_log.call("write.backup_failed", "#{target}: #{e.message}")
          nil
        end
      end

      safe_path = lambda do |rel_path|
        err = looks_like_prose.call(rel_path)
        raise ArgumentError, "Invalid path #{rel_path.inspect}: #{err}" if err
        resolved = File.expand_path(rel_path, project_root)
        # Compare against root + separator, not a bare prefix: a plain
        # start_with?(project_root) would also accept a sibling like
        # "<root>-evil". expand_path already resolves ".." so a climb-out
        # lands outside root and is rejected here.
        root_prefix = "#{project_root.chomp(File::SEPARATOR)}#{File::SEPARATOR}"
        unless resolved == project_root || resolved.start_with?(root_prefix)
          raise ArgumentError, "Path escapes project directory: #{rel_path}"
        end
        # Belt-and-braces against symlink escapes: canonicalise the path and
        # re-check containment. A symlink inside the tree pointing outside
        # would otherwise slip past the textual check.
        if McpDevTools.lands_outside?(resolved, project_root)
          raise ArgumentError, "Path escapes project directory: #{rel_path}"
        end
        resolved
      end

      # Try `ruby -c` on a freshly-written Ruby file to catch syntax
      # errors BEFORE the next request hits the broken handler.
      # Mirrors _verify_python_import() in tina4_python/mcp/tools.py.
      #
      # Returns nil on success (or when verification is skipped), or
      # the captured error string on failure. Only checks files under
      # src/ that end in .rb — skips spec_helper.rb, *_spec.rb, and
      # test_*.rb because those have their own loading patterns
      # (mirrors Python's skip of __init__.py / conftest.py / test_*.py).
      #
      # Why this matters: the AI coder repeatedly produces Ruby with
      # unclosed blocks, missing `end`, dangling parens. Running
      # `ruby -c` right after write catches it inline and surfaces
      # the real Ruby error in the file_write response — the LLM
      # sees the error on its next turn and can retry with context.
      verify_ruby_syntax = lambda do |rel_path|
        next nil unless rel_path.end_with?(".rb")
        next nil unless rel_path.start_with?("src/")
        base = File.basename(rel_path)
        next nil if base == "spec_helper.rb"
        next nil if base.end_with?("_spec.rb")
        next nil if base.start_with?("test_")

        abs_path = File.expand_path(rel_path, project_root)
        begin
          stdout, stderr, status = Open3.capture3("ruby", "-c", abs_path)
        rescue StandardError => e
          next "verification subprocess failed: #{e.message}"
        end

        next nil if status.success?

        # Pull the first meaningful stderr line — ruby -c emits
        # "<file>:<line>: syntax error, ...". Strip the absolute
        # path prefix for readability.
        err_lines = (stderr || "").strip.split("\n")
        if err_lines.empty?
          next "syntax check failed (exit #{status.exitstatus}, no stderr)"
        end
        line = err_lines.first.strip
        # Strip the absolute project_root prefix so the error reads
        # as "src/routes/foo.rb:3: syntax error, ..." instead of the
        # full /Users/... path. Use gsub because Ruby 3.2's MRI parser
        # double-prints the path — once as the file label prefix and
        # once inside the (SyntaxError) reference — and the test asserts
        # the absolute path appears nowhere in import_error.
        # See: spec/mcp_spec.rb defensive file_write test (CI Ruby 3.2).
        line.gsub("#{project_root}/", "")
      end

      redact_env = lambda do |key, value|
        sensitive = %w[secret password token key credential api_key]
        if sensitive.any? { |s| key.downcase.include?(s) }
          "***REDACTED***"
        elsif key.match?(/(?:_URL|_URI|_DSN)\z/i)
          # A connection URL carries its password inline (TINA4_DATABASE_URL,
          # TINA4_CACHE_URL, TINA4_GRAPH_URL...), and no key-name test catches
          # it. Masked by the shared primitive (GHSA-h2mr-m3v3-cq8c).
          Tina4::DatabaseUrl.redact(value)
        else
          value
        end
      end

      # ── Database Tools ────────────────────────────────
      server.register_tool("database_query", lambda { |sql:, params: "[]"|
        db = Tina4.database
        return { "error" => "No database connection" } if db.nil?
        param_list = params.is_a?(String) ? Tina4.parse_json(params) : params
        param_list = [] unless param_list.is_a?(Array)
        # Defense-in-depth: this tool is read-only. Strip comments, reject
        # multiple statements, and require a leading SELECT/WITH so it can
        # never mutate data even if reached (database_execute is the write
        # surface, gated separately). Mirrors the Python master.
        cleaned = sql.to_s.gsub(/--[^\r\n]*/, " ").gsub(%r{/\*.*?\*/}m, " ")
        cleaned = cleaned.strip.sub(/[;\s]+\z/, "")
        return { "error" => "database_query rejects multiple statements" } if cleaned.include?(";")
        unless cleaned =~ /\A(select|with)\b/i
          return { "error" => "database_query is read-only (SELECT/WITH only)" }
        end
        begin
          result = db.fetch(cleaned, param_list)
        rescue => e
          return { "error" => (db.get_error rescue nil) || e.message }
        end
        { "records" => result.to_a, "count" => result.count }
      }, "Execute a read-only SQL query (SELECT)")

      server.register_tool("database_execute", lambda { |sql:, params: "[]"|
        db = Tina4.database
        return { "error" => "No database connection" } if db.nil?
        param_list = params.is_a?(String) ? Tina4.parse_json(params) : params
        # db.execute() now RAISES on a SQL error (it no longer returns false).
        # Catch it and return a clean { error: } payload instead of letting the
        # exception escape the tool handler.
        begin
          result = db.execute(sql, param_list)
          db.commit rescue nil
          { "success" => true, "affected_rows" => (result.respond_to?(:count) ? result.count : 0) }
        rescue => e
          { "error" => db.get_error || e.message }
        end
      }, "Execute arbitrary SQL (INSERT/UPDATE/DELETE/DDL)")

      server.register_tool("database_tables", lambda {
        db = Tina4.database
        return { "error" => "No database connection" } if db.nil?
        db.tables
      }, "List all database tables")

      server.register_tool("database_columns", lambda { |table:|
        db = Tina4.database
        return { "error" => "No database connection" } if db.nil?
        # Constrain the table name to a safe identifier (optionally
        # schema-qualified) — defense-in-depth so it can never be abused for
        # injection even if an adapter interpolates it. Parity with Python/PHP.
        unless table.to_s =~ /\A[A-Za-z_][A-Za-z0-9_$]*(\.[A-Za-z_][A-Za-z0-9_$]*)?\z/
          return { "error" => "Invalid table name" }
        end
        # Schema metadata (PRAGMA / information_schema), never the first row, so
        # an EMPTY table still reports its columns. A table that does not exist
        # has no columns: say so rather than answering [].
        columns = db.columns(table)
        next { "error" => "table not found: #{table}" } if columns.nil? || columns.empty?

        columns
      }, "Get column definitions for a table")

      # ── Route Tools ───────────────────────────────────
      server.register_tool("route_list", lambda {
        # Tina4::Router.routes returns Route objects (attr_readers), not
        # Hashes — use accessors, never [] subscript.
        Tina4::Router.routes.map do |route|
          {
            "method"        => route.method.to_s,
            "path"          => route.path.to_s,
            # Both gates (Route#requires_auth?): a legacy auth_handler route
            # 403s an anonymous caller though auth_required is false.
            "auth_required" => route.requires_auth?,
            "middleware"    => route.middleware.map { |attached| Tina4.middleware_label(attached) }
          }
        end
      }, "List all registered routes")

      server.register_tool("route_test", lambda { |method:, path:, body: "", headers: "{}"|
        client = Tina4::TestClient.new
        header_hash = headers.is_a?(String) ? Tina4.parse_json(headers) : headers
        m = method.upcase
        r = case m
            when "GET"    then client.get(path, headers: header_hash)
            when "POST"   then client.post(path, body: body, headers: header_hash)
            when "PUT"    then client.put(path, body: body, headers: header_hash)
            when "DELETE" then client.delete(path, headers: header_hash)
            else return { "error" => "Unsupported method: #{method}" }
            end
        { "status" => r.status, "body" => r.body, "content_type" => r.content_type }
      }, "Call a route and return the response")

      server.register_tool("swagger_spec", lambda {
        Tina4::Swagger.generate
      }, "Return the OpenAPI 3.0.3 JSON spec")

      # ── Template Tools ────────────────────────────────
      server.register_tool("template_render", lambda { |template:, data: "{}"|
        ctx = data.is_a?(String) ? Tina4.parse_json(data) : data
        # render_string is an INSTANCE method of Frond (Tina4::Template has none).
        # Mirrors Python tools.py: Frond("src/templates").render_string(...).
        Tina4::Frond.new(template_dir: "src/templates").render_string(template, ctx)
      }, "Render a template string with data")

      # ── File Tools ────────────────────────────────────
      server.register_tool("file_read", lambda { |path:|
        p = safe_path.call(path)
        return "File not found: #{path}" unless File.exist?(p)
        return "Not a file: #{path}" unless File.file?(p)
        File.read(p, encoding: "utf-8")
      }, "Read a project file")

      server.register_tool("file_write", lambda { |path:, content:|
        # 1. Coder-path normalization — rewrite bare top-level Tina4
        #    directories (templates/, routes/, orm/, ...) into their
        #    src/ canonical form before resolving.
        path = normalize_coder_path.call(path)
        # 2. safe_path runs looks_like_prose then sandbox check.
        p = safe_path.call(path)

        old_bytes = File.file?(p) ? File.binread(p) : ""
        old_size = old_bytes.bytesize
        old_lines = old_bytes.count("\n")
        new_bytes = content.to_s
        new_size = new_bytes.bytesize
        new_lines = new_bytes.count("\n")
        rel = p.start_with?("#{project_root}/") ? p.sub("#{project_root}/", "") : path

        # 3. Truncation guard — refuse suspicious shrinkage on
        #    non-trivial files (>200B → <30% of size).
        if old_size > 200 && (new_size * 100) < (old_size * 30)
          msg = "REFUSED #{rel} (would shrink #{old_size} → #{new_size} bytes / " \
                "#{old_lines} → #{new_lines} lines, looks truncated)"
          agent_log.call("write.refused", msg)
          next { "error" => msg, "refused" => true, "old_bytes" => old_size, "new_bytes" => new_size }
        end

        # 4. Backup before overwrite.
        backup_rel = old_size > 0 ? agent_backup.call(p) : nil

        FileUtils.mkdir_p(File.dirname(p))
        File.write(p, new_bytes, encoding: "utf-8")

        # 5. Audit log.
        agent_log.call("write.ok",
                       "#{rel} (#{old_size}B/#{old_lines}L → #{new_size}B/#{new_lines}L, " \
                       "backup: #{backup_rel || '(no prior file)'})")

        result = { "written" => rel, "bytes" => new_size }
        result["backup"] = backup_rel if backup_rel

        # 6. Post-write syntax check — catch hallucinated Ruby
        #    (missing `end`, unclosed parens, etc.) before the next
        #    request hits the broken handler.
        err = verify_ruby_syntax.call(rel)
        if err
          result["import_error"] = err
          agent_log.call("write.import_failed", "#{rel}: #{err}")
        end

        result
      }, "Write or update a project file (with backup, truncation guard, audit log)")

      server.register_tool("file_list", lambda { |path: "."|
        p = safe_path.call(path)
        return { "error" => "Directory not found: #{path}" } unless File.exist?(p)
        return { "error" => "Not a directory: #{path}" } unless File.directory?(p)
        Dir.children(p).sort.map do |entry|
          full = File.join(p, entry)
          {
            "name" => entry,
            "type" => File.directory?(full) ? "dir" : "file",
            "size" => File.file?(full) ? File.size(full) : 0
          }
        end
      }, "List files in a directory")

      server.register_tool("asset_upload", lambda { |filename:, content:, encoding: "utf-8"|
        target = safe_path.call("src/public/#{filename}")
        FileUtils.mkdir_p(File.dirname(target))
        if encoding == "base64"
          require_relative "base64"
          File.binwrite(target, Tina4::Base64.decode64(content))
        else
          File.write(target, content, encoding: "utf-8")
        end
        rel = target.sub("#{project_root}/", "")
        { "uploaded" => rel, "bytes" => File.size(target) }
      }, "Upload a file to src/public/")

      # ── Migration Tools ───────────────────────────────
      server.register_tool("migration_status", lambda {
        db = Tina4.database
        return { "error" => "No database connection" } if db.nil?
        migration = Tina4::Migration.new(db)
        migration.respond_to?(:status) ? migration.status : { "info" => "Migration status not available" }
      }, "List pending and completed migrations")

      # migration_create — delegates to the SAME resolution-aware helper that
      # backs `tina4ruby migrate:create` + `tina4ruby generate migration`, so the
      # MCP tool emits the ADR-0063 `generate_v1_1` envelope (edit_hints[],
      # next[], `-- tina4:edit` markers baked into the UP+DOWN files) alongside
      # the pre-existing `{created}` contract. Duplicate-slug guard mirrors the
      # PHP + Python MCPs: if a migration file for the same slug already lives
      # under migrations/, refuse (the AI should edit the existing one instead
      # of spawning a second migration for the same schema change).
      server.register_tool("migration_create", lambda { |description:|
        require "fileutils"
        require_relative "cli"

        desc = (description || "").to_s
        slug = desc.gsub(/[^a-z0-9]+/i, "_").downcase.gsub(/^_|_$/, "")

        # Duplicate-slug guard — walks migrations/ and compares against the
        # slugified basename (stripping the leading 14-digit timestamp + the
        # .sql / .down.sql extension). Handles the "create_orders_table" vs
        # "create_orders" equivalence PHP + Python already recognise.
        mig_dir = File.join(Dir.pwd, "migrations")
        if slug != "" && File.directory?(mig_dir)
          existing = []
          Dir.glob(File.join(mig_dir, "*.sql")).sort.each do |path|
            base = File.basename(path)
            after = base.sub(/\A\d{14}_/, "").sub(/\.(down\.)?sql\z/, "")
            existing_slug = after.gsub(/[^a-z0-9]+/i, "_").downcase.gsub(/^_|_$/, "")
            if existing_slug == slug ||
               existing_slug == "#{slug}_table" ||
               slug == "#{existing_slug}_table"
              existing << path.sub("#{Dir.pwd}/", "")
            end
          end
          unless existing.empty?
            next {
              "ok" => false,
              "error" => "Migration for #{desc.inspect} already exists: #{existing.first}. " \
                         "Edit it with file_patch / file_write instead of creating a duplicate.",
              "existing" => existing
            }
          end
        end

        # Delegate through the SHARED resolution-aware helper (the same entry
        # point cmd_migrate_create uses since 1f09a31), so the envelope shape
        # here is byte-for-byte the same as `tina4ruby migrate:create <desc>
        # --json`. Human-mode output is captured and discarded — the MCP tool
        # returns structured JSON only.
        cli = Tina4::CLI.new
        # `reset_generate_timestamp!` and `run_resolution_aware_generator` are
        # private-by-declaration in cli.rb (everything below `private` at
        # cli.rb:175). They are the SHARED entry points cmd_generate +
        # cmd_migrate_create use, so calling them through #send here is the
        # deliberate re-use path — not a boundary crossing.
        cli.send(:reset_generate_timestamp!)

        name = slug

        require "stringio"
        old_stdout = $stdout
        old_stderr = $stderr
        stdout_buf = StringIO.new
        stderr_buf = StringIO.new
        envelope = nil
        begin
          $stdout = stdout_buf
          $stderr = stderr_buf
          # json_mode: true → run_resolution_aware_generator prints the
          # envelope to stdout (captured here); dry_run: false → the migration
          # files are really written under migrations/ in Dir.pwd.
          cli.send(
            :run_resolution_aware_generator,
            "migration", name, {},
            json_mode: true,
            dry_run: false,
            gen_spec: Tina4::CLI::GENERATORS["migration"],
            generator_kwargs: { emit_test: false, description: desc }
          )
          envelope = JSON.parse(stdout_buf.string)
        ensure
          $stdout = old_stdout
          $stderr = old_stderr
        end

        # actions_taken carries "wrote migrations/<ts>_<name>.sql" lines; the
        # first .sql (never .down.sql) is the canonical `created` filename that
        # earlier callers of migration_create relied on.
        actions = envelope["actions_taken"] || []
        created = actions.map { |a| a.to_s.sub(/\Awrote\s+/, "") }
                         .find { |p| p.end_with?(".sql") && !p.end_with?(".down.sql") }
        created ||= (envelope.dig("resolution", "file_path"))

        {
          "ok" => true,
          "created" => created,
          "resolution" => envelope["resolution"],
          "actions_taken" => actions
        }
      }, "Create a new migration file (emits ADR-0063 resolution envelope)")

      server.register_tool("migration_run", lambda {
        db = Tina4.database
        return { "error" => "No database connection" } if db.nil?
        migration = Tina4::Migration.new(db)
        result = migration.run
        { "result" => result.to_s }
      }, "Run all pending migrations")

      # ── Queue Tools ───────────────────────────────────
      server.register_tool("queue_status", lambda { |topic: "default"|
        begin
          q = Tina4::Queue.new(topic: topic)
          {
            "topic"     => topic,
            "pending"   => q.size(status: "pending"),
            "completed" => q.size(status: "completed"),
            "failed"    => q.size(status: "failed")
          }
        rescue => e
          { "error" => e.message }
        end
      }, "Get queue size by status")

      # ── Session/Cache Tools ───────────────────────────
      server.register_tool("session_list", lambda {
        # Same resolution FileHandler uses, so this tool lists the directory
        # sessions are really in. It hard-coded "data/sessions" while
        # FileHandler wrote to <cwd>/sessions, so it listed the wrong place on
        # every project; now both read TINA4_SESSION_PATH with the same default.
        session_dir = ENV["TINA4_SESSION_PATH"] || File.join("data", "sessions")
        return [] unless File.directory?(session_dir)
        Dir.glob(File.join(session_dir, "*.json")).map do |f|
          begin
            data = JSON.parse(File.read(f))
            { "id" => File.basename(f, ".json"), "data" => data }
          rescue JSON::ParserError, IOError
            { "id" => File.basename(f, ".json"), "error" => "corrupt" }
          end
        end
      }, "List active sessions")

      server.register_tool("cache_stats", lambda {
        begin
          if defined?(Tina4::ResponseCache)
            cache = Tina4::ResponseCache.new
            cache.cache_stats
          else
            { "error" => "Response cache not available" }
          end
        rescue => e
          { "error" => e.message }
        end
      }, "Get response cache statistics")

      # ── ORM Tools ─────────────────────────────────────
      server.register_tool("orm_describe", lambda {
        models = []
        Tina4::ORM.subclasses.each do |cls|
          fields = cls.field_definitions.map do |name, field|
            {
              "name"        => name.to_s,
              "type"        => field[:type].to_s,
              "primary_key" => field[:primary_key] == true
            }
          end
          models << {
            "class"  => cls.name,
            "table"  => cls.respond_to?(:table_name) ? cls.table_name : cls.name.downcase,
            "fields" => fields
          }
        end
        models
      }, "List all ORM models with fields and types")

      # ── Debugging Tools ───────────────────────────────
      server.register_tool("log_tail", lambda { |lines: 50|
        log_file = File.join("logs", "debug.log")
        return [] unless File.exist?(log_file)
        all_lines = File.read(log_file, encoding: "utf-8").split("\n")
        all_lines.last([lines.to_i, all_lines.length].min)
      }, "Read recent log entries")

      server.register_tool("error_log", lambda { |limit: 20|
        begin
          if defined?(Tina4::DevAdmin) && Tina4::DevAdmin.respond_to?(:message_log)
            log = Tina4::DevAdmin.message_log
            log.respond_to?(:get) ? log.get(category: "error").first(limit.to_i) : []
          else
            []
          end
        rescue
          []
        end
      }, "Recent errors and exceptions")

      server.register_tool("env_list", lambda {
        ENV.sort.to_h { |k, v| [k, redact_env.call(k, v)] }
      }, "List environment variables (secrets redacted)")

      # ── Data Tools ────────────────────────────────────
      server.register_tool("seed_table", lambda { |table:, count: 10|
        begin
          # Tina4.seed_table lives in lib/tina4/seeder.rb, reachable only via the
          # autoload of Tina4::FakeData — a bare Tina4.seed_table call never trips
          # it. Force-load the seeder first (mirrors Python's explicit
          # `from tina4_python.seeder import seed_table`).
          require_relative "seeder"
          db = Tina4.database
          return { "error" => "No database connection" } if db.nil?
          inserted = Tina4.seed_table(table, db.columns(table), count: count.to_i)
          { "table" => table, "inserted" => inserted.seeded, "failed" => inserted.failed }
        rescue => e
          { "error" => e.message }
        end
      }, "Seed a table with fake data")

      # ── File patch ────────────────────────────────────
      server.register_tool("file_patch", lambda { |path:, old_string:, new_string:, count: 1|
        # 1. Normalize, 2. safe_path (which runs the prose check).
        path = normalize_coder_path.call(path)
        p = safe_path.call(path)

        # 3. Existence check.
        next { "error" => "File not found: #{path}" } unless File.file?(p)

        original = File.read(p, encoding: "utf-8")
        occurrences = original.scan(old_string).size

        # 4. Match-count guard (already-existing behaviour).
        next { "error" => "old_string not found in #{path}" } if occurrences.zero?
        if occurrences != count.to_i
          next({ "error" => "old_string appears #{occurrences} times, expected #{count}. Expand old_string to make it unique, or set count explicitly." })
        end

        updated = original.sub(old_string, new_string)
        # Ruby String#sub replaces first; if count > 1, do N replacements
        if count.to_i > 1
          updated = original.dup
          count.to_i.times { updated.sub!(old_string, new_string) }
        end

        rel = p.start_with?("#{project_root}/") ? p.sub("#{project_root}/", "") : path

        # 5. Backup before overwrite — same path layout as file_write
        #    so recovery is uniform regardless of which tool touched
        #    the file.
        backup_rel = agent_backup.call(p)

        File.write(p, updated, encoding: "utf-8")

        Tina4::Plan.record_action("patched", rel) if defined?(Tina4::Plan)

        old_size = original.bytesize
        new_size = updated.bytesize
        agent_log.call("patch.ok",
                       "#{rel} (replaced #{count.to_i}× old_string, " \
                       "#{old_size}B → #{new_size}B, backup: #{backup_rel || '(none)'})")

        result = { "patched" => rel, "replacements" => count.to_i, "bytes" => new_size }
        result["backup"] = backup_rel if backup_rel

        # Post-patch syntax check — same rationale as file_write.
        err = verify_ruby_syntax.call(rel)
        if err
          result["import_error"] = err
          agent_log.call("patch.import_failed", "#{rel}: #{err}")
        end

        result
      }, "Targeted edit: replace old_string with new_string in a file (with backup + audit log)")

      # ── Docs tools ────────────────────────────────────
      framework_doc_paths = lambda do
        gem_root = File.expand_path("..", File.dirname(__FILE__))
        candidates = [
          File.join(gem_root, "..", "CLAUDE.md"),
          File.join(gem_root, "..", "AGENTS.md"),
          File.join(gem_root, "..", "CONVENTIONS.md"),
          File.join(gem_root, "..", "README.md"),
          File.join(Dir.pwd, "CLAUDE.md")
        ]
        candidates.map { |p| File.expand_path(p) }.uniq.select { |p| File.file?(p) }
      end

      server.register_tool("docs_list", lambda {
        framework_doc_paths.call.map { |p| { "name" => File.basename(p), "bytes" => File.size(p) } }
      }, "List framework documentation files")

      server.register_tool("docs_search", lambda { |query:, limit: 5, context_lines: 4|
        return { "error" => "query must be at least 2 characters" } if query.to_s.length < 2
        needle = query.to_s.downcase
        hits = []
        framework_doc_paths.call.each do |p|
          begin
            lines = File.read(p, encoding: "utf-8", invalid: :replace, undef: :replace).split("\n")
          rescue StandardError
            next
          end
          lines.each_with_index do |line, i|
            next unless line.downcase.include?(needle)
            start_i = [0, i - context_lines.to_i].max
            end_i   = [lines.size, i + context_lines.to_i + 1].min
            score = 1
            score += 1 if line.include?(query.to_s)
            score += 2 if line.lstrip.start_with?("#")
            hits << {
              "file" => File.basename(p),
              "line" => i + 1,
              "score" => score,
              "snippet" => lines[start_i...end_i].join("\n")
            }
          end
        end
        hits.sort_by! { |h| -h["score"] }
        hits.first([1, limit.to_i].max)
      }, "Search Tina4 framework docs for a query string")

      server.register_tool("docs_section", lambda { |file:, heading:|
        match = framework_doc_paths.call.find { |p| File.basename(p) == file }
        return { "error" => "Unknown doc file: #{file}. Try docs_list() first." } unless match
        text = File.read(match, encoding: "utf-8", invalid: :replace, undef: :replace)
        lines = text.split("\n")
        heading_lc = heading.to_s.downcase.strip
        start_i = -1
        start_level = 0
        lines.each_with_index do |line, i|
          stripped = line.lstrip
          next unless stripped.start_with?("#")
          level = stripped.length - stripped.sub(/\A#+/, "").length
          title = stripped[level..].to_s.strip.downcase
          if title.include?(heading_lc)
            start_i = i
            start_level = level
            break
          end
        end
        return { "error" => "Heading '#{heading}' not found in #{file}" } if start_i < 0
        end_i = lines.size
        (start_i + 1).upto(lines.size - 1) do |j|
          stripped = lines[j].lstrip
          next unless stripped.start_with?("#")
          level = stripped.length - stripped.sub(/\A#+/, "").length
          if level <= start_level
            end_i = j
            break
          end
        end
        { "file" => file, "heading" => lines[start_i].strip, "body" => lines[start_i...end_i].join("\n") }
      }, "Return a full markdown section from a framework doc file")

      # ── Git / deps / project ──────────────────────────
      server.register_tool("git_status", lambda {
        Tina4::DevAdmin.send(:git_status_payload)
      }, "Show git branch, modified/untracked files, recent commits")

      server.register_tool("deps_list", lambda {
        gemfile = File.join(Dir.pwd, "Gemfile")
        return { "error" => "No Gemfile at project root" } unless File.file?(gemfile)
        deps = File.read(gemfile).scan(/^\s*gem\s+["']([^"']+)["']/).flatten
        { "name" => File.basename(Dir.pwd), "dependencies" => deps }
      }, "List this project's declared Ruby dependencies")

      server.register_tool("project_overview", lambda {
        { "system" => { "framework" => "tina4-ruby", "version" => (defined?(Tina4::VERSION) ? Tina4::VERSION : "unknown"), "ruby" => RUBY_DESCRIPTION, "cwd" => project_root } }
      }, "One-shot snapshot: system + project info")

      # ── Project index ─────────────────────────────────
      server.register_tool("index_rebuild", lambda {
        Tina4::ProjectIndex.refresh
      }, "Refresh the persistent project index (lazy, mtime-based)")

      server.register_tool("index_search", lambda { |query:, limit: 20|
        Tina4::ProjectIndex.search(query, limit.to_i)
      }, "Find files by path, symbol, route, or summary")

      server.register_tool("index_file", lambda { |path:|
        Tina4::ProjectIndex.file_entry(path)
      }, "Full index entry for one file")

      server.register_tool("index_overview", lambda {
        Tina4::ProjectIndex.overview
      }, "Project shape: files by language, routes, models, recent edits")

      # ── Plan management ───────────────────────────────
      server.register_tool("plan_current", lambda {
        Tina4::Plan.current
      }, "The active plan: title, steps (done/not), next step, progress")

      server.register_tool("plan_list", lambda {
        Tina4::Plan.list_plans
      }, "All plans in plan/ with progress and which one is active")

      server.register_tool("plan_create", lambda { |title:, goal: "", steps: nil, make_current: true|
        Tina4::Plan.create(title, goal: goal, steps: steps, make_current: make_current)
      }, "Create a new markdown plan in plan/ and make it active")

      server.register_tool("plan_switch_to", lambda { |name:|
        Tina4::Plan.set_current(name)
      }, "Make a different plan the active one")

      server.register_tool("plan_complete_step", lambda { |index:|
        Tina4::Plan.complete_step(index.to_i)
      }, "Tick a step as done (call the moment the step finishes)")

      server.register_tool("plan_add_step", lambda { |text:|
        Tina4::Plan.add_step(text)
      }, "Append a new unchecked step to the current plan")

      server.register_tool("plan_note", lambda { |text:|
        Tina4::Plan.append_note(text)
      }, "Append a timestamped note/breadcrumb to the current plan")

      server.register_tool("plan_archive", lambda { |name: ""|
        Tina4::Plan.archive(name)
      }, "Move a finished plan to plan/done/")

      server.register_tool("plan_read", lambda { |name:|
        Tina4::Plan.read(name)
      }, "Full structured view of any plan by filename")

      server.register_tool("plan_flesh", lambda { |name: "", prompt: ""|
        Tina4::Plan.flesh(name, prompt)
      }, "Auto-generate concrete build steps via AI and append them to an existing plan")

      # ── Live API Docs (Live API RAG) ──────────────────
      server.register_tool("api_search", lambda { |query:, k: 5, source: "all", include_private: false|
        Tina4::Docs.cached(project_root).search(
          query.to_s, k: k.to_i, source: source.to_s, include_private: include_private == true || include_private.to_s == "true"
        )
      }, "Search the live API index (framework + user code) for ranked hits")

      server.register_tool("api_class", lambda { |name:|
        Tina4::Docs.cached(project_root).class_spec(name.to_s)
      }, "Full class reflection (methods, file, line) from the live API index")

      server.register_tool("api_method", lambda { |name:, **rest|
        class_name = rest[:class].to_s
        Tina4::Docs.cached(project_root).method_spec(class_name, name.to_s) ||
          { "error" => "method not found: #{class_name}.#{name}" }
      }, "Single method spec (signature, params, return, file, line) from the live API index",
         { "type" => "object",
           "properties" => { "class" => { "type" => "string" }, "name" => { "type" => "string" } },
           "required" => %w[class name] })

      # ── Code/doc grounding (semantic FTS over this repo's source) ──
      # code_search is the fuzzy DUAL of the structural api_* tools:
      # api_* = exact signature lookup; code_search = "where/how is X done in
      # THIS codebase?" over source + docs (zero-dep SQLite FTS5). Backed by a
      # PROCESS-WIDE shared Context at .tina4/context.db so the dev-reload hook
      # keeps the SAME index fresh on every save. First call (or rebuild:true)
      # indexes src/ (falls back to the project root).
      code_root = -> { File.directory?(File.join(project_root, "src")) ? File.join(project_root, "src") : project_root }
      server.register_tool("code_search", lambda { |query:, k: 5, rebuild: false|
        ctx = Tina4::Context.default_context(
          root: code_root.call, db: File.join(project_root, ".tina4", "context.db")
        )
        unless ctx.available
          next { "error" => "SQLite FTS5 is not available in this Ruby's sqlite3 build; code_search is disabled." }
        end
        if rebuild == true || rebuild.to_s == "true"
          ctx.reset
          ctx.index_root(code_root.call)
        end
        ctx.search(query.to_s, k: k.to_i)
      }, "Fuzzy/semantic search over THIS project's source + docs (FTS5). Use for 'where/how is X done here?'; api_* for exact signatures.")

      # ── System Tools ──────────────────────────────────
      server.register_tool("system_info", lambda {
        {
          "framework" => "tina4-ruby",
          "version"   => (defined?(Tina4::VERSION) ? Tina4::VERSION : "unknown"),
          "ruby"      => RUBY_DESCRIPTION,
          "platform"  => RUBY_PLATFORM,
          "cwd"       => project_root,
          "debug"     => ENV.fetch("TINA4_DEBUG", "false")
        }
      }, "Framework version, Ruby version, project info")
    end
  end
end
