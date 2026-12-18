# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0123: a middleware without a hook never opens a route.
#
# Case names are plan/v3/fixtures/middleware_hooks_contract.json's. Every case
# boots the real server in a child process and talks to it over a socket.

require "spec_helper"
require "net/http"
require_relative "support/shutdown_probe"

RSpec.describe "Middleware hooks contract (ADR-0123)" do
  def app_source
    "#{ShutdownProbe.load_guard}\n" + <<~'RUBY'
      # Reads like a guard, but only before_* names are hooks.
      class HookContractGuard
        def self.before(_request, response) = response.json({ error: "no" }, 403)
      end

      class HookContractOnlyBefore
        def self.before_check(_request, _response) = nil
      end

      class HookContractOnlyAfter
        def self.after_check(_request, response)
          response.header("X-After", "ran")
          nil
        end
      end

      class HookContractInherits < HookContractOnlyAfter; end

      wraps = ->(request, response, next_handler) { next_handler.call(request, response) }
      filter = ->(_request, _response) { true }
      page = ->(_request, response) { response.call("the page") }

      Tina4::Router.get("/up") { |_request, response| response.call("up") }
      Tina4::Router.get("/fine") { |_request, response| response.call("fine") }
                   .middleware(HookContractOnlyBefore, HookContractInherits, wraps, filter, "ResponseCache:1")
      Tina4::Router.get("/attach") do |_request, response|
        Tina4::Router.add("GET", "/late", page).middleware(HookContractGuard)
        response.call("attached")
      end
      Tina4::Middleware.use(HookContractGuard) if ENV["TEST_MODE"] == "global"
      Tina4::Router.add("GET", "/admin", page).middleware(HookContractGuard) if ENV["TEST_MODE"] == "route"

      Tina4.run!(__dir__)
    RUBY
  end

  before { @server = nil }
  after { @server&.destroy! }

  def start(mode)
    @dir = SpecTmpdir.create("tina4-mw-hooks")
    File.write(File.join(@dir, "app.rb"), app_source)
    @log = File.join(@dir, "server.log")
    @port = ShutdownProbe.free_port
    env = ShutdownProbe.base_env(
      "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_DEFAULT_WEBSERVER" => "true", "TINA4_PORT" => @port.to_s,
      "TINA4_HOST" => "127.0.0.1", "PORT" => nil, "HOST" => nil, "TEST_MODE" => mode,
      "GEM_PATH" => BundleGemPath.value
    )
    run = lambda do
      spawn(env, RbConfig.ruby, "app.rb", chdir: @dir, out: @log, err: @log, **ProcessGroup.spawn_options)
    end
    defined?(Bundler) ? Bundler.with_unbundled_env(&run) : run.call
  end

  def refused_boot(mode)
    pid = start(mode)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
    status = nil
    while status.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      _pid, status = Process.waitpid2(pid, Process::WNOHANG)
      sleep 0.1 if status.nil?
    end
    if status.nil?
      ProcessGroup.kill(pid)
      Process.wait(pid)
    end
    output = File.read(@log, mode: "rb").force_encoding(Encoding::UTF_8).scrub
    expect(status).not_to be_nil, "the server started although it must refuse to:\n#{output}"
    expect(status.success?).to be(false), output
    output
  end

  def serve
    @server = ShutdownProbe::Server.new(start("fine"), @port, @dir, @log)
    @server.wait_until_serving!("/up", timeout: 60)
  end

  def ask(path)
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 15) do |http|
      http.get(path, "Accept" => "application/json")
    end
  end

  it "a global middleware class without a hook stops the boot" do
    output = refused_boot("global")
    expect(output).to include("Middleware HookContractGuard (global) has no before_* or after_* hook")
    expect(output).to include("its methods are: before.")
  end

  it "a route middleware class without a hook stops the boot and names the route" do
    expect(refused_boot("route")).to include("Middleware HookContractGuard (GET /admin) has no before_* or after_* hook")
  end

  it "a before hook an after hook or an inherited hook is enough to boot" do
    serve
    answer = ask("/fine")
    expect([answer.code, answer["X-After"], answer.body]).to eq(%w[200 ran fine])
  end

  it "a class without a hook attached after the boot refuses its requests" do
    serve
    expect(ask("/attach").code).to eq("200")
    answer = ask("/late")
    expect(answer.code).to eq("500")
    expect(answer.body).not_to include("the page")
    expect(answer.body).to include("INTERNAL_SERVER_ERROR")
  end
end
