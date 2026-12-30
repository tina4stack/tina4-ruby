# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A forked child never speaks on its parent's database session, for the drivers
# whose client library hides its socket: Firebird (the fb gem) and SQL Server
# (tiny_tds) (ADR-0074).
#
# The fb gem leaks the cursor of every Connection#execute that raises, with a
# live statement. A forked child that collects garbage frees those cursors
# (isc_dsql_free_statement) and, at exit, detaches the attachment - over the
# PARENT's socket, while the parent uses it. Measured before this fix (Firebird
# 5.0.2, client 4.0.6, 200 rounds): the parent's attachment was dropped and
# silently reopened 600 times, or the parent aborted (exit 134). The drivers
# now record the sockets a connect opened and point them at /dev/null in the
# child, and the Firebird driver drops a failed execute's cursor at once (a
# child that freed one on /dev/null segfaulted at exit).
#
# tiny_tds showed no harm to the parent in the same probe; the SQL Server cases
# prove the child holds no socket to the server (200 of 200 children did
# before), which is the ADR-0074 contract.
#
# NO MOCKS: spec/support/fork_gc_probe.rb runs in its own process against a
# real Firebird / SQL Server; the InheritedSockets cases use a real TCPServer.

require "spec_helper"
require "json"
require "socket"
require "tempfile"
require "tina4"
require_relative "support/process_group"

RSpec.describe "Fork safety for drivers that hide their socket (ADR-0074)" do
  GC_PROBE = File.expand_path("support/fork_gc_probe.rb", __dir__)
  GC_PROBE_LIB = File.expand_path("../lib", __dir__)
  # Enough rounds that the unguarded parent fails every run (measured: every
  # round lost the attachment).
  GC_PROBE_ROUNDS = 200
  # A guarded run takes seconds. An unguarded one can wedge: a child and the
  # parent each wait for a reply on the one socket, inside the fb gem, which
  # never releases the GVL, so no signal short of KILL ends it.
  GC_PROBE_DEADLINE = 240

  # Run the probe in its own process group; a probe still running at the
  # deadline is killed with every child it forked. [status | :hung, stdout, stderr]
  def run_gc_probe(*args)
    out = Tempfile.new("forksafe-out")
    err = Tempfile.new("forksafe-err")
    pid = Process.spawn(RbConfig.ruby, GC_PROBE, *args, out: out.path, err: err.path, **ProcessGroup.spawn_options)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + GC_PROBE_DEADLINE
    status = nil
    while status.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      _, status = Process.wait2(pid, Process::WNOHANG)
      sleep 0.2 if status.nil?
    end
    if status.nil?
      ProcessGroup.kill(pid)
      Process.wait(pid)
      status = :hung
    end
    [status, File.read(out.path), File.read(err.path)]
  ensure
    out&.close!
    err&.close!
  end

  before do
    skip "[needs:os=posix] Process.fork does not exist on this platform" unless Process.respond_to?(:fork)
  end

  { "firebird" => "TINA4_TEST_FIREBIRD_URL", "mssql" => "TINA4_TEST_MSSQL_URL" }.each do |engine, env_key|
    %w[0 default].each do |pool|
      it "keeps the parent's #{engine} session whole while forked children GC and exit (pool #{pool})" do
        url = ENV[env_key].to_s
        skip "[needs:#{engine}] #{env_key} is not set" if url.empty?

        status, out, err = run_gc_probe(GC_PROBE_LIB, url, pool, GC_PROBE_ROUNDS.to_s, engine)
        expect(status).not_to eq(:hung), "the parent wedged: still running after #{GC_PROBE_DEADLINE}s"
        expect(status.success?).to be(true), "probe failed (#{status.inspect}): #{err[-3000, 3000]}"
        report = JSON.parse(out.lines.last)
        puts "fork GC probe #{engine} pool #{pool}: #{report.inspect}"
        expect(report["rounds"]).to eq(GC_PROBE_ROUNDS)
        expect(report["errors"]).to eq(0), "the parent's queries failed: #{report['first_errors'].inspect}"
        expect(report["sessions"].length).to eq(1),
                                             "the parent's session must be the one it opened: #{report['sessions'].inspect}"
        expect(report["bad_exits"]).to eq(0), "every child must exit cleanly"
        expect(report["parent_server_sockets"]).to be >= 1, "the probe must see the parent's own socket"
        expect(report["child_server_sockets"]).to eq(0),
                                                  "a forked child must hold no socket it can write on to the server"
      end
    end
  end

  describe Tina4::InheritedSockets do
    def accept_with(server, &block)
      client = nil
      records = Tina4::InheritedSockets.opened_by("127.0.0.1", server.addr[1]) do
        client = block.call
      end
      [client, server.accept, records]
    end

    it "records the socket a connect opened to the server, and no other" do
      server = TCPServer.new("127.0.0.1", 0)
      other = TCPServer.new("127.0.0.1", 0)
      stray = nil
      client, peer, records = accept_with(server) do
        stray = TCPSocket.new("127.0.0.1", other.addr[1]) # another server: not this connection's
        TCPSocket.new("127.0.0.1", server.addr[1])
      end
      expect(records.map(&:first)).to eq([client.fileno])
      expect(records.first[2]).to eq("127.0.0.1:#{server.addr[1]}")
    ensure
      [client, peer, stray, server, other].each { |io| io&.close }
    end

    it "points the recorded socket at /dev/null in a forked child, leaving the parent's copy working" do
      server = TCPServer.new("127.0.0.1", 0)
      client, peer, records = accept_with(server) { TCPSocket.new("127.0.0.1", server.addr[1]) }
      pid = fork do
        Tina4::InheritedSockets.leave!(records)
        begin
          client.write("child")
          client.flush
        rescue StandardError
          nil
        end
        exit!(0)
      end
      Process.wait(pid)
      expect(IO.select([peer], nil, nil, 0.5)).to be_nil, "the child's bytes must not reach the server"
      client.write("parent")
      client.flush
      expect(peer.readpartial(64)).to eq("parent")
    ensure
      [client, peer, server].each { |io| io&.close }
    end

    it "leaves a descriptor alone once its number belongs to another socket" do
      server = TCPServer.new("127.0.0.1", 0)
      first, first_peer, records = accept_with(server) { TCPSocket.new("127.0.0.1", server.addr[1]) }
      first.close
      first_peer.close
      second = TCPSocket.new("127.0.0.1", server.addr[1])
      second_peer = server.accept
      expect(second.fileno).to eq(records.first.first), "the test needs the number reused"
      Tina4::InheritedSockets.leave!(records)
      second.write("still mine")
      second.flush
      expect(second_peer.readpartial(64)).to eq("still mine")
    ensure
      [second, second_peer, server].each { |io| io&.close }
    end
  end
end
