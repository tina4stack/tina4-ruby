# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"
require "securerandom"
require "time"
require "uri"
require "cgi"
require_relative "parse_json"

module Tina4
  # Middleware wrapper that tags requests arriving on the AI dev port.
  # Suppresses live-reload behaviour so AI tools get stable responses.
  class AiPortRackApp
    def initialize(app)
      @app = app
    end

    def call(env)
      env["tina4.ai_port"] = true
      @app.call(env)
    end
  end

  class RackApp
    include Tina4::DispatchPipeline

    class << self
      # The process-wide RackApp — the app actually serving traffic. Set by
      # #initialize (last one wins, the same convention as
      # Tina4::WebSocket.current). Tina4::TestClient defaults to this so an
      # in-process test request runs through the SAME app object a live request
      # does, instead of building a second one with a different static root and
      # clobbering the shared WebSocket engine. (feature-recount D6)
      attr_accessor :current
    end

    # ONE static search set + order across the four frameworks
    # (ST-SEARCHDIR-DIVERGE): the app's public then src/public. TINA4_PUBLIC_DIR
    # is prepended per-request in #try_static, and the framework's bundled public
    # dir is appended as the fallback in #initialize.
    STATIC_DIRS = %w[public src/public].freeze

    # CORS is now handled by Tina4::CorsMiddleware

    # Framework's own public directory (bundled static assets like the logo)
    FRAMEWORK_PUBLIC_DIR = File.expand_path("public", __dir__).freeze

    def initialize(root_dir: Dir.pwd)
      @root_dir = root_dir
      # Pre-compute static roots at boot (not per-request)
      # Project dirs are checked first; framework's bundled public dir is the fallback
      project_roots = STATIC_DIRS.map { |d| File.join(root_dir, d) }
                                 .select { |d| Dir.exist?(d) }
      fallback = Dir.exist?(FRAMEWORK_PUBLIC_DIR) ? [FRAMEWORK_PUBLIC_DIR] : []
      @static_roots = (project_roots + fallback).freeze

      # Shared WebSocket engine for route-based WS handling. Publish it as the
      # process-wide "current" engine so Frond.push_live (and other framework
      # code) can broadcast live-block updates without a threaded reference.
      @websocket_engine = Tina4::WebSocket.new
      Tina4::WebSocket.current = @websocket_engine

      # Register the dev-reload WebSocket route (debug mode only) so a browser
      # handshake to /__dev_reload is accepted and held open by the connection
      # manager. Without this the handshake never matches a route and falls
      # through to 404, silently degrading the whole reloader to polling.
      RackApp.register_dev_reload_ws if dev_mode?

      # Publish as the process-wide app (see RackApp.current).
      RackApp.current = self
    end

    # WebSocket handler for the dev-reload channel (/__dev_reload).
    #
    # Connections are accepted and held open; the shared Tina4::DevReload
    # manager keeps a reference (wired in handle_websocket_upgrade) so
    # POST /__dev/api/reload can broadcast an instant reload to every browser.
    # Incoming frames are ignored — the open socket is the whole point.
    DEV_RELOAD_WS_HANDLER = proc { |_connection, _event, _data| nil }

    # Register the /__dev_reload WebSocket route (idempotent). Guarded on the
    # router's actual state rather than a one-shot flag so that a Router.clear!
    # (specs, hot-reload rescans) followed by a fresh RackApp re-registers it.
    def self.register_dev_reload_ws
      return if Tina4::Router.find_ws_route("/__dev_reload")

      Tina4::Router.websocket("/__dev_reload", &DEV_RELOAD_WS_HANDLER)
    end

    # Rack entry point. Establishes the per-request correlation id (feature 43),
    # runs the dispatch pipeline, and echoes the id on the response.
    def call(env)
      # Honour a sanitized inbound X-Request-ID so a client or upstream service
      # can thread its own id through - a CR/LF, over-long or illegal-charset
      # value is rejected (never echoed) - else generate one. Thread it into the
      # logger NOW (thread-local, so a Puma worker thread never sees another
      # request's id), so every log line for this request carries it, and echo it
      # on the response whatever outcome the pipeline produced (200/404/500/413).
      request_id = Tina4::Log.sanitize_request_id(env["HTTP_X_REQUEST_ID"]) || SecureRandom.hex(4)
      Tina4::Log.set_request_id(request_id)
      # One CSP nonce per request, published on the thread-local (ADR-0088) so the
      # inline HTML body and the security middleware's CSP header name the SAME
      # value. Cleared in `ensure`, exactly like the request id (an overlapping
      # request on another thread never shares it).
      Tina4::Csp.set_current_nonce(Tina4::Csp.generate_nonce)
      # form_token() binds each token to this request's session (CSRF).
      Tina4::Frond.request_env = env

      begin
        result = dispatch_pipeline(env)
        result[1]["x-request-id"] = request_id if result.is_a?(Array) && result[1].is_a?(Hash)
        result
      ensure
        # The request pipeline installs the id before its first log and
        # clears it in `finally`/`ensure` after its last (Decision 12 /
        # LOG-Q03), so an overlapping request on another thread can never
        # observe a stale id from a request that already finished. The CSP
        # nonce has the same lifetime.
        Tina4::Log.clear_request_id
        Tina4::Csp.clear_current_nonce
        Tina4::Frond.request_env = nil
      end
    end

    # Run the dispatch pipeline. See REQUEST_STAGES / RESPONSE_STAGES above.
    #
    # Every branch this used to hold now lives in a named stage, so the only
    # control flow left here is "walk the list, stop when a stage answers".
    def dispatch_pipeline(env)
      ctx = DispatchContext.new(
        env: env,
        method: env["REQUEST_METHOD"],
        path: env["PATH_INFO"] || "/",
        started_at: Process.clock_gettime(Process::CLOCK_MONOTONIC),
        bypass_response_stages: false
      )

      response = nil
      REQUEST_STAGES.each do |stage|
        response = send(stage, ctx)
        break if response
      end

      unless ctx.bypass_response_stages
        RESPONSE_STAGES.each do |stage|
          replacement = send(stage, ctx, response)
          response = replacement if replacement
        end
      end

      # LAST, and unconditionally. RFC 9110 s9.3.2 applies to EVERY response
      # however it was produced - the swagger and static branches that skip the
      # stages above, AND anything those stages added.
      #
      # Running it FIRST was wrong twice over: the static branches skipped it
      # (the bug this group was created to fix), and in dev mode
      # dev_toolbar_inject then put 8.5KB of markup back into an
      # already-stripped HEAD response. CI caught the second one because it
      # sets TINA4_DEBUG; a local run without it did not.
      #
      # Running it last also makes Content-Length right: it reports the body
      # AFTER injection, which is exactly what the equivalent GET would send
      # (s9.3.2 SHOULD - same headers as the GET).
      ALWAYS_STAGES.each do |stage|
        replacement = send(stage, ctx, response)
        response = replacement if replacement
      end

      response
    rescue Tina4::Request::PayloadTooLarge => e
      # 413, not 500. PayloadTooLarge was raised by Request and rescued by
      # nobody, so it fell into the generic handler below and an oversized
      # upload answered "Internal Server Error" - which tells the caller to
      # retry the exact request that will fail again.
      #
      # Measured on Puma with a 1MB TINA4_MAX_UPLOAD_SIZE and an 8MB body:
      # HTTP 500, and the same for a chunked body. Memory stayed flat (Puma
      # bounds the read), so unlike Node and Python this was only ever the
      # status code - but the status code is what a client acts on.
      body = JSON.generate({ "error" => e.message })
      [413, { "content-type" => "application/json",
              "content-length" => body.bytesize.to_s }, [body]]
    rescue => e
      handle_500(e, env)
    end

    # Dispatch a pre-built Request through the Rack app and return the Rack response triple.
    # Useful for testing and embedding without starting an HTTP server.
    def handle(request)
      env = request.env
      env["rack.input"].rewind if env["rack.input"].respond_to?(:rewind)
      call(env)
    end

    private

    # Order: POST-MATCH globals -> auth gate -> the route's OWN middleware.
    #
    # The globals run BEFORE the gate so a rate limiter can throttle a
    # brute-force login and an access log records the 401 - neither is possible
    # if they only run on authenticated requests. That is what every mainstream
    # framework does: Django ships CsrfViewMiddleware ahead of
    # AuthenticationMiddleware and enforces auth in a view decorator after all
    # MIDDLEWARE, Laravel runs the `web` group before the `auth` route
    # middleware, ASP.NET puts UseAuthorization last before the endpoint. Ruby
    # and Python ran the gate first; Node and PHP did not. Aligned on the
    # mainstream answer (ADR-0012).
    #
    # The route's OWN middleware stays AFTER the gate, so middleware attached to
    # a secured route never processes an unauthenticated request.
    # Run a matched route. See ROUTE_STAGES in DispatchPipeline.
    #
    # Was cyclomatic complexity 24 in one 118-line function; the same two-phase
    # shape as #call, so it gets the same treatment - short-circuit stages
    # first, then invoke and finalise.
    def handle_route(env, route, path_params, pre_request = nil, pre_response = nil)
      ctx = RouteContext.new(
        env: env, route: route, path_params: path_params,
        pre_request: pre_request, pre_response: pre_response
      )

      ROUTE_STAGES.each do |stage|
        short_circuit = send(stage, ctx)
        return short_circuit if short_circuit
      end

      finalise_route_response(ctx, invoke_route_handler(ctx))
    end

    def try_static(path, env = nil)
      # Files are looked up by the DECODED path (a file named "my file.txt" is
      # requested as /my%20file.txt), and every check below runs on it, so an
      # encoded "..", "/" or backslash is refused like a literal one.
      path = static_lookup_path(path)
      return nil if path.nil? || path.include?("..")

      # Security: never serve a dotfile (.env, .git/config, .htpasswd, ...).
      # Reject any leading-dot segment in the REQUEST path before touching the
      # filesystem; #confined_static_file re-checks the RESOLVED path so a symlink
      # pointing AT a dotfile inside the public dir is refused too.
      return nil if hidden_segment?(path)

      # The framework ships the Swagger UI as STATIC assets under
      # lib/tina4/public/swagger/. Static serving is independent of the gated
      # /swagger handler, so without this check the UI stays reachable in
      # production via '/swagger/index.html' or '/swagger/oauth2-redirect.html'
      # even when swagger is disabled -- silently bypassing
      # TINA4_SWAGGER_ENABLED / TINA4_DEBUG. (A bare '/swagger' and '/swagger/'
      # are already intercepted by the gated handler, which is why this leak hid.)
      # Every run of slashes counts as one here, as the file lookup below reads
      # it: "//swagger/index.html" must meet the same gate as "/swagger/...".
      normalised_path = "/#{path}".squeeze("/")
      if (normalised_path == "/swagger" || normalised_path.start_with?("/swagger/")) &&
         !Tina4::Swagger.enabled?
        return nil
      end

      # TINA4_PUBLIC_DIR override is honoured first (ST-PUBLICDIR-ENV-PARTIAL),
      # then the pre-computed project + framework roots.
      roots = @static_roots
      custom = ENV["TINA4_PUBLIC_DIR"]
      roots = [custom] + roots if custom && !custom.empty?

      roots.each do |root|
        served = confined_static_file(root, path, env)
        return served if served

        # Only try index.html for directory-like paths
        if path.end_with?("/") || !path.include?(".")
          served = confined_static_file(root, File.join(path, "index.html"), env)
          return served if served
        end
      end
      nil
    end

    # Serve a file under `root` ONLY when its REAL path stays confined under the
    # real `root` (realpath + trailing separator, ADR-0050) and names no dotfile
    # segment. File.realpath follows symlinks and collapses `..`, so a symlink
    # pointing outside, a sibling-prefix dir (publicsecret) and a `..` escape all
    # fail the containment a bare string check would miss. Returns the Rack
    # response triple, or nil when the file is absent, escapes, or is hidden.
    def confined_static_file(root, rel_path, env)
      real_dir = File.realpath(root)
      real_path = File.realpath(File.join(root, rel_path))
      return nil unless File.file?(real_path)
      return nil unless real_path.start_with?(real_dir + File::SEPARATOR)

      relative = real_path[(real_dir.length + 1)..] || ""
      return nil if hidden_segment?(relative)

      serve_static_file(real_path, env)
    rescue SystemCallError
      # realpath raises when a path component is missing — a plain 404, not an error.
      nil
    end

    # Whether any separator-delimited segment of `path` is hidden (begins with a
    # dot). Refuses `.env`/`.git`; a `..` segment also begins with a dot.
    # The request path percent-decoded for a filesystem lookup, or nil when it
    # must not be looked up. "+" stays "+" (a literal plus in a path, never a
    # space). A path that decodes to a control character (NUL, CR, LF, ...) or
    # to invalid UTF-8 never names a servable file.
    def static_lookup_path(path)
      decoded = path.to_s.b.gsub(/%\h\h/) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8)
      return nil unless decoded.valid_encoding?
      return nil if decoded.match?(/[\x00-\x1F\x7F]/)

      decoded
    end

    def hidden_segment?(path)
      path.split(File::SEPARATOR).any? { |segment| !segment.empty? && segment.start_with?(".") }
    end

    # Serve a static asset with cache-revalidation semantics (parity with the
    # Python master). A static file may be cached by the browser but MUST be
    # revalidated before use, so a redeployed asset reaches the browser on the
    # next load without a manual hard refresh — and an unchanged asset costs a
    # cheap 304 round-trip, not a re-download.
    #
    # Validators are derived from the file's mtime + size (a weak ETag) plus a
    # Last-Modified date, so we never have to read/hash the bytes to build them.
    # When the request already carries a matching validator (If-None-Match, or
    # If-Modified-Since not older than the file) we answer a bare 304 with no
    # body. Stdlib only — no new dependency.
    def serve_static_file(full_path, env = nil)
      ext = File.extname(full_path).downcase
      content_type = Tina4::Response::MIME_TYPES[ext] || "application/octet-stream"

      stat = File.stat(full_path)
      # Format PINNED across all four frameworks (feature 40, CE-DEC-02):
      # decimal `W/"<size>-<mtime>"`, integer-second mtime - a client behind
      # a reverse proxy sees an identical validator for the same file
      # regardless of backend language.
      etag = %(W/"#{stat.size}-#{stat.mtime.to_i}")
      last_modified = stat.mtime.httpdate

      headers = {
        "content-type" => content_type,
        "cache-control" => "no-cache, must-revalidate",
        "etag" => etag,
        "last-modified" => last_modified
      }

      if env && static_not_modified?(env, etag, stat.mtime)
        # 304 carries the validators (RFC 9110 §15.4.5) but NO body.
        return [304, {
          "cache-control" => "no-cache, must-revalidate",
          "etag" => etag,
          "last-modified" => last_modified
        }, []]
      end

      [200, headers, [File.binread(full_path)]]
    end

    # Decide whether a conditional GET for a static asset can be answered 304.
    # If-None-Match takes precedence over If-Modified-Since (RFC 9110 §13.1.3);
    # ETag comparison is weak (a leading `W/` is ignored on either side).
    def static_not_modified?(env, etag, mtime)
      if_none_match = env["HTTP_IF_NONE_MATCH"]
      if if_none_match && !if_none_match.empty?
        # Shared with the dynamic conditional-GET path (#etag_matches? in
        # DispatchPipeline, feature 40) so both use IDENTICAL RFC-7232
        # weak-comparison semantics.
        return etag_matches?(if_none_match, etag)
      end

      if_modified_since = env["HTTP_IF_MODIFIED_SINCE"]
      if if_modified_since && !if_modified_since.empty?
        begin
          # HTTP dates have 1-second resolution — compare at whole seconds so a
          # sub-second mtime never spuriously looks "newer" than the client copy.
          return mtime.to_i <= Time.httpdate(if_modified_since).to_i
        rescue ArgumentError
          return false # Unparseable date — treat as no validator, serve the body.
        end
      end

      false
    end

    # Normalise an ETag for weak comparison: drop a leading `W/` and surrounding
    # whitespace so `W/"abc"` and `"abc"` compare equal.
    def weak_etag_value(tag)
      tag.to_s.strip.sub(/\AW\//, "")
    end

    def serve_swagger_ui
      # Honour the documented production on/off switch (TINA4_SWAGGER_ENABLED,
      # else TINA4_DEBUG) — before v3.13.40 this was never checked and /swagger
      # (the full API surface) was served unconditionally in production.
      return [404, { "content-type" => "text/plain" }, ["Not Found"]] unless Tina4::Swagger.enabled?

      # The UI assets load from a CDN by default (keeps the framework
      # zero-dependency — no vendored ~1.4MB swagger-ui-dist). Air-gapped
      # deployments point TINA4_SWAGGER_UI_CDN at a self-hosted mirror.
      cdn = (ENV["TINA4_SWAGGER_UI_CDN"] || "https://cdn.jsdelivr.net/npm/swagger-ui-dist@5").sub(%r{/+\z}, "")
      # ADR-0088: nonce the inline bootstrap <script> so it runs under the strict
      # default CSP. The external <script src>/<link> need none ('self' allows
      # same-origin; a CDN still needs TINA4_CSP to list its host).
      nonce = Tina4::Csp.current_nonce
      html = <<~HTML
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="UTF-8">
          <title>API Documentation</title>
          <link rel="stylesheet" href="#{cdn}/swagger-ui.css">
        </head>
        <body>
          <div id="swagger-ui"></div>
          <script src="#{cdn}/swagger-ui-bundle.js"></script>
          <script nonce="#{nonce}">
            SwaggerUIBundle({ url: '/swagger/openapi.json', dom_id: '#swagger-ui' });
          </script>
        </body>
        </html>
      HTML
      [200, { "content-type" => "text/html; charset=utf-8" }, [html]]
    end

    def serve_openapi_json
      return [404, { "content-type" => "application/json; charset=utf-8" }, ['{"error":"Not Found"}']] unless Tina4::Swagger.enabled?

      # Regenerate per request — DevReload adds routes in-process (same PID), so
      # a memoized spec would go stale until restart. Swagger.generate is cheap.
      [200, { "content-type" => "application/json; charset=utf-8" }, [JSON.generate(Tina4::Swagger.generate)]]
    end

    # The ONE JSON error envelope for a negotiated 403/404/500 (ERR-DEC-02).
    #
    # Reuses the existing Tina4::Response.error_response envelope
    # (error: true, code, message, status) already shared by app-level
    # response.error() calls, plus request_id for correlation (feature 43,
    # ERR-404-REQUESTID) - the SAME shape Python/PHP/Node build.
    ERROR_CODE_NAMES = {
      401 => "UNAUTHORIZED", 403 => "FORBIDDEN", 404 => "NOT_FOUND", 500 => "INTERNAL_SERVER_ERROR"
    }.freeze

    def error_json_body(status, message, request_id)
      Tina4::Response.error_response(
        ERROR_CODE_NAMES[status] || "HTTP_#{status}", message, status
      ).merge(request_id: request_id)
    end

    # Build the 403 a legacy per-route auth_handler gets. ERR-DEC-01/
    # ERR-DEC-02: negotiated on Accept - a JSON API client gets the canonical
    # JSON envelope directly (no template attempt at all); a browser gets the
    # SAME errors/403.twig-or-fallback HTML path 404/500 use. The path is
    # escaped before it ever reaches the template (Ruby's Frond does not
    # auto-escape {{ }} output - same reflected-path XSS class feature 127
    # already fixed for #handle_404; this closes the SAME gap on 403).
    def handle_403(path = "", accept = "")
      request_id = Tina4::Log.get_request_id || "-"
      if Tina4::Template.wants_json?(accept)
        return [403, { "content-type" => "application/json" }, [JSON.generate(error_json_body(403, "Forbidden", request_id))]]
      end

      body = begin
        Tina4::Template.render_error(403, { "path" => CGI.escapeHTML(path.to_s), "request_id" => request_id })
      rescue StandardError
        "403 Forbidden"
      end
      [403, { "content-type" => "text/html" }, [body]]
    end

    def handle_404(path, accept = "")
      # Try serving a template file (e.g. /hello -> src/templates/pages/hello.twig)
      template_response = try_serve_template(path)
      return template_response if template_response

      # Show landing page for GET "/" — but ONLY in dev mode.
      # Production never shows it, so the framework version, dev-admin link,
      # and gallery never leak to real users. Symmetric with /__dev/* gating.
      return render_landing_page if path == "/" && dev_mode?

      Tina4::Log.warning("404 Not Found: #{path}")
      request_id = Tina4::Log.get_request_id || "-"

      # ERR-DEC-02: a JSON API client gets the JSON error body directly - no
      # need to even try the HTML template. ERR-404-REQUESTID: the id now
      # rides in the body too (the response header already carries it
      # unconditionally, feature 43).
      if Tina4::Template.wants_json?(accept)
        return [404, { "content-type" => "application/json" }, [JSON.generate(error_json_body(404, "Not Found", request_id))]]
      end

      # DEVADMIN-DEC-04 (feature 127): the error page reflects the request path
      # into HTML and the Twig error template does NOT auto-escape, so a crafted
      # /x<script> path would run script in the response origin. Escape it here
      # (same reflected-request-path XSS class as the dev-toolbar fix).
      body = begin
        Tina4::Template.render_error(404, { "path" => CGI.escapeHTML(path.to_s), "request_id" => request_id })
      rescue StandardError
        "404 Not Found"
      end
      [404, { "content-type" => "text/html" }, [body]]
    end

    # Honour TINA4_TEMPLATE_ROUTING=off|false|0|no|disabled as an explicit
    # kill switch. Default: enabled. Drop a file in src/templates/pages/ and
    # it serves at the matching URL — the zero-config Tina4 convention.
    def template_auto_routing_enabled?
      val = ENV.fetch("TINA4_TEMPLATE_ROUTING", "on").to_s.strip.downcase
      !%w[off false 0 no disabled].include?(val)
    end

    def try_serve_template(path)
      tpl_file = resolve_template(path)
      return nil unless tpl_file

      templates_dir = File.join(@root_dir, "src", "templates")
      body = Tina4::Template.render(tpl_file, {}) rescue File.read(File.join(templates_dir, tpl_file))
      [200, { "content-type" => "text/html" }, [body]]
    end

    # Resolve a URL path to a template file in src/templates/pages/.
    #
    # Only files inside ``src/templates/pages/`` auto-route from a URL.
    # Anything in ``src/templates/`` outside ``pages/`` (partials, layouts,
    # base.twig, errors, components) is never served standalone — those
    # remain renderable via {% include %} / {% extends %} / explicit render
    # calls but never auto-serve from a URL.
    #
    # Files starting with ``_`` (e.g. pages/_helper.twig) are always skipped
    # even within pages/ — Hugo/Jekyll convention for private partials.
    #
    # Dev mode: checks filesystem every time for live changes.
    # Production: uses a cached lookup built once at startup.
    #
    # The whole feature can be turned off with ``TINA4_TEMPLATE_ROUTING=off``.
    def resolve_template(path)
      return nil unless template_auto_routing_enabled?

      clean_path = path.sub(%r{^/}, "")
      clean_path = "index" if clean_path.empty?

      # Skip underscore-prefixed segments — private files even within pages/.
      return nil if clean_path.split("/").any? { |seg| seg.start_with?("_") }
      # ADR-0082: a "." / ".." segment (or a backslash) could walk out of
      # pages/ - the only directory that auto-routes. Refuse it outright.
      return nil if clean_path.include?("\\") || clean_path.split("/", -1).any? { |seg| ["", ".", ".."].include?(seg) }

      is_dev = %w[true 1 yes].include?(ENV.fetch("TINA4_DEBUG", "false").downcase)

      if is_dev
        pages_dir = File.join(@root_dir, "src", "templates", "pages")
        %w[.twig .html].each do |ext|
          candidate_inside_pages = clean_path + ext
          if File.file?(File.join(pages_dir, candidate_inside_pages))
            return File.join("pages", candidate_inside_pages)
          end
        end
        return nil
      end

      # Production: cached lookup
      @template_cache ||= build_template_cache
      @template_cache[clean_path]
    end

    # Scan src/templates/pages/ once and build url_path -> template_file lookup.
    # Only files under pages/ are eligible — partials, layouts, base.twig,
    # errors etc. remain renderable via explicit render calls but never
    # auto-serve from a URL.
    def build_template_cache
      cache = {}
      pages_dir = File.join(@root_dir, "src", "templates", "pages")
      return cache unless File.directory?(pages_dir)

      Dir.glob(File.join(pages_dir, "**", "*.{twig,html}")).each do |f|
        rel_inside_pages = f.sub(pages_dir + File::SEPARATOR, "").tr("\\", "/")
        # Skip private files even within pages/ (e.g. pages/_helper.twig)
        next if rel_inside_pages.split("/").any? { |seg| seg.start_with?("_") }
        url_path = rel_inside_pages.sub(/\.(twig|html)$/, "")
        rel_from_templates = "pages/#{rel_inside_pages}"
        cache[url_path] ||= rel_from_templates
      end
      cache
    end

    def render_landing_page
      port = ENV["PORT"] || "7145"
      # One CSP nonce for this response (ADR-0088): the <style>/<script> below
      # carry it, and the security middleware names the SAME value in the CSP
      # header. No inline style=/onclick= — a nonce covers a <style>/<script>
      # ELEMENT but never a style or event-handler ATTRIBUTE, so every style
      # lives in a class and every handler is bound with addEventListener.
      nonce = Tina4::Csp.current_nonce

      # Check deployed state for each gallery item
      project_src = File.join(@root_dir, "src")
      gallery_items = [
        { id: "rest-api", name: "REST API", desc: "A simple JSON API with GET and POST endpoints", icon: "&#128640;", accent: "red", try_url: "/api/gallery/hello", file_check: "routes/api/gallery_hello.rb" },
        { id: "orm", name: "ORM", desc: "Product model with CRUD endpoints", icon: "&#128451;", accent: "green", try_url: "/api/gallery/products", file_check: "routes/api/gallery_products.rb" },
        { id: "auth", name: "Auth", desc: "JWT login form with token display", icon: "&#128274;", accent: "purple", try_url: "/gallery/auth", file_check: "routes/api/gallery_auth.rb" },
        { id: "queue", name: "Queue", desc: "Background job producer and consumer", icon: "&#9889;", accent: "red", try_url: "/api/gallery/queue/produce", file_check: "routes/api/gallery_queue.rb" },
        { id: "templates", name: "Templates", desc: "Twig template with dynamic data", icon: "&#128196;", accent: "green", try_url: "/gallery/page", file_check: "routes/gallery_page.rb" },
        { id: "database", name: "Database", desc: "Raw SQL queries with the Database class", icon: "&#128225;", accent: "purple", try_url: "/api/gallery/db/tables", file_check: "routes/api/gallery_db.rb" },
        { id: "error-overlay", name: "Error Overlay", desc: "See the rich debug error page with stack trace", icon: "&#128165;", accent: "red", try_url: "/api/gallery/crash", file_check: "routes/api/gallery_crash.rb" }
      ]

      gallery_cards = gallery_items.map do |item|
        deployed = File.file?(File.join(project_src, item[:file_check]))
        deployed_badge = deployed ? '<span class="deployed-badge">DEPLOYED</span>' : ''
        try_btn = if deployed
                    %(<a href="#{item[:try_url]}" class="gbtn gbtn-try" target="_blank">Try It</a>)
                  else
                    %(<button class="gbtn gbtn-deploy" data-gallery-deploy data-id="#{item[:id]}" data-try-url="#{item[:try_url]}">Deploy &amp; Try</button>)
                  end
        view_btn = %(<button class="gbtn gbtn-view" data-gallery-view data-id="#{item[:id]}">View</button>)

        <<~CARD
          <div class="gallery-card">
              <div class="accent accent-#{item[:accent]}"></div>
              #{deployed_badge}
              <div class="icon">#{item[:icon]}</div>
              <h3>#{item[:name]}</h3>
              <p>#{item[:desc]}</p>
              <div class="gallery-card-actions">#{try_btn}#{view_btn}</div>
          </div>
        CARD
      end.join

      html = <<~HTML
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Tina4Ruby</title>
        <style nonce="#{nonce}">
        *{margin:0;padding:0;box-sizing:border-box}
        body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;background:#0f172a;color:#e2e8f0;min-height:100vh;display:flex;flex-direction:column;align-items:center;position:relative}
        .bg-watermark{position:fixed;bottom:-5%;right:-5%;width:45%;opacity:0.04;pointer-events:none;z-index:0}
        .hero{text-align:center;z-index:1;padding:3rem 2rem 2rem}
        .logo{width:120px;height:120px;margin-bottom:1.5rem}
        h1{font-size:3rem;font-weight:700;margin-bottom:0.25rem;letter-spacing:-1px}
        .tagline{color:#64748b;font-size:1.1rem;margin-bottom:2rem}
        .actions{display:flex;gap:0.75rem;justify-content:center;flex-wrap:wrap;margin-bottom:2.5rem}
        .btn{padding:0.6rem 1.5rem;border-radius:0.5rem;font-size:0.9rem;font-weight:600;cursor:pointer;text-decoration:none;transition:all 0.15s;border:1px solid #334155;color:#94a3b8;background:transparent;min-width:140px;text-align:center;display:inline-block}
        .btn:hover{border-color:#64748b;color:#e2e8f0}
        .status{display:flex;gap:2rem;justify-content:center;align-items:center;color:#64748b;font-size:0.85rem;margin-bottom:1.5rem}
        .status .dot{width:8px;height:8px;border-radius:50%;background:#22c55e;display:inline-block;margin-right:0.4rem}
        .footer{color:#334155;font-size:0.8rem;letter-spacing:0.5px}
        .section{z-index:1;width:100%;max-width:800px;padding:0 2rem;margin-bottom:2.5rem}
        .card{background:#1e293b;border-radius:0.75rem;padding:2rem;border:1px solid #334155}
        .card h2{font-size:1.4rem;font-weight:600;margin-bottom:1.25rem;color:#e2e8f0}
        .code-block{background:#0f172a;border-radius:0.5rem;padding:1.25rem;overflow-x:auto;font-family:'SF Mono',SFMono-Regular,Consolas,'Liberation Mono',Menlo,monospace;font-size:0.85rem;line-height:1.6;color:#4ade80;border:1px solid #1e293b}
        .gallery{z-index:1;width:100%;max-width:900px;padding:0 2rem;margin-bottom:3rem}
        .gallery h2{font-size:1.4rem;font-weight:600;margin-bottom:1.25rem;color:#e2e8f0;text-align:center}
        .gallery-card{background:#1e293b;border:1px solid #334155;border-radius:0.75rem;padding:1.5rem;position:relative;overflow:hidden}
        .gallery-card .accent{position:absolute;top:0;left:0;right:0;height:3px}
        .gallery-card .accent-red{background:#CC342D}
        .gallery-card .accent-green{background:#22c55e}
        .gallery-card .accent-purple{background:#a78bfa}
        .gallery-card .icon{font-size:1.5rem;margin-bottom:0.75rem}
        .gallery-card h3{font-size:1rem;font-weight:600;margin-bottom:0.5rem;color:#e2e8f0}
        .gallery-card p{font-size:0.85rem;color:#94a3b8;line-height:1.5}
        .gbtn{padding:0.35rem 0.75rem;border-radius:0.375rem;font-size:0.75rem;font-weight:600;cursor:pointer;text-decoration:none;border:none;transition:all 0.15s}
        .gbtn-try{background:#22c55e;color:#fff}
        .gbtn-try:hover{background:#16a34a}
        .gbtn-deploy{background:#CC342D;color:#fff}
        .gbtn-deploy:hover{background:#a12a24}
        .gbtn-view{background:transparent;color:#94a3b8;border:1px solid #334155}
        .gbtn-view:hover{border-color:#64748b;color:#e2e8f0}
        .view-modal{display:none;position:fixed;top:0;left:0;right:0;bottom:0;background:rgba(0,0,0,0.7);z-index:10000;align-items:center;justify-content:center}
        .view-modal.active{display:flex}
        .view-modal-content{background:#1e293b;border:1px solid #334155;border-radius:0.75rem;padding:2rem;max-width:700px;width:90%;max-height:80vh;overflow-y:auto;position:relative}
        .view-modal-close{position:absolute;top:0.75rem;right:1rem;color:#94a3b8;cursor:pointer;font-size:1.25rem;background:none;border:none}
        .view-modal-close:hover{color:#e2e8f0}
        @keyframes wiggle{0%{transform:rotate(0deg)}15%{transform:rotate(14deg)}30%{transform:rotate(-10deg)}45%{transform:rotate(8deg)}60%{transform:rotate(-4deg)}75%{transform:rotate(2deg)}100%{transform:rotate(0deg)}}
        .star-wiggle{display:inline-block;transform-origin:center}
        .tagline-sub{font-size:0.95rem;margin-top:-1rem}
        .deployed-badge{position:absolute;top:0.75rem;right:0.75rem;background:#22c55e;color:#fff;font-size:0.65rem;padding:0.15rem 0.5rem;border-radius:0.25rem;font-weight:600}
        .gallery-card-actions{display:flex;gap:0.5rem;margin-top:0.75rem}
        .gallery-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:1rem}
        .view-modal-title{margin-bottom:1rem;color:#e2e8f0}
        .vm-intro{color:#94a3b8;margin-bottom:1rem}
        .vm-file-list{list-style:none;padding:0}
        .vm-file{padding:0.25rem 0;color:#4ade80;font-family:monospace;font-size:0.85rem}
        .vm-tryurl{color:#94a3b8;margin-top:1rem}
        .vm-code{color:#38bdf8}
        .tok-comment{color:#64748b}
        .tok-kw{color:#c084fc}
        .tok-str{color:#4ade80}
        .tok-fn{color:#38bdf8}
        .tok-dec{color:#fbbf24}
        </style>
        </head>
        <body>
        <img src="/images/tina4-logo-icon.webp" class="bg-watermark" alt="">
        <div class="hero">
            <img src="/images/tina4-logo-icon.webp" class="logo" alt="Tina4">
            <h1>Tina4Ruby</h1>
            <p class="tagline">The Intelligent Native Application 4ramework</p>
            <p class="tagline tagline-sub">Simple. Fast. Human. &nbsp;|&nbsp; Built for AI. Built for you.</p>
            <div class="actions">
                <a href="https://tina4.com/ruby" class="btn" target="_blank">Website</a>
                <a href="/__dev" class="btn">Dev Admin</a>
                <a href="#gallery" class="btn">Gallery</a>
                <a href="https://github.com/tina4stack/tina4-ruby" class="btn" target="_blank">GitHub</a>
                <a href="https://github.com/tina4stack/tina4-ruby/stargazers" class="btn" target="_blank"><span class="star-wiggle">&#9734;</span> Star</a>
            </div>
            <div class="status">
                <span><span class="dot"></span>Server running</span>
                <span>Port #{port}</span>
                <span>v#{Tina4::VERSION}</span>
            </div>
            <p class="footer">Zero dependencies &middot; Convention over configuration</p>
        </div>
        <div class="section">
            <div class="card">
                <h2>Getting Started</h2>
                <pre class="code-block"><code><span class="tok-comment"># app.rb</span>
        <span class="tok-kw">require</span> <span class="tok-str">"tina4"</span>

        Tina4::Router.<span class="tok-fn">get</span>(<span class="tok-str">"/hello"</span>) <span class="tok-kw">do</span> |request, response|
          response.<span class="tok-fn">json</span>({ <span class="tok-dec">message:</span> <span class="tok-str">"Hello World!"</span> })
        <span class="tok-kw">end</span>

        Tina4::WebServer.new(<span class="tok-dec">port:</span> <span class="tok-fn">7145</span>).start  <span class="tok-comment"># starts on port 7145</span></code></pre>
            </div>
        </div>
        <div class="gallery">
            <h2 id="gallery">Gallery</h2>
            <div class="gallery-grid">
                #{gallery_cards}
            </div>
        </div>
        <div class="view-modal" id="viewModal">
            <div class="view-modal-content">
                <button class="view-modal-close" data-modal-close>&times;</button>
                <h3 id="viewModalTitle" class="view-modal-title"></h3>
                <div id="viewModalBody"></div>
            </div>
        </div>
        <script nonce="#{nonce}">
        function deployGallery(btn, name, tryUrl) {
            if (!confirm('Deploy the "' + name + '" gallery example into your project?')) return;
            btn.disabled = true;
            btn.textContent = 'Deploying...';
            fetch('/__dev/api/gallery/deploy', {
                method: 'POST',
                headers: {'Content-Type': 'application/json'},
                body: JSON.stringify({ name: name })
            }).then(function(r) { return r.json(); }).then(function(d) {
                if (d.error) {
                    alert('Deploy failed: ' + d.error);
                    btn.disabled = false;
                    btn.textContent = 'Deploy & Try';
                } else {
                    // Wait for the newly deployed route to become reachable before navigating
                    var attempts = 0;
                    var maxAttempts = 5;
                    function pollRoute() {
                        fetch(tryUrl, {method: 'HEAD'}).then(function() {
                            window.open(tryUrl, '_blank');
                        }).catch(function() {
                            attempts++;
                            if (attempts < maxAttempts) {
                                setTimeout(pollRoute, 500);
                            } else {
                                window.open(tryUrl, '_blank');
                            }
                        });
                    }
                    setTimeout(pollRoute, 500);
                }
            }).catch(function(e) {
                alert('Deploy error: ' + e.message);
                btn.disabled = false;
                btn.textContent = 'Deploy & Try';
            });
        }
        function viewGallery(name) {
            fetch('/__dev/api/gallery').then(function(r) { return r.json(); }).then(function(d) {
                var item = (d.gallery || []).find(function(g) { return g.id === name; });
                if (!item) { alert('Gallery item not found'); return; }
                var title = document.getElementById('viewModalTitle');
                var body = document.getElementById('viewModalBody');
                title.textContent = item.name + ' — ' + item.description;
                var html = '<p class="vm-intro">Files that will be deployed:</p><ul class="vm-file-list">';
                (item.files || []).forEach(function(f) {
                    html += '<li class="vm-file">src/' + f + '</li>';
                });
                html += '</ul>';
                if (item.try_url) {
                    html += '<p class="vm-tryurl">Try URL: <code class="vm-code">' + item.try_url + '</code></p>';
                }
                body.innerHTML = html;
                document.getElementById('viewModal').classList.add('active');
            });
        }
        // CSP-clean wiring: no inline onclick handlers — bind every gallery
        // button from its data-* attributes (a nonce covers script elements, not
        // event-handler attributes).
        document.querySelectorAll('[data-gallery-deploy]').forEach(function(btn){
            btn.addEventListener('click', function(){
                deployGallery(btn, btn.dataset.id, btn.dataset.tryUrl);
            });
        });
        document.querySelectorAll('[data-gallery-view]').forEach(function(btn){
            btn.addEventListener('click', function(){ viewGallery(btn.dataset.id); });
        });
        document.querySelectorAll('[data-modal-close]').forEach(function(btn){
            btn.addEventListener('click', function(){
                document.getElementById('viewModal').classList.remove('active');
            });
        });
        document.getElementById('viewModal').addEventListener('click', function(e) {
            if (e.target === this) this.classList.remove('active');
        });
        (function(){
            var star=document.querySelector('.star-wiggle');
            if(!star)return;
            function doWiggle(){
                star.style.animation='wiggle 1.2s ease-in-out';
                star.addEventListener('animationend',function onEnd(){
                    star.removeEventListener('animationend',onEnd);
                    star.style.animation='none';
                    var delay=3000+Math.random()*15000;
                    setTimeout(doWiggle,delay);
                });
            }
            setTimeout(doWiggle,3000);
        })();
        </script>
        </body>
        </html>
      HTML

      [200, { "content-type" => "text/html; charset=utf-8" }, [html]]
    end

    def handle_500(error, env = nil)
      Tina4::Log.error("500 Internal Server Error: #{error.message}")
      Tina4::Log.error(error.backtrace&.first(10)&.join("\n"))

      # v3.13.7: surface route failures to observability (centralised
      # logging, APM, Sentry) BEFORE rendering the 500. Listeners get
      # the canonical {exception:, request:} pair — same shape as
      # Python / PHP / Node. Listener exceptions are swallowed +
      # warning-logged so a broken listener can't break the 500 page.
      begin
        request = env && env["tina4.request"]
        Tina4::Events.emit("tina4.request.error", {
          exception: error,
          request:   request
        })
      rescue StandardError => listener_err
        begin
          Tina4::Log.warning(
            "Listener for tina4.request.error raised: " \
            "#{listener_err.class}: #{listener_err.message}"
          )
        rescue StandardError
          # Log failures must never block the 500 render.
        end
      end

      # The canonical per-request id (set at the top of #call), so the id a
      # user reports off the 500 page matches the log lines and the
      # X-Request-ID response header - not a throwaway.
      request_id = Tina4::Log.get_request_id || SecureRandom.hex(4)
      accept = env && env["HTTP_ACCEPT"]

      # v3.13.7 SECURITY (CWE-209): production response body must NOT contain the
      # stack trace. The trace stays in Log.error above and reaches observability
      # via the tina4.request.error event. error_message is ALWAYS empty here -
      # never touch this: a JSON client's message field stays the generic
      # "Server Error" too, never the real exception (ERR-DEC-02).
      safe_response = lambda do
        if Tina4::Template.wants_json?(accept)
          next [500, { "content-type" => "application/json" }, [JSON.generate(error_json_body(500, "Server Error", request_id))]]
        end

        body = begin
          Tina4::Template.render_error(500, { "error_message" => "", "request_id" => request_id })
        rescue StandardError
          "500 Internal Server Error"
        end
        [500, { "content-type" => "text/html" }, [body]]
      end

      if dev_mode?
        # OVERLAY-DEC-03: guard the dev-overlay render. The call site sits INSIDE
        # this rescue, so if the overlay itself throws (a malformed frame, an
        # unrenderable request value) it would double-fault out of dispatch. Wrap it
        # and fall back to the same safe production page, so a broken overlay still
        # yields a bounded 500 — never a crash. The overlay itself is unaffected by
        # content negotiation (feature 126, out of scope here; CWE-209 stays locked).
        begin
          body = Tina4::ErrorOverlay.render_error_overlay(error, request: env)
          return [500, { "content-type" => "text/html" }, [body]]
        rescue StandardError => overlay_err
          begin
            Tina4::Log.warning(
              "Error overlay render failed, serving the safe page: " \
              "#{overlay_err.class}: #{overlay_err.message}"
            )
          rescue StandardError
            # Log failures must never block the 500 render.
          end
          return safe_response.call
        end
      end

      safe_response.call
    end

    # OVERLAY-DEC-04: unify the debug gate on the overlay module's is_debug_mode so
    # the error-overlay gate (and every other dev gate that reads dev_mode?) has ONE
    # definition, instead of recomputing Env.is_truthy(TINA4_DEBUG) separately.
    def dev_mode?
      Tina4::ErrorOverlay.is_debug_mode
    end

    # Whether to emit a per-request log line (v3.13.14). TINA4_LOG_REQUESTS
    # is the explicit control (true/false); when unset, request logging
    # follows dev mode (on under TINA4_DEBUG, off in production). Same
    # contract across all four frameworks.
    def request_logging_enabled?
      val = ENV["TINA4_LOG_REQUESTS"]
      return Tina4::Env.is_truthy(val) if val && !val.empty?

      dev_mode?
    end

    def websocket_upgrade?(env)
      upgrade = env["HTTP_UPGRADE"] || ""
      upgrade.downcase == "websocket"
    end

    def handle_websocket_upgrade(env, ws_route, ws_params)
      # Rack hijack is required for WebSocket upgrades
      unless env["rack.hijack"]
        Tina4::Log.warning("WebSocket upgrade requested but rack.hijack not available")
        return [426, { "content-type" => "text/plain" }, ["WebSocket upgrade requires rack.hijack support"]]
      end

      env["rack.hijack"].call
      socket = env["rack.hijack_io"]

      # Wire the route handler into the WebSocket engine events
      handler = ws_route.handler

      # Create a dedicated WebSocket *event* engine for this route so each
      # upgrade keeps its own isolated open/message/close handlers (the engine's
      # on() appends handlers, so a single shared event engine would cross-wire
      # routes).
      ws = Tina4::WebSocket.new

      # The connection itself is OWNED by a process-wide shared manager so that
      # broadcasts, rooms, the multi-instance backplane and the idle reaper span
      # every route's connections — not just this one per-socket event engine.
      # Mirrors Python's single WebSocketManager. The dev-reload channel uses its
      # own shared manager (Tina4::DevReload) so POST /__dev/api/reload reaches
      # every browser.
      dev_reload = ws_route.path == "/__dev_reload"
      manager = dev_reload ? Tina4::DevReload.manager : @websocket_engine

      ws.on(:open) do |connection|
        connection.params = ws_params
        handler.call(connection, :open, nil)
      end

      ws.on(:message) do |connection, data|
        handler.call(connection, :message, data)
      end

      ws.on(:close) do |connection|
        handler.call(connection, :close, nil)
      end

      ws.on(:error) do |connection, error|
        Tina4::Log.error("WebSocket error on #{ws_route.path}: #{error.message}")
      end

      # Per-route auth on the upgrade: a secured WS route (auth_required) needs a
      # valid JWT or the handshake is rejected (401, not accepted) by
      # handle_upgrade — after the origin allow-list, before the handshake. The
      # dev-reload channel is always public.
      auth_required = !dev_reload && ws_route.respond_to?(:auth_required) && ws_route.auth_required
      ws.handle_upgrade(env, socket, manager: manager, auth_required: auth_required)

      # Return async response (-1 signals Rack the response is handled via hijack)
      [-1, {}, []]
    end

    # Inject the CSP-clean dev toolbar into HTML responses in dev mode.
    #
    # tina4stack #115: the toolbar is CSP-clean - it carries NO inline `style=`,
    # NO `onclick=` (or any inline handler) and NO inline `<script>` block. All
    # styling lives in the external `/__dev/toolbar.css` stylesheet and every
    # interaction is wired via `addEventListener` in the external
    # `/__dev/toolbar.js`, so the toolbar renders under the framework's default
    # `default-src 'self'` CSP with no violations. Parity with PHP/Python/Node,
    # which serve the same external `/__dev/toolbar.{css,js}` assets.
    def inject_dev_overlay(body, request_info, ai_port: false)
      version = Tina4::VERSION
      # DEVADMIN-DEC-04 (feature 127): the toolbar rides EVERY text/html response
      # (including 404s), so the reflected request method/path/matched-pattern
      # MUST be HTML-escaped or a crafted path reflects <script> that runs in the
      # dev-server origin and can then drive every ungated /__dev mutation route.
      # (Parity with PHP htmlspecialchars and the Python master html.escape.)
      method = CGI.escapeHTML(request_info[:method].to_s)
      path = CGI.escapeHTML(request_info[:path].to_s)
      matched_pattern = CGI.escapeHTML(request_info[:matched_pattern].to_s)
      request_id = CGI.escapeHTML((Tina4::Log.get_request_id || "-").to_s)
      route_count = Tina4::Router.routes.length
      ruby_version = RUBY_VERSION

      # data-reload gates the live reloader in toolbar.js: "1" on the human dev
      # port, "0" on the AI/stable port (the JS early-returns before starting the
      # reloader when it is not "1"). Matches Python's render_dev_toolbar.
      # Also suppress on the dev-admin dashboard (any /__dev page): its SPA reloads
      # itself gently, so the toolbar's full-page reloader must not fire there --
      # otherwise saving from the editor reloads the whole dashboard.
      reload = (ai_port || request_info[:path].to_s.start_with?("/__dev")) ? "0" : "1"
      ai_badge = ai_port ? '<span class="t4-ai-badge">AI PORT</span>' : ""

      toolbar = <<~HTML.strip
        <link rel="stylesheet" href="/__dev/toolbar.css">
        <div id="tina4-dev-toolbar" data-reload="#{reload}">
            #{ai_badge}<span id="tina4-ver-btn" title="Click to check for updates">Tina4 v#{version}</span>
            <div id="tina4-ver-modal">
              <div class="t4-modal-head">
                <strong class="t4-modal-title">Version Info</strong>
                <span id="tina4-ver-close" class="t4-x">&times;</span>
              </div>
              <div id="tina4-ver-body">
                <div>Current: <strong class="t4-ok">v#{version}</strong></div>
                <div id="tina4-ver-latest" class="t4-dim">Checking for updates...</div>
              </div>
            </div>
            <span class="t4-green">#{method}</span>
            <span>#{path}</span>
            <span class="t4-arrow">&rarr; #{matched_pattern}</span>
            <span class="t4-yellow">req:#{request_id}</span>
            <span class="t4-blue">#{route_count} routes</span>
            <span class="t4-dim">Ruby #{ruby_version}</span>
            <a href="#" id="tina4-dash-link" class="t4-dash">Dashboard &#8599;</a>
            <span id="tina4-bar-close" class="t4-x t4-bar-close">&#10005;</span>
        </div>
        <script src="/__dev/toolbar.js"></script>
      HTML

      if body.include?("</body>")
        body.sub("</body>", "#{toolbar}\n</body>")
      else
        body + "\n" + toolbar
      end
    end

    # CSS for the injected dev toolbar. Served as an external stylesheet (see
    # DevAdmin.handle_request) so the toolbar carries no inline `style=` and
    # stays CSP-clean under a strict `default-src 'self'`.
    def self.toolbar_css
      <<~CSS
        #tina4-dev-toolbar{position:fixed;bottom:0;left:0;right:0;background:#333;color:#fff;font-family:monospace;font-size:12px;padding:6px 16px;z-index:99999;display:flex;align-items:center;gap:16px}
        #tina4-dev-toolbar a{text-decoration:none}
        .t4-ai-badge{background:#7c3aed;color:#fff;font-size:10px;padding:1px 6px;border-radius:3px;font-weight:bold}
        #tina4-ver-btn{color:#d32f2f;font-weight:bold;cursor:pointer;text-decoration:underline dotted}
        #tina4-ver-modal{display:none;position:fixed;bottom:3rem;left:1rem;background:#1e1e2e;border:1px solid #d32f2f;border-radius:8px;padding:16px 20px;z-index:100000;min-width:320px;box-shadow:0 8px 32px rgba(0,0,0,.5);font-family:monospace;font-size:13px;color:#cdd6f4}
        .t4-modal-head{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
        .t4-modal-title{color:#89b4fa}
        #tina4-ver-body{line-height:1.8}
        .t4-x{cursor:pointer;color:#888}
        .t4-bar-close{margin-left:8px}
        .t4-green{color:#4caf50}
        .t4-dim{color:#888}
        .t4-arrow{color:#666}
        .t4-yellow{color:#ffeb3b}
        .t4-blue{color:#90caf9}
        .t4-ok{color:#a6e3a1}
        .t4-warn{color:#f9e2af}
        .t4-err{color:#f38ba8}
        .t4-purple{color:#cba6f7}
        .t4-link{color:#89b4fa}
        .t4-code{background:#313244;padding:2px 6px;border-radius:3px}
        .t4-note{margin-top:6px}
        .t4-dash{color:#ef9a9a;margin-left:auto;cursor:pointer}
        #tina4-dev-panel{position:fixed;top:3rem;left:0;right:0;bottom:2rem;z-index:99998;transition:all .2s}
        #tina4-dev-panel iframe{width:100%;height:100%;border:1px solid #CC342D;border-radius:.5rem;box-shadow:0 8px 32px rgba(0,0,0,.5);background:#0f172a}
      CSS
    end

    # JS for the injected dev toolbar - the version-check modal, the dashboard
    # overlay, and the WebSocket-primary live reloader. Served as an external
    # script (see DevAdmin.handle_request) so the toolbar carries no inline
    # handlers or `<script>` and stays CSP-clean. Every handler is wired via
    # addEventListener; the reloader only starts when the toolbar's `data-reload`
    # attribute is "1" (reload not suppressed for this request). Mirrors the
    # Python master's injected client and the PHP external toolbar.js exactly.
    def self.toolbar_js
      poll_interval_ms = (ENV["TINA4_DEV_POLL_INTERVAL"] || "3000").to_i
      poll_interval_ms = 3000 if poll_interval_ms <= 0
      <<~JS
        (function () {
            var bar = document.getElementById('tina4-dev-toolbar');
            if (!bar) { return; }

            var modal = document.getElementById('tina4-ver-modal');
            function upToDate(el, latest) {
                el.className = 't4-ok';
                el.innerHTML = 'Latest: <strong class="t4-ok">v' + latest + '</strong> &mdash; You are up to date!';
            }
            // A check that did not happen is not a clean bill of health. The
            // server sends latest: null when it could not reach the registry,
            // and saying so is the whole point -- "up to date" here would be a
            // guess dressed as a fact.
            function couldNotCheck(el, why) {
                el.className = 't4-err';
                el.textContent = 'Could not check for updates' + (why ? ' (' + why + ')' : '');
            }
            function checkVersion() {
                if (modal.style.display === 'block') { modal.style.display = 'none'; return; }
                modal.style.display = 'block';
                var el = document.getElementById('tina4-ver-latest');
                el.className = 't4-dim';
                el.textContent = 'Checking for updates...';
                fetch('/__dev/api/version-check').then(function (r) { return r.json(); }).then(function (d) {
                    var latest = d.latest, current = d.current;
                    // A check that did not happen says so -- act on a missing
                    // latest before comparing, so a null never falls into the
                    // up-to-date branch.
                    if (!latest) { couldNotCheck(el, d.error); return; }
                    if (latest === current) { upToDate(el, latest); return; }
                    var cP = current.split('.').map(Number), lP = latest.split('.').map(Number);
                    var isNewer = false, i, c, l;
                    for (i = 0; i < Math.max(cP.length, lP.length); i++) { c = cP[i] || 0; l = lP[i] || 0; if (l > c) { isNewer = true; break; } if (l < c) { break; } }
                    var isAhead = false;
                    if (!isNewer) { for (i = 0; i < Math.max(cP.length, lP.length); i++) { var c2 = cP[i] || 0, l2 = lP[i] || 0; if (c2 > l2) { isAhead = true; break; } if (c2 < l2) { break; } } }
                    if (isNewer) {
                        var breaking = (lP[0] !== cP[0] || lP[1] !== cP[1]);
                        el.className = '';
                        el.innerHTML = 'Latest: <strong class="t4-warn">v' + latest + '</strong>';
                        if (breaking) {
                            el.innerHTML += '<div class="t4-err t4-note">&#9888; Major/minor version change &mdash; check the <a href="https://github.com/tina4stack/tina4-ruby/releases" target="_blank" class="t4-link">changelog</a> for breaking changes before upgrading.</div>';
                        } else {
                            el.innerHTML += '<div class="t4-warn t4-note">Patch update available. Run: <code class="t4-code">gem install tina4ruby</code></div>';
                        }
                    } else if (isAhead) {
                        el.className = 't4-purple';
                        el.innerHTML = 'You are running <strong class="t4-purple">v' + current + '</strong> (ahead of RubyGems <strong>v' + latest + '</strong> &mdash; not yet published).';
                    } else {
                        upToDate(el, latest);
                    }
                }).catch(function () {
                    el.className = 't4-err';
                    el.textContent = 'Could not check for updates (offline?)';
                });
            }
            var verBtn = document.getElementById('tina4-ver-btn');
            if (verBtn) { verBtn.addEventListener('click', checkVersion); }
            var verClose = document.getElementById('tina4-ver-close');
            if (verClose) { verClose.addEventListener('click', function () { modal.style.display = 'none'; }); }
            var barClose = document.getElementById('tina4-bar-close');
            if (barClose) { barClose.addEventListener('click', function () { bar.style.display = 'none'; }); }

            var STATE_KEY = 'tina4_dev_overlay_open';
            function buildOverlay() {
                var c = document.createElement('div');
                c.id = 'tina4-dev-panel';
                var f = document.createElement('iframe');
                f.src = '/__dev';
                c.appendChild(f);
                document.body.appendChild(c);
                return c;
            }
            function toggleOverlay(e) {
                if (e) { e.preventDefault(); }
                var p = document.getElementById('tina4-dev-panel');
                if (p) {
                    var hide = p.style.display !== 'none';
                    p.style.display = hide ? 'none' : 'block';
                    try { localStorage.setItem(STATE_KEY, hide ? '0' : '1'); } catch (_) {}
                    return;
                }
                buildOverlay();
                try { localStorage.setItem(STATE_KEY, '1'); } catch (_) {}
            }
            var dash = document.getElementById('tina4-dash-link');
            if (dash) { dash.addEventListener('click', toggleOverlay); }
            try {
                if (location.pathname.indexOf('/__dev') !== 0
                    && localStorage.getItem(STATE_KEY) === '1'
                    && !document.getElementById('tina4-dev-panel')) {
                    buildOverlay();
                }
            } catch (_) {}

            if (bar.getAttribute('data-reload') !== '1') { return; }
            var cssExts = ['.css', '.scss'], debounce = null, interval = #{poll_interval_ms};
            var ws = null, pollTimer = null, mtime = null;
            function apply(d) {
                d = d || {};
                var f = d.file || '', t = d.type || '';
                var isCss = t === 'css' || cssExts.some(function (e) { return f.endsWith(e); });
                if (isCss) {
                    document.querySelectorAll('link[rel="stylesheet"]').forEach(function (l) {
                        var href = l.getAttribute('href');
                        if (href) { l.setAttribute('href', href.split('?')[0] + '?_t4=' + (d.mtime || Date.now())); }
                    });
                } else {
                    location.reload();
                }
            }
            function poll() {
                fetch('/__dev/api/mtime').then(function (r) { return r.json(); }).then(function (d) {
                    if (mtime === null) { mtime = d.mtime; return; }
                    if (d.mtime !== mtime) { mtime = d.mtime; if (debounce) { clearTimeout(debounce); } debounce = setTimeout(function () { apply(d); }, 500); }
                }).catch(function () {});
            }
            function startPoll() { if (pollTimer) { return; } mtime = null; pollTimer = setInterval(poll, interval); }
            function stopPoll() { if (pollTimer) { clearInterval(pollTimer); pollTimer = null; } }
            function connect() {
                var url = (location.protocol === 'https:' ? 'wss' : 'ws') + '://' + location.host + '/__dev_reload';
                try { ws = new WebSocket(url); } catch (_) { startPoll(); return; }
                ws.addEventListener('open', function () { stopPoll(); });
                ws.addEventListener('message', function (ev) {
                    var d = null;
                    try { d = typeof ev.data === 'string' ? JSON.parse(ev.data) : null; } catch (_) {}
                    if (!d) { return; }
                    if (d.type === 'reload' || d.type === 'change' || d.type === 'css') {
                        if (debounce) { clearTimeout(debounce); }
                        debounce = setTimeout(function () { apply(d); }, 150);
                    }
                });
                ws.addEventListener('close', function () { ws = null; startPoll(); setTimeout(connect, 2000); });
                ws.addEventListener('error', function () { try { ws && ws.close(); } catch (_) {} });
            }
            connect();
        })();
      JS
    end


    # Read and rewind the Rack input body. Returns the raw body string.
    # Enforce the secure-by-default write-route auth gate.
    #
    # Returns nil when the route is public OR a valid token is present (and, as a
    # side effect, sets env["tina4.auth_payload"] and, for a body formToken,
    # env["tina4.fresh_token"]). Returns a Rack 401 tuple when an auth-required
    # route has no valid token.
    #
    # A CLASS method on purpose: both the live RackApp#handle_route and the
    # in-process TestClient call it, so the test surface enforces the identical
    # gate as production (Python #PY2 parity). Instantiating a RackApp just to
    # reach the check would run full boot/route-discovery — this needs none of it.
    # Build a negotiated error Rack tuple (ERR-DEC-02, #342): a browser gets
    # errors/{code}.twig, an API client the JSON envelope, both carrying
    # request_id. A CLASS method so the class-method auth / RBAC gates
    # (enforce_route_auth, rbac_forbidden) answer like every other framework
    # error; the instance handle_403/handle_404/handle_500 paths keep their own
    # copies (they carry extra template-serving / debug-overlay logic).
    def self.negotiated_error_tuple(code, message, path = "", accept = "")
      request_id = Tina4::Log.get_request_id || "-"
      if Tina4::Template.wants_json?(accept)
        body = Tina4::Response.error_response(ERROR_CODE_NAMES[code] || "HTTP_#{code}", message, code)
                              .merge(request_id: request_id)
        return [code, { "content-type" => "application/json" }, [JSON.generate(body)]]
      end
      html = begin
        Tina4::Template.render_error(code, { "path" => CGI.escapeHTML(path.to_s), "request_id" => request_id, "error_message" => "" })
      rescue StandardError
        "#{code} #{message}"
      end
      [code, { "content-type" => "text/html" }, [html]]
    end

    # Whether the gate asks this request for a token on +route+. A bare ANY
    # route is public for reads and secured for writes (ADR-0019). A role or
    # permission guard always needs a token, in whichever order .no_auth and
    # .role/.can were chained: without one the guard could never be satisfied.
    def self._route_needs_token?(route, http_method)
      route.auth_required_for?(http_method) || route.guarded?
    end

    def self.enforce_route_auth(env, route)
      return nil unless _route_needs_token?(route, env["REQUEST_METHOD"])

      # ERR-DEC-02 (#342): a browser gets errors/401.twig, an API client the JSON
      # envelope — the same negotiation every other framework error uses. Was an
      # unconditional JSON tuple.
      unauthorized = negotiated_error_tuple(401, "Unauthorized", env["PATH_INFO"] || "", env["HTTP_ACCEPT"] || "")

      # Token slots in priority order: Authorization Bearer header, then the
      # body formToken (frond.js puts the auth token it received as a
      # FreshToken there), then the session. The first slot holding a token
      # decides, EXCEPT that a form token ("type" => "form") proves where a
      # write came from, not who sent it: it is skipped and the next slot is
      # tried (ADR-0079 s1). So a logged-in user posting a rendered form (form
      # token in the body, auth token in the session) is still authenticated.
      # A body token that fails verification is skipped too (ADR-0079 s1.3); a
      # failed Bearer token is a 401 before the session or a live SSO identity
      # is consulted.
      candidates = []
      auth_header = env["HTTP_AUTHORIZATION"] || ""
      candidates << [Regexp.last_match(1), :header] if auth_header =~ /\ABearer\s++(.+)\z/i
      form_token = _extract_form_token(_read_rack_body(env), env)
      candidates << [form_token, :body] if form_token && !form_token.empty?

      verdict = candidates.each do |token, source|
        outcome = _authenticate_token(env, token, source)
        break outcome unless outcome == :skip
      end
      return unauthorized if verdict == :denied

      unless _authenticated?(env)
        # Request path, so the same log-loud-then-degrade policy as
        # Request#session (ADR-0021): an unreachable session store must not turn
        # the auth gate into a 500. It degrades to an empty session, which means
        # no token, which means the ordinary 401 below - a SERVED request.
        session = Tina4::Session.new(env, degrade_on_backend_failure: true)
        # A provider-verified OIDC identity counts only while it is live
        # (ADR-0079 s5).
        identity = Tina4::Sso.live_session_identity(session.get("_tina4_sso"))
        if identity
          env["tina4.auth_payload"] = identity
        else
          session_token = session.get("token")
          if session_token.is_a?(String) && !session_token.empty?
            return unauthorized unless _authenticate_token(env, session_token, :session) == :accepted
          end
        end
      end
      return unauthorized unless _authenticated?(env)

      # ── RBAC guards (Feature 138): authorization AFTER authentication ──
      # Auth has passed (401 ruled out above). If the route carries role/
      # permission guards, the verified payload must satisfy them, else 403.
      deny = rbac_forbidden(route, env["tina4.auth_payload"], env)
      return deny if deny

      nil
    end

    # True once a slot has authenticated the request: a verified payload, or
    # the API key (which attaches no payload).
    def self._authenticated?(env)
      env.key?("tina4.auth_payload") || env["tina4.auth_api_key"] == true
    end

    # Judge one token from one slot: :accepted (env["tina4.auth_payload"] set),
    # :skip (a valid form token - not an identity, try the next slot) or
    # :denied (anything else).
    #
    # API_KEY bypass - routed through the timing-safe Tina4::Auth.validate_api_key
    # (OpenSSL.fixed_length_secure_compare), matching tina4_python's _check_auth.
    # A plain `token == api_key` returns as soon as two bytes differ, so response
    # timing would leak the key a character at a time.
    #
    # The API key is accepted in the Bearer slot only, and attaches NO user
    # (request.user stays nil), so a role or permission guard still refuses it.
    # env["tina4.auth_api_key"] records how the request was authenticated.
    def self._authenticate_token(env, token, source)
      if source == :header && Tina4::Auth.validate_api_key(token)
        env["tina4.auth_api_key"] = true
        return :accepted
      end
      payload = Tina4::Auth.valid_token(token)
      # The body slot carries form tokens, so a body token that FAILS (an
      # expired or invalid form token) is skipped like a valid form token, as if
      # no body token had been sent (ADR-0079 s1.3). A failed Bearer or session
      # token is refused.
      return(source == :body ? :skip : :denied) unless payload
      return :skip unless Tina4::Auth.identity_payload?(payload)

      env["tina4.auth_payload"] = payload
      # When a body token authenticates, hand the same token back as FreshToken
      # (identity tokens only) so frond.js can send it in the Authorization
      # header from now on. It is NOT re-signed with a new lifetime: renewal here
      # would let one token be kept alive for ever, so it keeps its own expiry.
      env["tina4.fresh_token"] = token if source == :body
      :accepted
    end

    # Build a 403 Rack tuple when a route's RBAC guards are not satisfied by the
    # verified payload, else nil. AND across guard groups, OR within a group.
    # Roles read the `roles` claim (legacy singular `role` coerced); permissions
    # read `permissions` with granted-side wildcards. Feature 138 / ADR-0058.
    def self.rbac_forbidden(route, payload, env = nil)
      required_roles = route.respond_to?(:roles) ? Array(route.roles) : []
      required_perms = route.respond_to?(:perms) ? Array(route.perms) : []
      return nil if required_roles.empty? && required_perms.empty?

      subject = payload.is_a?(Hash) ? payload : {}
      roles = _rbac_claim_list(subject, "roles", "role")
      required_roles.each do |group|
        return _rbac_forbidden_tuple(env) unless group.any? { |r| roles.include?(r) }
      end
      perms = _rbac_claim_list(subject, "permissions", nil)
      required_perms.each do |group|
        return _rbac_forbidden_tuple(env) unless group.any? { |req| _rbac_perm_granted(perms, req) }
      end
      nil
    end

    # ERR-DEC-02 negotiation (#342): HTML page for a browser, JSON envelope for
    # an API client, both with request_id — instead of the old unconditional JSON.
    def self._rbac_forbidden_tuple(env = nil)
      negotiated_error_tuple(403, "Forbidden", env && env["PATH_INFO"] || "", env && env["HTTP_ACCEPT"] || "")
    end

    # Read a claim as a list of strings; coerce a legacy singular string.
    def self._rbac_claim_list(subject, key, legacy)
      out = _rbac_coerce_list(subject[key])
      out = _rbac_coerce_list(subject[legacy]) if out.empty? && legacy
      out
    end

    def self._rbac_coerce_list(val)
      case val
      when String then val.empty? ? [] : [val]
      when Array then val.map(&:to_s).reject(&:empty?)
      else []
      end
    end

    # True if any GRANTED permission satisfies the concrete REQUIRED one.
    # `*` grants everything; `posts.*` grants `posts.<...>` on the dot boundary.
    def self._rbac_perm_granted(granted, required)
      granted.any? do |g|
        g == "*" || g == required || (g.end_with?(".*") && required.start_with?(g[0..-2]))
      end
    end

    def self._read_rack_body(env)
      # Route through the capped reader so the running per-chunk upload cap is
      # enforced on the form-token / body path too: an over-limit body raises
      # PayloadTooLarge (rescued into 413 by dispatch_pipeline) instead of being
      # read whole.
      Tina4::Request.read_stream_capped(env["rack.input"])
    end

    # Extract a formToken from the request body.
    # Supports JSON body ({ "formToken": "..." }) and URL-encoded form data (formToken=...).
    def self._extract_form_token(body_str, env)
      return nil if body_str.nil? || body_str.empty?

      content_type = env["CONTENT_TYPE"] || env["HTTP_CONTENT_TYPE"] || ""

      if content_type.include?("application/json")
        begin
          parsed = Tina4.parse_json(body_str)
          return parsed["formToken"] if parsed.is_a?(Hash) && parsed["formToken"]
        rescue JSON::ParserError
          # Not valid JSON — fall through
        end
      end

      # URL-encoded form data (or fallback for any content type)
      if body_str.include?("formToken=")
        match = body_str.match(/(?:^|&)formToken=([^&]+)/)
        return URI.decode_www_form_component(match[1]) if match
      end

      nil
    end

  end
end
