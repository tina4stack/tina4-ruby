# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe "Static file serving" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_static_test") }
  let(:pub_dir) { File.join(tmp_dir, "public") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }

  before(:each) do
    Tina4::Router.clear!
    FileUtils.mkdir_p(pub_dir)
  end

  after(:each) { FileUtils.rm_rf(tmp_dir) }

  def mock_env(method, path, headers: {})
    env = {
      "REQUEST_METHOD" => method,
      "PATH_INFO" => path,
      "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost",
      "SERVER_NAME" => "localhost",
      "SERVER_PORT" => "7147",
      "rack.input" => StringIO.new("")
    }
    headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }
    env
  end

  # ── Basic file serving ─────────────────────────────────────────

  describe "serving files" do
    it "serves a plain text file" do
      File.write(File.join(pub_dir, "hello.txt"), "Hello World")
      status, headers, body = app.call(mock_env("GET", "/hello.txt"))
      expect(status).to eq(200)
      expect(body.join).to eq("Hello World")
    end

    it "serves an HTML file" do
      File.write(File.join(pub_dir, "page.html"), "<h1>Page</h1>")
      status, headers, body = app.call(mock_env("GET", "/page.html"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/html")
    end

    it "serves a CSS file with correct content type" do
      File.write(File.join(pub_dir, "style.css"), "body { color: red; }")
      status, headers, _body = app.call(mock_env("GET", "/style.css"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/css")
    end

    it "serves a JavaScript file with correct content type" do
      File.write(File.join(pub_dir, "app.js"), "console.log('hi');")
      status, headers, _body = app.call(mock_env("GET", "/app.js"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("application/javascript")
    end

    it "serves a JSON file with correct content type" do
      File.write(File.join(pub_dir, "data.json"), '{"key":"value"}')
      status, headers, _body = app.call(mock_env("GET", "/data.json"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("application/json")
    end

    it "serves an SVG file with correct content type" do
      File.write(File.join(pub_dir, "icon.svg"), '<svg></svg>')
      status, headers, _body = app.call(mock_env("GET", "/icon.svg"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("image/svg+xml")
    end

    it "serves binary files" do
      binary_content = "\x89PNG\r\n\x1A\n" + ("\x00" * 20)
      File.binwrite(File.join(pub_dir, "image.png"), binary_content)
      status, headers, body = app.call(mock_env("GET", "/image.png"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("image/png")
      expect(body.join.bytes).to eq(binary_content.bytes)
    end

    it "serves files from subdirectories" do
      sub_dir = File.join(pub_dir, "assets", "css")
      FileUtils.mkdir_p(sub_dir)
      File.write(File.join(sub_dir, "main.css"), "body{}")
      status, _headers, body = app.call(mock_env("GET", "/assets/css/main.css"))
      expect(status).to eq(200)
      expect(body.join).to eq("body{}")
    end

    it "returns unknown content type as application/octet-stream" do
      File.write(File.join(pub_dir, "data.xyz"), "unknown format")
      status, headers, _body = app.call(mock_env("GET", "/data.xyz"))
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("application/octet-stream")
    end
  end

  # ── Index files ────────────────────────────────────────────────

  describe "index.html serving" do
    it "serves index.html for directory paths ending with /" do
      File.write(File.join(pub_dir, "index.html"), "<h1>Index</h1>")
      status, _headers, body = app.call(mock_env("GET", "/"))
      expect(status).to eq(200)
      expect(body.join).to include("Index")
    end

    it "serves index.html for directory-like paths without extension" do
      sub = File.join(pub_dir, "about")
      FileUtils.mkdir_p(sub)
      File.write(File.join(sub, "index.html"), "<h1>About</h1>")
      status, _headers, body = app.call(mock_env("GET", "/about"))
      expect(status).to eq(200)
      expect(body.join).to include("About")
    end
  end

  # ── Security ───────────────────────────────────────────────────

  describe "security" do
    it "blocks path traversal with .." do
      status, _headers, _body = app.call(mock_env("GET", "/../../../etc/passwd"))
      expect(status).to eq(404)
    end

    it "blocks encoded path traversal" do
      status, _headers, _body = app.call(mock_env("GET", "/..%2F..%2Fetc/passwd"))
      # Either 404 or the path won't resolve
      expect(status).to eq(404)
    end

    it "blocks double-dot in middle of path" do
      status, _headers, _body = app.call(mock_env("GET", "/public/../secret.txt"))
      expect(status).to eq(404)
    end
  end

  # ── 404 handling ───────────────────────────────────────────────

  describe "404 for missing files" do
    it "returns 404 for nonexistent file" do
      status, _headers, _body = app.call(mock_env("GET", "/nonexistent.txt"))
      expect(status).to eq(404)
    end

    it "returns 404 for nonexistent directory" do
      status, _headers, _body = app.call(mock_env("GET", "/no/such/path/file.txt"))
      expect(status).to eq(404)
    end
  end

  # ── Multiple static directories ────────────────────────────────

  describe "static directory priority" do
    it "serves from public/ directory" do
      File.write(File.join(pub_dir, "from_public.txt"), "from public")
      status, _headers, body = app.call(mock_env("GET", "/from_public.txt"))
      expect(status).to eq(200)
      expect(body.join).to eq("from public")
    end

    it "serves from src/public/ directory" do
      src_pub = File.join(tmp_dir, "src", "public")
      FileUtils.mkdir_p(src_pub)
      File.write(File.join(src_pub, "from_src.txt"), "from src public")

      # Need a fresh app to pick up the new directory
      fresh_app = Tina4::RackApp.new(root_dir: tmp_dir)
      status, _headers, body = fresh_app.call(mock_env("GET", "/from_src.txt"))
      expect(status).to eq(200)
      expect(body.join).to eq("from src public")
    end
  end

  # ── Route priority over static ─────────────────────────────────

  describe "routes vs static" do
    it "routes take priority over static files for /api/ paths" do
      # Static files under /api/ are not checked due to fast-path
      Tina4.get("/api/data") { |_req, res| res.json({ source: "route" }) }
      FileUtils.mkdir_p(File.join(pub_dir, "api"))
      File.write(File.join(pub_dir, "api", "data"), '{"source":"static"}')

      status, _headers, body = app.call(mock_env("GET", "/api/data"))
      expect(status).to eq(200)
      parsed = JSON.parse(body.join)
      expect(parsed["source"]).to eq("route")
    end
  end

  # ── Cache revalidation (no-cache + validators + 304) ───────────
  #
  # Policy (identical across all four Tina4 frameworks): a served static asset
  # carries `cache-control: no-cache, must-revalidate` + an ETag + Last-Modified,
  # and a conditional request whose validator still matches gets a bare 304 (no
  # body). Real temp files drive the real static-serve path — no mocks.

  describe "cache revalidation" do
    it "carries no-cache/must-revalidate + a non-empty ETag + Last-Modified" do
      File.write(File.join(pub_dir, "app.js"), "console.log('v1');")
      status, headers, body = app.call(mock_env("GET", "/app.js"))

      expect(status).to eq(200)
      expect(headers["cache-control"]).to eq("no-cache, must-revalidate")
      expect(headers["etag"]).to be_a(String)
      expect(headers["etag"]).not_to be_empty
      expect(headers["last-modified"]).to be_a(String)
      expect(headers["last-modified"]).not_to be_empty
      # Sanity: Last-Modified is a valid HTTP-date.
      expect { Time.httpdate(headers["last-modified"]) }.not_to raise_error
      expect(body.join).to eq("console.log('v1');")
    end

    it "returns 304 with no body when If-None-Match matches the ETag" do
      File.write(File.join(pub_dir, "style.css"), "body{color:red}")
      _s, first_headers, _b = app.call(mock_env("GET", "/style.css"))
      etag = first_headers["etag"]
      expect(etag).not_to be_nil

      status, headers, body = app.call(
        mock_env("GET", "/style.css", headers: { "If-None-Match" => etag })
      )
      expect(status).to eq(304)
      # A 304 body is a Rack body, not always an Array (ADR-0050): read it with each.
      expect(body.to_enum(:each).to_a.join).to eq("")  # bare 304 — no body
      expect(headers["etag"]).to eq(etag)   # validator still echoed
      expect(headers["cache-control"]).to eq("no-cache, must-revalidate")
    end

    it "still serves 200 + body when If-None-Match does NOT match (negative)" do
      File.write(File.join(pub_dir, "logo.svg"), "<svg>a</svg>")
      status, _headers, body = app.call(
        mock_env("GET", "/logo.svg", headers: { "If-None-Match" => 'W/"deadbeef-1"' })
      )
      expect(status).to eq(200)
      expect(body.join).to eq("<svg>a</svg>")
    end

    it "returns 304 when If-Modified-Since is not older than the file" do
      File.write(File.join(pub_dir, "data.json"), '{"v":1}')
      _s, first_headers, _b = app.call(mock_env("GET", "/data.json"))
      last_modified = first_headers["last-modified"]

      status, _headers, body = app.call(
        mock_env("GET", "/data.json", headers: { "If-Modified-Since" => last_modified })
      )
      expect(status).to eq(304)
      expect(body.to_enum(:each).to_a.join).to eq("")
    end

    it "still serves 200 + body when If-Modified-Since is older than the file (negative)" do
      File.write(File.join(pub_dir, "fresh.txt"), "fresh bytes")
      status, _headers, body = app.call(
        mock_env("GET", "/fresh.txt",
                 headers: { "If-Modified-Since" => "Wed, 01 Jan 2020 00:00:00 GMT" })
      )
      expect(status).to eq(200)
      expect(body.join).to eq("fresh bytes")
    end
  end

  # ── Feature 41 shared contract (static_contract.json) ──────────
  # ADR-0050 realpath + separator confinement, dotfile block, and the
  # TINA4_PUBLIC_DIR override — driven through the real Rack pipeline with REAL
  # files and a REAL symlink, no mocks.

  describe "static contract (feature 41)" do
    it "a legit asset is served with its content type" do
      FileUtils.mkdir_p(File.join(pub_dir, "css"))
      File.write(File.join(pub_dir, "css", "app.css"), "body{color:green}")
      status, headers, body = app.call(mock_env("GET", "/css/app.css"))
      expect(status).to eq(200)
      expect(body.join).to eq("body{color:green}")
      expect(headers["content-type"]).to eq("text/css")
    end

    it "a dot dot traversal path is refused" do
      # A real secret one level ABOVE the public root.
      File.write(File.join(tmp_dir, "secret.env"), "TINA4_SECRET=leaked")
      status, _headers, _body = app.call(mock_env("GET", "/css/../../secret.env"))
      expect(status).to eq(404)
    end

    it "a symlink escaping the public dir is refused" do
      # A real secret OUTSIDE the public dir, reached by a real symlink placed
      # INSIDE it. A lexical `..` check cannot see this; realpath containment must.
      secret = File.join(tmp_dir, "outside-secret.txt")
      File.write(secret, "SUPER SECRET")
      File.symlink(secret, File.join(pub_dir, "leak.txt"))

      status, _headers, body = app.call(mock_env("GET", "/leak.txt"))
      expect(status).to eq(404)
      expect(body.join).not_to include("SUPER SECRET")
    end

    it "a dotenv file is refused" do
      File.write(File.join(pub_dir, ".env"), "TINA4_SECRET=leaked")
      status, _headers, body = app.call(mock_env("GET", "/.env"))
      expect(status).to eq(404)
      expect(body.join).not_to include("leaked")
    end

    it "a dotgit file is refused" do
      FileUtils.mkdir_p(File.join(pub_dir, ".git"))
      File.write(File.join(pub_dir, ".git", "config"), "[core]")
      status, _headers, _body = app.call(mock_env("GET", "/.git/config"))
      expect(status).to eq(404)
    end

    it "tina4 public dir env relocates the root" do
      # A separate public root selected purely by TINA4_PUBLIC_DIR; the app's
      # own public/ deliberately lacks the asset, so a hit proves the override.
      custom = Dir.mktmpdir("tina4_static_custom")
      File.write(File.join(custom, "brand.css"), ".brand{color:teal}")
      ENV["TINA4_PUBLIC_DIR"] = custom
      begin
        status, _headers, body = app.call(mock_env("GET", "/brand.css"))
        expect(status).to eq(200)
        expect(body.join).to eq(".brand{color:teal}")
      ensure
        ENV.delete("TINA4_PUBLIC_DIR")
        FileUtils.rm_rf(custom)
      end
    end
  end
end
