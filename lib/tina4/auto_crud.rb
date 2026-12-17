# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"

module Tina4
  module AutoCrud
    # PAGE-DEC-01: the maximum per-page size the list handler will honour, no
    # matter what a caller asks for via ?limit=/?per_page=. 100 is not an
    # arbitrary pick - it is the SAME row cap ORM.all/db.fetch already default
    # to, and the number Node's AutoCrud shares via its own DEFAULT_ROW_CAP
    # constant. Without this a client could request the whole table in one
    # query (?limit=1000000).
    MAX_PER_PAGE = 100

    # The offset ceiling, 2^53-1: the largest integer every runtime in the
    # family (JavaScript's Number included) holds exactly, inside PostgreSQL's
    # bigint. A bigger offset is clamped to it rather than reaching the driver.
    MAX_OFFSET = 9_007_199_254_740_991

    class << self
      # Track registered model classes
      def models
        @models ||= []
      end

      # Per-model public-writes flag (model_class => Boolean).
      # Default secure; only set true when a model is registered `public: true`.
      # Mirrors tina4-php's `$this->public` map. Write routes stay gated unless
      # a model is explicitly opted out.
      def public_flags
        @public_flags ||= {}
      end

      # Per-model secure-reads flag (model_class => Boolean). Default false:
      # the read routes stay public (ADR-0094). Mirrors tina4-php's
      # `$this->secureReads` map.
      def secure_read_flags
        @secure_read_flags ||= {}
      end

      # Register a model for auto-CRUD.
      #
      # @param model_class [Class] the ORM subclass to expose
      # @param public [Boolean] when true, the generated write routes
      #   (POST/PUT/DELETE) opt OUT of the framework's secure-by-default write
      #   gate — they are marked `.no_auth`. Default false keeps writes gated
      #   (a valid bearer token is required), matching the router's rule that
      #   POST/PUT/PATCH/DELETE require auth unless explicitly opened. Parity
      #   with tina4-python / tina4-php.
      # @param secure_reads [Boolean] when true, the read routes (GET list and
      #   GET by id) require a valid token as well, as a `.secure` route does,
      #   and route lists and Swagger show them secured. Default false keeps
      #   reads public (ADR-0094).
      def register(model_class, public: false, secure_reads: false)
        models << model_class unless models.include?(model_class)
        public_flags[model_class] = public
        secure_read_flags[model_class] = secure_reads
      end

      # Generate REST endpoints for all registered models
      def generate_routes(prefix: "/api")
        models.each do |model_class|
          generate_routes_for(model_class, prefix: prefix, public: public_flags[model_class],
                                           secure_reads: secure_read_flags[model_class])
        end
      end

      # Build a sample request body from ORM field definitions.
      def build_example(model_class)
        example = {}
        return example unless model_class.respond_to?(:field_definitions)

        model_class.field_definitions.each do |name, opts|
          next if opts[:primary_key] && opts[:auto_increment]

          case opts[:type]
          when :integer
            example[name.to_s] = 0
          when :numeric, :float, :decimal
            example[name.to_s] = 0.0
          when :boolean
            example[name.to_s] = true
          when :datetime
            example[name.to_s] = "2024-01-01T00:00:00"
          else
            example[name.to_s] = "string"
          end
        end
        example
      end

      # Generate REST endpoints for a single model class.
      #
      # @param model_class [Class] the ORM subclass to expose
      # @param prefix [String] URL prefix for the generated routes
      # @param public [Boolean, nil] when true, the write routes
      #   (POST/PUT/DELETE) opt out of the secure-by-default gate via
      #   `.no_auth`. When nil (the default), the flag stored at register()
      #   time is used, falling back to false (secure).
      # @param secure_reads [Boolean, nil] when true, the read routes (GET list
      #   and GET by id) are marked `.secure`. When nil (the default), the flag
      #   stored at register() time is used, falling back to false (public reads).
      def generate_routes_for(model_class, prefix: "/api", public: nil, secure_reads: nil)
        table = model_class.table_name
        pk = model_class.primary_key_field || :id
        pretty_name = table.to_s.split("_").map(&:capitalize).join(" ")
        example_body = build_example(model_class)

        # Explicit arg wins; otherwise fall back to the flag recorded by
        # register(), otherwise secure-by-default.
        is_public = public.nil? ? (public_flags[model_class] || false) : public
        reads_secure = secure_reads.nil? ? secure_read_flags[model_class] == true : secure_reads

        # GET /api/{table} -- list all with pagination, filtering, sorting
        list_route = Tina4::Router.add("GET", "#{prefix}/#{table}", proc { |req, res|
          begin
            per_page = query_int(req.query["per_page"] || req.query["limit"], 10)
            # PAGE-DEC-01: cap an oversized ?per_page=/?limit= BEFORE it is used to
            # derive offset below, so the offset lines up with the size actually
            # used (a client can no longer request the whole table in one query).
            # PAGE-DEC-01 completed (3.13.171): floor it at 1 as well, so ?limit=0
            # can no longer bypass the cap (it read the whole table). A
            # non-numeric value falls back to the default 10, as in Python.
            per_page = [[per_page, MAX_PER_PAGE].min, 1].max
            page     = query_int(req.query["page"], 1)
            # PAGE-DEC-01: clamp page < 1 -> page 1 BEFORE deriving offset, so
            # offset=(page-1)*per_page can never go negative (page=0/negative used
            # to hand PostgreSQL a negative OFFSET - a driver error - and silently
            # misbehave on SQLite, while the envelope reported page:0).
            page     = [page, 1].max
            limit    = per_page
            offset   = req.query["offset"] ? query_int(req.query["offset"], 0) : (page - 1) * per_page
            # PAGE-DEC-01 completed: the offset is clamped to [0, MAX_OFFSET], so a
            # negative ?offset= never reaches SQL (a hard error on PostgreSQL) and a
            # huge one, or one derived from a huge ?page=, is clamped instead of
            # overflowing the driver.
            offset   = [[offset, 0].max, MAX_OFFSET].min

            # Filter support: ?filter[field]=value. ADR-0069: ANY bracket key is
            # captured and must resolve to a declared field (attribute or its
            # mapped column); an unknown key is a 400 before any SQL runs.
            #
            # The query parser keeps bracketed keys flat, so a list or map shows
            # up as "sort[...]" or "filter[name][...]": a 400, never ignored.
            if req.query.keys.any? { |key| key.start_with?("sort[") }
              next res.error("INVALID_QUERY_PARAMETER",
                             "Query parameter 'sort' must be a single comma-separated string", 400)
            end

            filter_conditions = []
            filter_values = []
            unknown_filter_field = nil
            nested_filter_field = nil
            req.query.each do |key, value|
              next unless key =~ /\Afilter\[(.*)\]\z/m

              filter_key = Regexp.last_match(1)
              if filter_key.include?("][")
                nested_filter_field = filter_key.split("][", 2).first
                break
              end
              column = model_class.resolve_field_column(filter_key)
              unless column
                unknown_filter_field = filter_key
                break
              end
              filter_conditions << "#{column} = ?"
              filter_values << value
            end
            if nested_filter_field
              next res.error("INVALID_QUERY_PARAMETER",
                             "Filter value for '#{nested_filter_field}' must be a single value", 400)
            end
            next res.error("UNKNOWN_FIELD", "Unknown filter field '#{unknown_filter_field}'", 400) if unknown_filter_field

            # ADR-0094: ?search=term full-text filters the list — a
            # case-insensitive LIKE %term% OR'd across the model's declared
            # string/text columns, added to the WHERE before limit/offset so the
            # envelope's total reflects the filtered set. A model with no
            # string/text column simply matches nothing; it never errors. This is
            # what the CRUD admin grid (and any client) uses to search.
            apply_search_clause(model_class, req.query["search"], filter_conditions, filter_values)

            order_by, unknown_sort_field = parse_sort(model_class, req.query["sort"])
            next res.error("UNKNOWN_FIELD", "Unknown sort field '#{unknown_sort_field}'", 400) if unknown_sort_field

            # ADR-0094: honour an explicit ?sort_dir=asc|desc for a single bare
            # ?sort=column (the CRUD grid's spelling). See #apply_sort_direction.
            order_by = apply_sort_direction(order_by, req.query["sort"], req.query["sort_dir"])

            if filter_conditions.empty?
              records = model_class.all(limit: limit, offset: offset, order_by: order_by)
              total = model_class.count
            else
              where_clause = filter_conditions.join(" AND ")
              # Fetch THIS page in SQL (limit + offset) and take the total from a
              # COUNT(*) over the same filter — never rows-returned, never an
              # in-memory re-slice by the absolute offset (ADR-0043 root causes 2
              # and 3, which returned zero rows for a valid page).
              records = model_class.where(where_clause, filter_values,
                                          limit: limit, offset: offset, order_by: order_by)
              total = model_class.count(where_clause, filter_values)
            end

            # Build the envelope through the ONE canonical derivation — the same
            # DatabaseResult#to_paginate ADR-0043 fixed — so the REST list endpoint
            # can never drift from it again. Exactly seven snake_case keys:
            # records, total, page, per_page, total_pages, limit, offset. `records`
            # is this page verbatim, `total` the true COUNT, and page/per_page/
            # total_pages/limit/offset are all derived from the query that ran.
            page_result = Tina4::DatabaseResult.new(
              records.map { |r| r.to_h }, count: total, limit: limit, offset: offset
            )
            res.json(page_result.to_paginate)
          rescue => e
            res.json({ error: e.message }, status: 500)
          end
        }, swagger_meta: { summary: "List all #{pretty_name}", tags: [table.to_s],
                           model: model_class, model_list: true })

        # GET /api/{table}/{id} -- get single record
        get_route = Tina4::Router.add("GET", "#{prefix}/#{table}/{id}", proc { |req, res|
          begin
            record = find_addressed_record(model_class, req.params["id"])
            if record
              res.json({ data: record.to_h })
            else
              res.json({ error: "Not found" }, status: 404)
            end
          rescue => e
            res.json({ error: e.message }, status: 500)
          end
        }, swagger_meta: { summary: "Get #{pretty_name} by ID", tags: [table.to_s],
                           model: model_class })
        # Opt-in: reads need a token too.
        [list_route, get_route].each(&:secure) if reads_secure

        # POST /api/{table} -- create record
        post_route = Tina4::Router.add("POST", "#{prefix}/#{table}", proc { |req, res|
          begin
            # CRUD-MASS-ASSIGNMENT: allow-list before the body ever reaches
            # the model (guards is_deleted + strips the PK -- see the helper).
            attributes = allow_listed_attributes(model_class, req.body_parsed, is_create: true)
            record = model_class.new(attributes)
            # CRUD-VALIDATION-STATUS (CRUD-DEC-01): build + save directly
            # (not .create, which returns the literal `false` on failure --
            # calling .persisted? on that raised NoMethodError, caught by the
            # generic rescue below as a stray 500). #save already returns
            # self/false and #errors already carries the field messages, so
            # this is the SAME safe pattern the PUT handler uses.
            if record.save
              res.json({ data: record.to_h }, status: 201)
            else
              res.json({ errors: record.errors }, status: 422)
            end
          rescue => e
            res.json({ error: e.message }, status: 500)
          end
        }, swagger_meta: {
          summary: "Create #{pretty_name}",
          tags: [table.to_s],
          # Reference the model's components.schemas entry ($ref, keyed by the
          # model CLASS name) instead of a bare {type:object}; the generated
          # example stays as a sample body. See decisions doc S2.
          model: model_class,
          example: example_body
        })

        # Secure-by-default: only opt out of the write gate when public: true.
        post_route.no_auth if is_public

        # PUT /api/{table}/{id} -- update record
        put_route = Tina4::Router.add("PUT", "#{prefix}/#{table}/{id}", proc { |req, res|
          begin
            record = find_addressed_record(model_class, req.params["id"])
            unless record
              next res.json({ error: "Not found" }, status: 404)
            end

            # CRUD-MASS-ASSIGNMENT: allow-list -- the row is addressed by the
            # URL {id}, never by the body (see the helper).
            attributes = allow_listed_attributes(model_class, req.body_parsed, is_create: false)
            attributes.each do |key, value|
              setter = "#{key}="
              record.__send__(setter, value) if record.respond_to?(setter)
            end

            if record.save
              res.json({ data: record.to_h })
            else
              res.json({ errors: record.errors }, status: 422)
            end
          rescue => e
            res.json({ error: e.message }, status: 500)
          end
        }, swagger_meta: {
          summary: "Update #{pretty_name}",
          tags: [table.to_s],
          # $ref the model schema instead of {type:object} (see decisions S2).
          model: model_class,
          example: example_body
        })

        # Secure-by-default: only opt out of the write gate when public: true.
        put_route.no_auth if is_public

        # DELETE /api/{table}/{id} -- delete record
        delete_route = Tina4::Router.add("DELETE", "#{prefix}/#{table}/{id}", proc { |req, res|
          begin
            record = find_addressed_record(model_class, req.params["id"])
            unless record
              next res.json({ error: "Not found" }, status: 404)
            end

            if record.delete
              res.json({ message: "Deleted" })
            else
              res.json({ error: "Delete failed" }, status: 500)
            end
          rescue => e
            res.json({ error: e.message }, status: 500)
          end
        }, swagger_meta: { summary: "Delete #{pretty_name}", tags: [table.to_s] })

        # Secure-by-default: only opt out of the write gate when public: true.
        delete_route.no_auth if is_public
      end

      # Discover ORM model classes from a directory and register them.
      #
      # @param models_dir [String] directory to scan (default "src/orm")
      # @param prefix [String] URL prefix for generated routes (default "/api")
      # @param public [Boolean] when true, opt discovered models' write routes
      #   out of the secure-by-default gate (see .register). Default false keeps
      #   writes gated. Parity with tina4-python / tina4-php.
      # @param secure_reads [Boolean] when true, discovered models' read routes
      #   require a token (see .register). Default false keeps reads public.
      # @return [Array<String>] list of discovered model class names
      def discover(models_dir = "src/orm", prefix: "/api", public: false, secure_reads: false)
        discovered = []
        return discovered unless Dir.exist?(models_dir)

        Dir.glob(File.join(models_dir, "*.rb")).each do |file|
          require_relative File.expand_path(file)
        end

        # Find all ORM subclasses that have a table_name
        ObjectSpace.each_object(Class).select { |c| c < Tina4::ORM rescue false }.each do |klass|
          # An anonymous subclass (Class.new(Tina4::ORM)) has no name, so it was
          # not loaded from a model file, and asking it for its default table
          # name raises. Skip it rather than fail the whole discovery.
          next if klass.name.nil?
          next unless klass.respond_to?(:table_name) && klass.table_name
          register(klass, public: public, secure_reads: secure_reads)
          discovered << klass.name
        end

        generate_routes(prefix: prefix) unless discovered.empty?
        discovered
      end

      def clear!
        @models = []
        @public_flags = {}
        @secure_read_flags = {}
      end

      # Alias for parity with other frameworks
      alias_method :clear, :clear!

      private

      # A query-string value as an Integer: a whole number (optional sign,
      # surrounding spaces) or the default. "abc".to_i would be 0.
      def query_int(value, default)
        text = value.to_s.strip
        text.match?(/\A[+-]?\d+\z/) ? text.to_i : default
      end

      # CRUD-MASS-ASSIGNMENT: filter a write body down to writable columns
      # before it ever reaches `.new`/the setter loop. Only DECLARED fields
      # (model_class.field_definitions) pass through; is_deleted is never
      # client-writable (soft-delete is mutated only by #delete/#restore);
      # and the primary key is stripped except a genuinely natural
      # (single-column, non-auto_increment) key on CREATE -- the documented
      # way to choose one (build_example keeps such a key in the sample
      # body). Every other case strips it: an auto-increment CREATE (the
      # database assigns it -- a client-supplied id previously let a POST
      # silently claim/overwrite an unrelated row), and EVERY update (the
      # row is addressed by the URL {id} alone; a body PK would otherwise
      # move #save's own pk_filter WHERE clause off the URL-addressed row).
      def allow_listed_attributes(model_class, data, is_create:)
        return {} unless data.is_a?(Hash)

        defs = model_class.respond_to?(:field_definitions) ? model_class.field_definitions : {}
        pk_fields = model_class.respond_to?(:primary_key_fields) ? model_class.primary_key_fields.map(&:to_s) : []
        single_pk = pk_fields.length == 1 ? pk_fields.first : nil
        auto_increment = single_pk && defs[single_pk.to_sym] && defs[single_pk.to_sym][:auto_increment]
        strip_pk = is_create ? !(single_pk && !auto_increment) : true

        # ADR-0069: a body key is written only when it resolves to a DECLARED
        # field, by attribute name or its mapped column - the SAME resolver the
        # list route's filter/sort use. Anything else is dropped (writes drop,
        # reads 400).
        data.each_with_object({}) do |(key, value), allowed|
          attribute = model_class.resolve_field(key)
          next unless attribute

          attribute_name = attribute.to_s
          next if attribute_name == "is_deleted"
          next if strip_pk && pk_fields.include?(attribute_name)

          allowed[attribute_name] = value
        end
      end

      # The row a URL {id} addresses, or nil. The id is bound, never
      # interpolated; ORM.coerce_primary_key keeps a string natural key as-is
      # and answers nil for a non-integer id on an integer key (-> 404).
      def find_addressed_record(model_class, raw_id)
        id = model_class.coerce_primary_key(raw_id)
        id.nil? ? nil : model_class.find_by_id(id)
      end

      # ADR-0094: append the ?search=term clause — a case-insensitive LIKE
      # %term% OR'd across the model's declared string/text columns — onto the
      # WHERE being built (conditions + bound values), before limit/offset so
      # the envelope's total reflects the filtered set. A blank term, or a
      # model with no string/text column, adds nothing (matches nothing, never
      # errors). Mutates the two arrays in place and returns nil.
      def apply_search_clause(model_class, raw_term, conditions, values)
        term = raw_term.to_s.strip
        return if term.empty?

        columns = model_class.field_definitions
                             .select { |_name, opts| %i[string text].include?(opts[:type]) }
                             .keys
                             .map { |attr| model_class.resolve_field_column(attr) || attr.to_s }
        return if columns.empty?

        conditions << "(#{columns.map { |col| "#{col} LIKE ?" }.join(' OR ')})"
        columns.each { values << "%#{term}%" }
        nil
      end

      # ADR-0094: honour an explicit ?sort_dir=asc|desc for a single bare
      # ?sort=column (the CRUD grid's spelling). The Mongo-style "-field,field"
      # sort keeps its own inline direction and ignores sort_dir. An unknown
      # sort column is already a 400 (ADR-0069); the CRUD grid only ever emits
      # real model columns, so it never trips that — this just adds the
      # direction toggle its headers need. Returns order_by with its trailing
      # direction replaced, or unchanged when sort_dir does not apply.
      def apply_sort_direction(order_by, sort_param, sort_dir)
        param = sort_param.to_s.strip
        return order_by if order_by.nil? || sort_dir.nil? || param.empty? ||
                           param.include?(",") || param.start_with?("-")

        direction = sort_dir.to_s.downcase == "desc" ? "DESC" : "ASC"
        order_by.sub(/\s+(?:ASC|DESC)\s*\z/i, " #{direction}")
      end

      # Parse the sort parameter: "-name,created_at" => "name DESC, created_at ASC".
      #
      # ADR-0069: each part (empty parts skipped, a leading "-" means DESC) must
      # resolve to a declared field; the ORDER BY is built ONLY from resolved
      # columns plus ASC/DESC. Returns [order_by_or_nil, unknown_field_or_nil].
      def parse_sort(model_class, sort_str)
        return [nil, nil] if sort_str.nil? || sort_str.empty?

        parts = []
        sort_str.split(",").each do |part|
          part = part.strip
          next if part.empty?

          descending = part.start_with?("-")
          field = descending ? part[1..].strip : part
          column = model_class.resolve_field_column(field)
          return [nil, field] unless column

          parts << "#{column} #{descending ? 'DESC' : 'ASC'}"
        end
        [parts.empty? ? nil : parts.join(", "), nil]
      end
    end
  end
end
