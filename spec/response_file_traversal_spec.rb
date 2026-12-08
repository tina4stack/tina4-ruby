# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "tmpdir"
require "spec_helper"

# Regression: Response#file must not serve a file outside its root.
#
# The bug: the natural spelling of a download route,
#
#     response.file("downloads/" + name)   # name = "../secret.env"
#
# served any file the process could read.
#
# Two properties are pinned, and BOTH matter:
#
#   - the single-hop escape "downloads/../secret.env" is refused. This is the
#     discriminating case. A deep "../../../.." chain can climb above / and
#     resolve to nothing, so it can 404 on a VULNERABLE build too - a spec
#     that only checks the deep chain passes against the bug.
#   - a legitimate file inside the root is still served. Without this negative
#     control, a "fix" that simply breaks file() would pass.
#
# No mocks: real files on a real temp filesystem.
RSpec.describe "Tina4::Response#file path confinement" do
  around do |example|
    Dir.mktmpdir("tina4-trav") do |dir|
      @root = File.realpath(dir)
      Dir.mkdir(File.join(@root, "downloads"))
      # binwrite: Response#file serves bytes, and a text-mode write on Windows
      # stores "\r\n", so the byte comparison below would fail there.
      File.binwrite(File.join(@root, "downloads", "report.txt"), "PUBLIC REPORT\n")
      File.write(File.join(@root, "secret.env"), "TINA4_SECRET=super-secret-value\n")
      Dir.chdir(@root) { example.run }
    end
  end

  # file() streams (ADR-0050): the body is an open file until a server sends
  # it. Each served response is read here and closed, so the bytes are
  # checkable and Windows can delete the temp files afterwards. (An anonymous
  # Struct: a constant here would land on Object.)
  def serve(path, root: nil)
    response = Tina4::Response.new
    response.file(path, root: root)
    Struct.new(:status_code, :body).new(response.status_code, Tina4::ResponseFile.drain(response.to_rack[2]))
  end

  it "serves a file inside the root (NEGATIVE CONTROL)" do
    response = serve("downloads/report.txt")
    expect(response.status_code).to eq(200)
    expect(response.body).to eq("PUBLIC REPORT\n")
  end

  it "refuses a single-hop escape to a real file next door" do
    response = serve("downloads/../secret.env")
    expect(response.status_code).to eq(403)
    expect(response.body.to_s).not_to include("super-secret-value")
  end

  it "refuses a deep traversal chain" do
    expect(serve("../../../../../../etc/passwd").status_code).to eq(403)
  end

  it "refuses an absolute path outside a DECLARED root (no '..' at all)" do
    # A file that REALLY exists outside the root, on every platform. "/etc/passwd"
    # only exists on POSIX: on Windows it is drive-relative and missing, so the
    # answer was a 404 that never reached the containment check.
    outside = File.join(Dir.tmpdir, "tina4-trav-outside-#{Process.pid}.txt")
    File.binwrite(outside, "OUTSIDE SECRET\n")
    begin
      response = serve(File.expand_path(outside), root: @root)
      expect(response.status_code).to eq(403)
      expect(response.body.to_s).not_to include("OUTSIDE SECRET")
    ensure
      File.unlink(outside)
    end
  end

  # REGRESSION CONTROL. Confinement once defaulted to Dir.pwd, so every
  # legitimate absolute path outside the project answered 403 - a missing file
  # reported Forbidden instead of Not Found. Unrooted, an absolute path is the
  # caller's business (Express res.sendFile, Rails send_file, ASP.NET
  # PhysicalFile all serve one), so this must NOT be 403.
  it "serves an absolute path when NO root is declared" do
    outside = File.join(Dir.tmpdir, "tina4-outside-#{Process.pid}.txt")
    File.binwrite(outside, "OUTSIDE\n")
    begin
      response = serve(outside)
      expect(response.status_code).to eq(200)
      expect(response.body).to eq("OUTSIDE\n")
    ensure
      File.unlink(outside)
    end
    expect(serve("/nonexistent/path/to/file.css").status_code).to eq(404)
  end

  it "honours an explicit root instead of the working directory" do
    downloads = File.join(@root, "downloads")
    Dir.chdir(downloads) do
      expect(serve("report.txt", root: downloads).status_code).to eq(200)
      expect(serve("../secret.env", root: downloads).status_code).to eq(403)
    end
  end
end
