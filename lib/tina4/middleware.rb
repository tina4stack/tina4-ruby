# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "cgi/escape"
require_relative "coep"

module Tina4
  # A middleware hook returned a value outside its result table (ADR-0045).
  # Never raised to the caller: the dispatcher logs it and answers a clean 500.
  class MiddlewareProtocolError < TypeError; end

  # A registered middleware has no hook, so it would never run (ADR-0123).
  # Raised at boot, which stops it.
  class MiddlewareConfigError < StandardError; end

  class Middleware
    class << self
      def before_handlers
        @before_handlers ||= []
      end

      def after_handlers
        @after_handlers ||= []
      end

      # Registry of class-based middleware (registered via Router.use)
      def global_middleware
        @global_middleware ||= []
      end

      # Parity alias matching Python/PHP/Node orchestrators.
      def get_global
        global_middleware.dup
      end

      def before(pattern = nil, &block)
        before_handlers << { pattern: pattern, handler: block }
      end

      def after(pattern = nil, &block)
        after_handlers << { pattern: pattern, handler: block }
      end

      # Register a class-based middleware globally.
      # The class should define static before_* and/or after_* methods.
      def use(klass)
        global_middleware << klass unless global_middleware.include?(klass)
      end

      # Whether the dispatcher finds any before_*/after_* hook on it.
      def hooks?(klass)
        before_methods_for(klass).any? || after_methods_for(klass).any?
      end

      # Refuse a middleware that would never run, at boot (ADR-0123).
      #
      # `def self.before` reads like a guard, but only before_* names are hooks,
      # so the route it was attached to was served to everybody. Covers the global
      # middleware and every route's own. Raises Tina4::MiddlewareConfigError.
      def assert_hooks!(routes = Tina4::Router.routes)
        used = global_middleware.map { |mw| [mw, "global"] }
        routes.each do |route|
          route.middleware.each do |mw|
            next if mw.is_a?(::String) || Route.function_middleware?(mw) || Route.filter_middleware?(mw)

            used << [mw, "#{route.method} #{route.path}"]
          end
        end
        used.each { |mw, where| raise hookless_error(mw, where) unless hooks?(mw) }
      end

      # Global middleware that runs BEFORE route matching.
      #
      # A middleware opts in by declaring `def self.pre_match?; true; end`.
      #
      # NOT `before_match?` - the hook discovery treats every `before_*` method
      # as a middleware hook and calls it with (request, response), so that name
      # made the flag itself run as middleware and 500 the request.
      # Everything else stays where it has always run - after matching - so
      # this is additive and no existing middleware changes behaviour.
      #
      # The split exists because the two groups need opposite things. CORS must
      # run before matching so its headers survive a short-circuited 401/403;
      # a browser that gets a 401 without them reports a CORS error and the real
      # status is invisible. CSRF must run AFTER, because it reads the matched
      # route's metadata to honour a route marked no_auth - PHP shipped exactly
      # that bypass as dead code once, because the metadata was not set yet.
      def pre_match_middleware
        global_middleware.select { |k| k.respond_to?(:pre_match?) && k.pre_match? }
      end

      # Global middleware that runs after matching, once the matched route's
      # metadata is readable. This is the default.
      def post_match_middleware
        global_middleware.reject { |k| k.respond_to?(:pre_match?) && k.pre_match? }
      end

      def clear!
        @before_handlers = []
        @after_handlers = []
        @global_middleware = []
      end

      # Run all "before" hooks: block-based handlers, then class-based before_*
      # methods (in definition order).
      #
      # Signature matches Python/PHP/Node orchestrators: pass the list of
      # middleware classes explicitly.
      #
      # THE RETURN-VALUE CONTRACT is #apply_before_result below — one table,
      # applied to EVERY before_* hook at EVERY scope. Per-route middleware
      # comes through this same method (Tina4::Route#run_middleware), so there
      # is exactly one implementation of the table, not two.
      #
      # M2 — visible-but-resilient: every before_* call is wrapped so a THROW
      # never crashes the worker. On a throw the error is LOGGED and the
      # response becomes a clean 500 ({"error":"Internal Server Error",
      # "status":500}), then processing halts (handler skipped) — deterministic,
      # never an unhandled exception. after_* still run on either halt path
      # (see the dispatcher / #run_after docstring).
      #
      # Returns true on success, or false to halt the request (handler skipped).
      def run_before(middleware_classes, request, response)
        # The response object the CALLER holds. A hook may hand back a
        # different Response; on a halt that object IS the answer, so its state
        # is adopted onto this one before returning — otherwise the dispatcher
        # would serve the object it still has a reference to and the
        # short-circuit would silently vanish.
        origin = response

        # 1. Block-based before handlers (pattern-matched). These are a
        #    Ruby-only surface (Python/PHP/Node have no block form) and keep
        #    their historical "false halts" contract: a block's value is its
        #    last expression, so reading a returned Response as a
        #    short-circuit would fire on any block ending in a chainable
        #    response call.
        before_handlers.each do |entry|
          next unless matches_pattern?(request.path, entry[:pattern])

          begin
            result = entry[:handler].call(request, response)
          rescue StandardError, ScriptError => error
            middleware_500(response, "before handler", error, request)
            return false
          end
          return false if result == false
        end

        # 2. Class-based middleware: call every before_* method (definition order)
        middleware_classes.each do |klass|
          unless hooks?(klass)
            # The boot refuses one of these (ADR-0123). One that arrived later, or
            # through an entry point without a boot, must not open the route.
            middleware_500(origin, "#{class_label(klass)}.before_*", hookless_error(klass), request)
            return false
          end
          before_methods_for(klass).each do |method_name|
            begin
              result = klass.send(method_name, request, response)
            rescue StandardError, ScriptError => error
              middleware_500(response, "#{class_label(klass)}.#{method_name}", error, request)
              return false
            end

            halt, response = apply_before_result(result, request, response, "#{class_label(klass)}.#{method_name}")
            next unless halt

            adopt_response(origin, response) unless response.equal?(origin)
            return false
          end
        end

        true
      end

      # Run all "after" hooks: block-based handlers, then class-based after_*
      # methods (in definition order).
      #
      # Signature matches Python/PHP/Node orchestrators: pass the list of
      # middleware classes explicitly.
      #
      # AFTER-ON-4xx RULE (M2, documented + consistent across all 4 frameworks):
      # after_* ALWAYS run even when a before_* short-circuited with status >= 400
      # and the handler was skipped — so they can still add headers / logging.
      # The dispatcher calls #run_after unconditionally after the before/handler
      # block (including on the 4xx / throw halt path).
      #
      # M2 — every after_* call is wrapped: a THROW is LOGGED and turns the
      # response into a clean 500, then the REMAINING after_* still run (they
      # may add headers/logging). Never an unhandled crash.
      #
      # RETURN VALUES (ADR-0045, the AFTER table, #apply_after_result): a
      # returned Tina4::Response replaces the current response, nil keeps it, so
      # does the framework's own pair (with a logged warning), and anything else
      # (false included) is a logged protocol error and a clean 500. Nothing halts the after pass:
      # the remaining after_* always run, and there is no status rule.
      def run_after(middleware_classes, request, response)
        origin = response

        # 1. Block-based after handlers (pattern-matched)
        after_handlers.each do |entry|
          next unless matches_pattern?(request.path, entry[:pattern])

          begin
            entry[:handler].call(request, response)
          rescue StandardError, ScriptError => error
            middleware_500(response, "after handler", error, request)
          end
        end

        # 2. Class-based middleware: call every after_* method (definition order)
        middleware_classes.each do |klass|
          after_methods_for(klass).each do |method_name|
            begin
              result = klass.send(method_name, request, response)
            rescue StandardError, ScriptError => error
              middleware_500(response, "#{class_label(klass)}.#{method_name}", error, request)
              next
            end
            response = apply_after_result(result, request, response, "#{class_label(klass)}.#{method_name}")
          end
        end

        adopt_response(origin, response) unless response.equal?(origin)
        response
      end

      # Deterministic clean 500 for a middleware that threw. Logs the cause
      # (NEVER silent) then sets the response to the canonical error shape —
      # byte-identical to the Python master ({"error":"Internal Server Error",
      # "status":500} + status 500). Returns the response for chaining.
      def middleware_500(response, label, error, request = nil)
        begin
          Tina4::Log.error(
            "Middleware #{label} raised #{error.class.name}: #{error.message}"
          )
        rescue StandardError
          begin
            $stderr.puts("Middleware #{label} raised #{error.class.name}: #{error.message}")
            $stderr.flush
          rescue StandardError
            # never let logging break the worker
          end
        end
        # ERR-DEC-02 (#342): answer through the SAME negotiation every other
        # framework error uses — errors/500.twig for a browser, the JSON envelope
        # {error, code, message, status, request_id} for an API client. The real
        # exception stays in the log, never in the body (CWE-209). It used to
        # return an unconditional {"error":"Internal Server Error","status":500}.
        # `request` is optional only for backward compatibility; the dispatcher
        # always passes it, and without it the JSON envelope is used.
        # The 500 replaces the representation, not the response: the old body's
        # Content-Disposition goes (it would save the error page as the
        # download); every other field set so far - a cookie, the request id,
        # security and CORS headers - stays. Same rule in all four frameworks.
        response.drop_representation_fields! if response.respond_to?(:drop_representation_fields!)
        request_id = Tina4::Log.get_request_id || ""
        json_body = { error: true, code: "INTERNAL_SERVER_ERROR", message: "Internal Server Error", status: 500, request_id: request_id }
        accept = request.respond_to?(:headers) ? (request.headers["accept"] || "") : ""
        return response.json(json_body, 500) if Tina4::Template.wants_json?(accept)

        path = request.respond_to?(:path) ? request.path.to_s : ""
        html = begin
          Tina4::Template.render_error(500, { "path" => CGI.escapeHTML(path), "request_id" => request_id, "error_message" => "" })
        rescue StandardError
          nil
        end
        if html && response.respond_to?(:html)
          response.html(html, 500)
        else
          response.json(json_body, 500)
        end
        response
      end

      # The `false` row of the return-value table, on its own.
      #
      # A middleware that halts by returning false keeps the response it set;
      # only a response still left default/empty becomes a 403. Public because
      # per-route "filter" middleware (a 2-arg callable returning false, see
      # Tina4::Route#run_middleware) must obey the SAME row as a before_* hook,
      # and the rule should exist exactly once.
      def refuse(request, response)
        forbid(request, response) if default_response?(response)
        response
      end

      private

      # ── THE BEFORE-HOOK RETURN-VALUE TABLE (ADR-0045, amended 2026-12-08) ──
      #
      # Interpret ONE before_* hook's return value. Identical in Python, PHP,
      # Ruby and Node, and applied at EVERY scope - global (Router.use),
      # pre-match and per-route (route.middleware) all land here.
      #
      #   a Tina4::Response      answer with it and stop, at ANY status (the
      #                          only row that can express a 302 redirect)
      #   false                  stop; send the response AS SET, and only a
      #                          response still default/empty becomes a 403
      #   nil                    continue
      #   [request, response]    continue. It does NOT rebind: hooks mutate the
      #   (the framework's own)  framework request and response in place
      #   anything else          protocol error: logged, clean 500, stop
      #
      # After a nil or pair return, a response at 400 or more stops the chain
      # and is sent as it stands. That is a documented fail-closed rule, not a
      # legacy path: without it a hook that sets 401 and returns nothing would
      # reach the handler.
      #
      # Returns [halt?, response].
      def apply_before_result(result, request, response, label)
        return [true, result] if result.is_a?(Tina4::Response)
        return [true, refuse(request, response)] if result == false
        # Fail closed: a hook that left 400 or more has refused the request.
        return [status_of(response).to_i >= 400, response] if result.nil? || own_pair?(result, request, response)

        [true, protocol_error(response, label, result, "before", request)]
      end

      # ── THE AFTER-HOOK RETURN-VALUE TABLE (ADR-0045) ────────────────────────
      #
      #   a Tina4::Response   replaces the current response
      #   nil                 keeps it
      #   [request, response] keeps it, and logs a warning once per hook. It is
      #   (the framework's    what every after hook was told to return before
      #   own)                3.13.171 and says the same as nil (amended 2026-12-18)
      #   anything else       protocol error: logged, clean 500 (false included)
      #
      # Never halts: the remaining after_* hooks always run.
      def apply_after_result(result, request, response, label)
        return result if result.is_a?(Tina4::Response)
        return response if result.nil?

        if own_pair?(result, request, response)
          warn_pair(label)
          return response
        end

        protocol_error(response, label, result, "after", request)
      end

      # Log the older after-hook return form, once per hook per process.
      def warn_pair(label)
        @pair_warned ||= {}
        return if @pair_warned[label]

        @pair_warned[label] = true
        Tina4::Log.warning(
          "Middleware #{label} returned the request/response pair; the response was kept. " \
          "An after hook returns nil, or a Response to replace it (ADR-0045)."
        )
      end

      # The error for a middleware nothing would ever call, naming what it has.
      def hookless_error(klass, where = nil)
        target = klass.is_a?(Module) ? klass : klass.class
        found = (klass.is_a?(Module) ? klass.singleton_methods(false) : target.instance_methods(false)).first(5)
        Tina4::MiddlewareConfigError.new(
          "Middleware #{class_label(klass)}#{" (#{where})" if where} has no before_* or after_* hook, so it " \
          "would never run and would guard nothing. Name a hook such as before_check" \
          "#{found.empty? ? "." : "; its methods are: #{found.join(", ")}."}"
        )
      end

      # The framework's own [request, response] pair. A pair carrying any other
      # object used to rebind; ignoring a hook that hands back a different
      # response (a 401 it built) would send the request on - fail open - so it
      # is a protocol error instead.
      def own_pair?(result, request, response)
        result.is_a?(Array) && result.length == 2 &&
          result[0].equal?(request) && result[1].equal?(response)
      end

      # Log a hook return outside its table and answer the negotiated 500.
      def protocol_error(response, label, result, phase, request)
        allowed = phase == "before" ? "a Response, false, nil or the [request, response] pair" : "a Response or nil"
        error = Tina4::MiddlewareProtocolError.new(
          "returned #{result.class.name}; a #{phase} hook returns #{allowed} (ADR-0045)"
        )
        middleware_500(response, label, error, request)
      end

      # Read a response's status defensively — a middleware may hand back any
      # response-shaped object. Mirrors the Python master's
      # `getattr(response, "status_code", None) or getattr(response, "status", 0)`.
      def status_of(response)
        return response.status_code if response.respond_to?(:status_code)
        return response.status if response.respond_to?(:status)

        nil
      end

      # Has this response been left untouched? Only then does a `false` return
      # get turned into a 403 — a middleware that already answered keeps its
      # own answer.
      def default_response?(response)
        status = status_of(response)
        return false unless status.nil? || status == 200

        body = response.respond_to?(:body) ? response.body : nil
        body.to_s.empty?
      end

      # The canonical refusal (ERR-DEC-01/ERR-DEC-02): routed through the SAME
      # negotiated renderer 404/500 use, so a middleware refusal looks like
      # every other error page - a user template if the app ships one, the
      # framework's 403.twig otherwise, negotiated JSON for an API client -
      # instead of the old bare/un-negotiated `{"error":"Forbidden","status":403}`.
      def forbid(request, response)
        request_id = Tina4::Log.get_request_id || ""
        accept = request.respond_to?(:headers) ? (request.headers["accept"] || "") : ""

        if Tina4::Template.wants_json?(accept)
          set_response_json(response, error_json_body(request_id))
          return response
        end

        path = request.respond_to?(:path) ? request.path.to_s : ""
        html = begin
          Tina4::Template.render_error(403, { "path" => CGI.escapeHTML(path), "request_id" => request_id })
        rescue StandardError
          nil
        end

        if html && response.respond_to?(:html)
          response.html(html, 403)
        else
          set_response_json(response, error_json_body(request_id))
        end
        response
      end

      # The canonical JSON error envelope (ERR-DEC-02) - the SAME shape
      # Python/PHP/Node build: {error: true, code, message, status, request_id}.
      def error_json_body(request_id)
        { error: true, code: "FORBIDDEN", message: "Forbidden", status: 403, request_id: request_id }
      end

      def set_response_json(response, body)
        if response.respond_to?(:json)
          response.json(body, 403)
        elsif response.respond_to?(:status_code=)
          response.status_code = 403
        end
      end

      # Copy a response's state onto the object the CALLER still holds.
      #
      # Ruby passes references, so a hook that MUTATES the response it was given
      # needs nothing from us. This exists for the hook that hands back a
      # DIFFERENT Response object: the contract says that object IS the
      # response, and the dispatcher only ever serves the one it passed in.
      # Applied on the halt paths, where the response is the answer.
      def adopt_response(target, source)
        return target unless target.is_a?(Tina4::Response) && source.is_a?(Tina4::Response)

        # The whole builder state: a file or stream representation as well as
        # status, fields, body and cookies.
        target.adopt!(source)
      end

      # Human-readable label for a middleware (class name, or the class of an
      # instance) used in the logged 500 message.
      def class_label(klass)
        if klass.is_a?(Class) || klass.is_a?(Module)
          klass.name || klass.to_s
        else
          klass.class.name || klass.class.to_s
        end
      end

      def matches_pattern?(path, pattern)
        return true if pattern.nil?
        case pattern
        when String
          path.start_with?(pattern)
        when Regexp
          pattern.match?(path)
        else
          true
        end
      end

      # Collect all class methods matching before_* in DEFINITION order.
      def before_methods_for(klass)
        discover_methods(klass, "before_")
      end

      # Collect all class methods matching after_* in DEFINITION order.
      def after_methods_for(klass)
        discover_methods(klass, "after_")
      end

      # ----------------------------------------------------------------------
      # MIDDLEWARE ORDERING (M1) — within a class, before_*/after_* methods run
      # in SOURCE-DEFINITION order, NOT alphabetical. Cross-class order is the
      # natural iteration of the registered middleware list (registration
      # order). before_* run before the handler, after_* after.
      #
      # WHY source line numbers, not instance_methods(false): in Ruby/PRISM
      # `instance_methods(false)` is NOT a reliable definition-order report —
      # once a method NAME (symbol) has been defined on any other class first,
      # that name can sort ahead in a later class's list. So we sort the
      # matching methods by their `source_location` line number, which IS the
      # true source-definition order and is immune to the symbol-table quirk.
      # (Methods with no source_location — e.g. C-defined — sort to the front
      # deterministically by name.) We walk the ancestry base→derived so
      # inherited middleware methods run before a subclass's own, de-duping
      # overrides to their first (base) position. Mirrors the Python master's
      # Middleware._discover_methods MRO walk (which leans on __dict__ insertion
      # order — the equivalent of source-definition order).
      def discover_methods(klass, prefix)
        target = klass.is_a?(Class) || klass.is_a?(Module) ? klass.singleton_class : klass.class
        seen = {}
        names = []
        target.ancestors.reverse_each do |ancestor|
          matched = begin
                      ancestor.instance_methods(false).select do |name|
                        name.to_s.start_with?(prefix) &&
                          !seen.key?(name) &&
                          klass.respond_to?(name)
                      end
                    rescue StandardError
                      []
                    end

          ordered = matched.sort_by.with_index do |name, idx|
            line = begin
                     loc = ancestor.instance_method(name).source_location
                     loc ? loc[1] : -1
                   rescue StandardError
                     -1
                   end
            # Tie-break on the symbol-table index so the result is total/stable.
            [line, idx]
          end

          ordered.each do |name|
            seen[name] = true
            names << name
          end
        end
        names
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Built-in class-based middleware
  # ---------------------------------------------------------------------------

  # CorsClassMiddleware -- sets CORS headers from env vars on every response.
  #
  # A thin adapter over Tina4::CorsMiddleware, which owns the whole policy.
  # It used to be a SECOND, independent implementation of the same rules and
  # the two had already drifted: this copy had no wildcard/credentials guard,
  # fell back to the Referer header (a full URL, not an origin), and on an
  # allow-list MISS returned `allowed.first` - stamping some OTHER allowed
  # origin onto the response of an origin that was not allowed at all. One
  # feature, one implementation.
  class CorsClassMiddleware
    class << self
      def before_cors(request, response)
        env = request.respond_to?(:env) && request.env ? request.env : {}
        origin = request.headers["origin"] if request.respond_to?(:headers)
        env = env.merge("HTTP_ORIGIN" => origin) if origin

        Tina4::CorsMiddleware.apply_headers(response.headers, env)

        [request, response]
      end
    end
  end

  # RateLimiterMiddleware -- the global rate limit as middleware (ADR-0049).
  #
  # Delegates to the process's one coordinator (Tina4::RateLimiter): it keeps
  # no buckets of its own, and a request the dispatcher already counted is
  # never counted twice - registered globally or on a route, it adds the
  # global policy's answer for this request, not a second quota. Config via
  # env, read once at boot: TINA4_RATE_LIMIT (off by default; true or a
  # positive number turns it on), TINA4_RATE_WINDOW (default 60s). false, 0,
  # no or off stand it down too. Health and readiness probes are never
  # counted. A route that needs its own numbers uses
  # Tina4::RateLimiter.new(limit:, window:).
  class RateLimiterMiddleware
    class << self
      # Registered globally, run before route matching (Middleware.pre_match_middleware).
      def pre_match?
        true
      end

      def before_rate_limit(request, response)
        shared.before_rate_limit(request, response)
      end

      # Take one token for an IP. Returns [allowed, info]; info has limit,
      # remaining, reset (absolute Unix seconds), retry_after and window.
      def check(ip)
        info = shared.check(ip)
        [info[:allowed], info]
      end

      # Empty the global buckets (useful in tests).
      def reset!
        Tina4::RateLimiter.coordinator.store.reset
      end

      private

      def shared
        @shared ||= Tina4::RateLimiter.new
      end
    end
  end

  # Kept for applications that called it: the dispatcher now counts every
  # request itself once TINA4_RATE_LIMIT turns limiting on, so there is
  # nothing to attach.
  class DefaultRateLimiter < RateLimiterMiddleware
    class << self
      # Read and check the policy once (raises RateLimitConfigError for a value
      # that cannot work). Returns whether limiting is on. Registers nothing:
      # the dispatcher's rate-limit stage does the counting.
      def attach_from_env
        Tina4::RateLimitPolicy.load![:enabled]
      end
    end
  end

  # RequestLoggerMiddleware -- logs method, path, and elapsed time for every request.
  class RequestLoggerMiddleware
    @request_times = {}
    @mutex = Mutex.new

    class << self
      def before_log(request, response)
        request_key = "#{request.object_id}"
        @mutex.synchronize do
          @request_times[request_key] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
        [request, response]
      end

      def after_log(request, response)
        request_key = "#{request.object_id}"
        start_time = @mutex.synchronize { @request_times.delete(request_key) }

        if start_time
          elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time) * 1000).round(3)
        else
          elapsed_ms = 0.0
        end

        # v3.13.14: dropped the "[RequestLogger]" prefix for format parity
        # with Python/PHP/Node — the line is just METHOD PATH -> STATUS (Nms).
        Tina4::Log.info("#{request.method} #{request.path} -> #{response.status_code} (#{elapsed_ms}ms)")
        # An after hook that keeps the response returns nil (ADR-0045 after table).
        nil
      end

      def reset!
        @mutex.synchronize { @request_times.clear }
      end
    end
  end

  # CsrfMiddleware -- validates form tokens on state-changing requests.
  #
  # NOT attached by default: the middleware is NOT attached unless TINA4_CSRF is
  # truthy (true/1/yes/on -- see .attach_from_env, called once at boot in
  # Tina4.initialize!) OR it is registered explicitly via
  # Router.use(CsrfMiddleware). Once attached it enforces unless the kill switch
  # TINA4_CSRF=false (or 0/no) is set -- so with it attached but TINA4_CSRF
  # unset, enforcement is ON (the attach is the opt-in).
  #
  # Behaviour (identical to the Python master's CsrfMiddleware.before_csrf):
  #   - Skips GET, HEAD, OPTIONS (safe methods).
  #   - Skips a route that opts out with .no_csrf (server-to-server webhooks).
  #     .no_auth does NOT skip CSRF (#265 / CSRF-DEC-03): a public form can be
  #     open to anonymous visitors AND still protected against cross-site posts.
  #     The matched Route is attached to the request before this post-match
  #     middleware runs.
  #   - Fails CLOSED: with TINA4_SECRET unset the signing secret resolves to
  #     blank (there is NO built-in default), and a blank HMAC key is publicly
  #     reproducible -- so no token can be trusted and every write is rejected
  #     (403). This is the SEC-01 no-default-secret guarantee.
  #   - Skips a request whose Authorization: Bearer value is a valid identity
  #     token or the TINA4_API_KEY (API clients), read untrimmed: a value with whitespace
  #     around it does not skip.
  #   - Reads request.body["formToken"] then the X-Form-Token header.
  #   - Rejects a token sent in the query string (403 + a logged warning) -- a
  #     URL leaks through logs, referers and history.
  #   - Validates the token with Auth.valid_token using the resolved secret, and
  #     enforces that the token's "type" claim is "form" -- a non-form JWT in the
  #     formToken slot is rejected even when its signature verifies.
  #   - Session binding, fail-closed both ways: a token that carries a
  #     session_id passes only when the request session's id resolves and is
  #     equal; a token with no session_id passes only when the request has no
  #     session at all (see .session_binding_holds?).
  #   - Cookie binding (ADR-0119): a token with a csrf_cookie claim (rendered
  #     for a visitor with no session) passes only with a tina4_csrf cookie the
  #     server signed whose value matches the claim (Tina4::CsrfCookie).
  #   - Every rejection is HTTP 403 with the CSRF_INVALID envelope
  #     ({error:true, code:"CSRF_INVALID", message:, status:403}) via
  #     response.error -- byte-identical to Python/PHP/Node.
  class CsrfMiddleware
    class << self
      def before_csrf(request, response)
        # 1. Kill switch -- TINA4_CSRF in {false,0,no} disables all CSRF checks,
        #    even when the middleware is attached explicitly. Unset = enforced.
        csrf_env = ENV["TINA4_CSRF"].to_s.strip.downcase
        return [request, response] if %w[false 0 no].include?(csrf_env)

        # 2. Safe HTTP methods never change state -- skip.
        method = (request.method || "GET").upcase
        return [request, response] if %w[GET HEAD OPTIONS].include?(method)

        # 3. A route that opts OUT of CSRF with .no_csrf skips the check -- the
        #    escape hatch for server-to-server endpoints (webhooks, callbacks)
        #    that carry no browser session and so have no cross-site-forgery
        #    surface. .no_auth no longer skips CSRF (#265 / CSRF-DEC-03): a PUBLIC
        #    form must be open to anonymous visitors AND protected against
        #    cross-site posts, so a form token is still validated on an anonymous
        #    write route. no_auth controls IDENTITY (who), CSRF controls ORIGIN
        #    (did our own form send it) -- orthogonal; a webhook opts out of CSRF
        #    explicitly. The matched Route is attached to the request before this
        #    post-match middleware runs (DispatchPipeline#prepare_route_request).
        route = request.respond_to?(:route) ? request.route : nil
        if route.respond_to?(:no_csrf?) && route.no_csrf?
          return [request, response]
        end

        # 4/5. Resolve the signing secret ONCE, fail-closed. TINA4_SECRET unset
        #      resolves to blank (there is NO built-in default); a blank HMAC key
        #      is publicly reproducible, so a token signed with it -- or with the
        #      retired public 'tina4-default-secret' -- is a forgery. Reject every
        #      write rather than validate against a guessable key. SEC-01.
        secret = Tina4::Auth.hmac_secret
        if secret.to_s.empty?
          return [request, response.error(
            "CSRF_INVALID",
            "CSRF token cannot be validated: TINA4_SECRET is not set",
            403
          )]
        end

        # 6. A valid Bearer JWT means an API client authenticating per request --
        #    not subject to the cookie-replay attack CSRF defends against.
        headers = request.respond_to?(:headers) ? request.headers : {}
        auth_header = (headers["authorization"] || headers["Authorization"] || "").to_s
        # The scheme is read with the shared helper, so "bearer" and "BEARER"
        # count like "Bearer" (RFC 9110 s11.1). A value with whitespace around
        # it still does not excuse the request from the form-token check: only
        # "<scheme> <token>" with exactly one space and no padding skips it.
        bearer_token = Tina4::Auth.bearer_from_header(auth_header).to_s
        bearer_token = "" unless auth_header == "#{auth_header[0, 6]} #{bearer_token}"
        unless bearer_token.empty?
          # Only an IDENTITY token marks an API client; a form token in the
          # Bearer slot is not one and does not skip the check (ADR-0079 s1).
          return [request, response] if !bearer_token.empty? && Tina4::Auth.identity_payload?(Tina4::Auth.valid_token(bearer_token))
          # The TINA4_API_KEY authenticates a client, not a browser: no form
          # token is asked of it either.
          return [request, response] if Tina4::Auth.validate_api_key(bearer_token)
        end

        # 7. A token in the query string leaks through logs/referers/history --
        #    reject it. Read the QUERY STRING only, never request.params, which
        #    merges the body (a legit body token would false-trip this check).
        query = request.respond_to?(:query) ? request.query : {}
        query = {} unless query.is_a?(Hash)
        if !query["formToken"].to_s.empty?
          Tina4::Log.warning("[CSRF] Token found in query string — rejected for security")
          return [request, response.error(
            "CSRF_INVALID",
            "Form token must not be sent in the URL query string",
            403
          )]
        end

        # 8. Extract the token: body first, then the X-Form-Token header.
        token = nil
        body = request.respond_to?(:body) ? request.body : nil
        token = body["formToken"] if body.is_a?(Hash)
        if token.nil? || token.to_s.empty?
          token = headers["X-Form-Token"] || headers["x-form-token"]
        end

        # 9. Missing token -- reject.
        if token.nil? || token.to_s.empty?
          return [request, response.error("CSRF_INVALID", "Invalid or missing form token", 403)]
        end

        # 10. Validate signature + expiry with the resolved secret. valid_token
        #     returns the verified payload Hash (or nil) in 3.13.0+.
        payload = Tina4::Auth.valid_token(token.to_s)
        unless payload
          return [request, response.error("CSRF_INVALID", "Invalid or missing form token", 403)]
        end

        # 11. Enforce the form-token TYPE -- a valid signature is not enough. A
        #     non-form JWT (e.g. an auth/session token) must never be accepted in
        #     the formToken slot.
        payload = {} unless payload.is_a?(Hash)
        if payload["type"] != "form"
          return [request, response.error("CSRF_INVALID", "Invalid or missing form token", 403)]
        end

        # 12. Session binding -- a token is accepted only on the session it was
        #     minted for (see .session_binding_holds?).
        # A token rendered for a visitor with no session is bound to the signed
        # tina4_csrf cookie (ADR-0119): it passes only with a cookie the server
        # signed whose value matches the token's binding.
        if payload.key?(Tina4::CsrfCookie::BINDING_CLAIM)
          cookies = request.respond_to?(:cookies) ? request.cookies : {}
          cookie = cookies.is_a?(Hash) ? cookies[Tina4::CsrfCookie::COOKIE_NAME] : nil
          unless Tina4::CsrfCookie.binding_holds?(payload[Tina4::CsrfCookie::BINDING_CLAIM], cookie, secret.to_s)
            return [request, response.error("CSRF_INVALID", "Invalid or missing form token", 403)]
          end
          return [request, response] if payload["session_id"].to_s.empty?
        end

        unless session_binding_holds?(payload["session_id"], current_session_id(request))
          return [request, response.error("CSRF_INVALID", "Invalid or missing form token", 403)]
        end

        # 13. All checks passed.
        [request, response]
      end

      # The id of the session this request carries, or nil when it has none.
      # Read through the session's OWN accessor, get_session_id (Tina4::Session
      # and LazySession), never a data key: session.get("session_id") looks up
      # stored data, which no framework code sets, so binding never fired. An
      # ended session (destroyed, id cleared) has no id.
      def current_session_id(request)
        session = request.respond_to?(:session) ? request.session : nil
        return nil unless session.respond_to?(:get_session_id)

        sid = session.get_session_id.to_s
        sid.empty? ? nil : sid
      end

      # Whether a form token's session_id claim fits the request's session id.
      #
      # A BOUND token (non-empty session_id) needs the request's id to resolve
      # AND be equal: a missing or unloadable session must never switch the
      # binding off.
      #
      # An UNBOUND token passes only when the request has no session at all.
      # Frond binds every token it renders during a request: to the visitor's
      # session when it has one, else to the signed tina4_csrf cookie
      # (ADR-0119, checked before this). An unbound token therefore comes only
      # from a render outside a request or a hand-minted token, and accepting
      # it on a request that has a session would let any visitor replay it
      # against any other for its whole lifetime.
      def session_binding_holds?(token_session_id, current_id)
        claim = token_session_id.to_s
        return current_id.nil? if claim.empty?

        !current_id.nil? && claim == current_id
      end

      # Auto-attach CsrfMiddleware when TINA4_CSRF is enabled in the environment.
      #
      # CSRF is OFF by default: with TINA4_CSRF unset the middleware is never
      # attached, so a default app has no CSRF gate. A truthy value
      # (true/1/yes/on, case-insensitive) attaches it globally so every
      # state-changing route is gated -- the env flag is the switch, no code
      # change needed. Idempotent (Middleware.use de-dupes). Returns true when the
      # middleware is now attached. Mirrors the Python master's
      # attach_csrf_from_env; the framework calls it once at boot
      # (Tina4.initialize!). A false/0/no value still lets an explicit
      # Router.use(CsrfMiddleware) opt-in be disabled at runtime by the kill
      # switch in before_csrf.
      def attach_from_env
        value = ENV["TINA4_CSRF"].to_s.strip.downcase
        if %w[true 1 yes on].include?(value)
          Tina4::Middleware.use(Tina4::CsrfMiddleware)
          return true
        end
        false
      end
    end
  end

  # SecurityHeadersMiddleware -- injects security headers on every response.
  # Config via env:
  #   TINA4_FRAME_OPTIONS       — X-Frame-Options (default: SAMEORIGIN)
  #   TINA4_HSTS                — Strict-Transport-Security max-age (default: "" = off)
  #   TINA4_CSP                 — Content-Security-Policy (default: "default-src 'self'")
  #   TINA4_REFERRER_POLICY     — Referrer-Policy (default: strict-origin-when-cross-origin)
  #   TINA4_PERMISSIONS_POLICY  — Permissions-Policy (default: camera=(), microphone=(), geolocation=())
  #   TINA4_COOP                — Cross-Origin-Opener-Policy (default: same-origin-allow-popups)
  #   TINA4_COEP                — Cross-Origin-Embedder-Policy (default: unset = no header;
  #                               require-corp | credentialless | unsafe-none)
  class SecurityHeadersMiddleware
    class << self
      # Register this middleware in the default chain (secure-by-default).
      #
      # Unlike CSRF (opt-in via TINA4_CSRF) this is UNCONDITIONAL: a default app
      # ships the security headers with no opt-in -- the SECHDR-DEC-01 posture
      # that closes the SECHDR-OFF-BY-DEFAULT gap (the middleware existed with good
      # defaults but was never registered). Idempotent (Middleware.use de-dupes).
      # The framework calls it once at boot (Tina4.initialize!). Returns true.
      def attach
        Tina4::Middleware.use(self)
        true
      end

      # The canonical security header set (SECHDR-DEC-01) without HSTS, as
      # [name, value] pairs, with the env overrides applied. The built-in
      # server puts exactly this on its own transport rejections (ADR-0068),
      # which are written before the request's scheme is known.
      def canonical_headers
        [
          ["X-Frame-Options", ENV["TINA4_FRAME_OPTIONS"] || "SAMEORIGIN"],
          ["X-Content-Type-Options", "nosniff"],
          # ADR-0088: always name a per-response nonce in style-src AND script-src
          # so the framework's own inline <style>/<script> (and app templates using
          # the Frond csp_nonce() global) run under the strict policy without ever
          # adding 'unsafe-inline'. Derives style-src/script-src from default-src /
          # 'self' when TINA4_CSP omits them. The value comes from the request
          # thread-local so it matches the nonce the HTML body stamps on its inline
          # elements.
          ["Content-Security-Policy", Tina4::Csp.resolve_csp_header(Tina4::Csp.current_nonce)],
          ["Referrer-Policy", ENV["TINA4_REFERRER_POLICY"] || "strict-origin-when-cross-origin"],
          ["X-XSS-Protection", "0"],
          ["Permissions-Policy", ENV["TINA4_PERMISSIONS_POLICY"] || "camera=(), microphone=(), geolocation=()"],
          # Cross-Origin-Opener-Policy severs the window-reference link to a
          # cross-origin opener (closing reverse-tab-nabbing + cross-window
          # XS-Leaks that X-Frame-Options does not). Default same-origin-allow-popups:
          # isolates the page from its opener while leaving popups IT opens able to
          # post back, so OAuth/payment popups keep working. TINA4_COOP=same-origin
          # for full isolation, unsafe-none to opt out. Secure-context only (https
          # and http://localhost), inert elsewhere.
          ["Cross-Origin-Opener-Policy", ENV["TINA4_COOP"] || "same-origin-allow-popups"]
          # Cross-Origin-Embedder-Policy is opt-in (ADR-0097): present only when
          # TINA4_COEP names a value the browser recognises.
        ] + [Tina4::Coep.resolve].compact.map { |value| ["Cross-Origin-Embedder-Policy", value] }
      end

      def before_security(request, response)
        warn_csp_default_once if ENV["TINA4_CSP"].nil?
        canonical_headers.each { |name, value| response.headers[name] = value }

        # HSTS is HTTPS-only (SECHDR-DEC-02): a downgrade-protection header on a
        # plain-HTTP response is inert at best and ships a bad max-age on an
        # unencrypted scheme at worst. Emit it ONLY when TINA4_HSTS is set AND the
        # request is HTTPS -- Request.secure_scheme? honours x-forwarded-proto
        # (first hop) then rack.url_scheme, the same source of truth the session
        # cookie's Secure flag uses. Defensive env lookup keeps a non-Request from
        # turning every response into a 500 now that this runs on every request.
        hsts = ENV["TINA4_HSTS"] || ""
        env = request.respond_to?(:env) ? request.env : {}
        if !hsts.empty? && Tina4::Request.secure_scheme?(env)
          response.headers["Strict-Transport-Security"] = "max-age=#{hsts}; includeSubDomains"
        end

        [request, response]
      end

      # Warn once per process that the default CSP is in force (TINA4_CSP unset).
      #
      # Secure-by-default keeps `default-src 'self'` (SECHDR-DEC-01), but that
      # default is invisible: it blocks runtime-injected inline styles, cross-origin
      # fonts/scripts/CDNs, `data:` URIs, and cross-origin WebSocket/XHR (a separate
      # API or LiveKit host) -- and the failure surfaces only in the browser at
      # runtime, long after a deploy has gone green. So the framework says so once,
      # naming the escape hatch. It NEVER fails the boot or a request -- logging a
      # heads-up must not be the reason the server or a request dies. Fires only when
      # TINA4_CSP is ABSENT; setting it (even to empty) is an explicit opt-in.
      def warn_csp_default_once
        return if @csp_default_warned

        @csp_default_warned = true
        message = "TINA4_CSP is not set, so Tina4 is serving the default Content-Security-Policy " \
          "\"default-src 'self'\" on every response. The framework injects a per-response " \
          "nonce into style-src and script-src, so its own inline <style>/<script> (and " \
          "your templates using the csp_nonce() Frond global) work under this policy. The " \
          "default still blocks cross-origin fonts/scripts/CDNs, data: URIs, and " \
          "cross-origin WebSocket/XHR (e.g. a separate API or LiveKit host). If your app " \
          "uses any of these, set TINA4_CSP to a policy that allows them (see " \
          "https://tina4.com); to silence this notice without changing behaviour, set " \
          "TINA4_CSP=\"default-src 'self'\"."
        begin
          Tina4::Log.warning(message)
        rescue StandardError
          # Logging must never break a request.
          warn(message)
        end
      end
    end
  end
end
