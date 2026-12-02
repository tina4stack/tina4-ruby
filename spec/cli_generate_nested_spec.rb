# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# Regression for tina4-nodejs#232 (same fault in Ruby): `generate <what>
# reports/sales` died with an Errno::ENOENT backtrace because parent folders
# were never created, and a route was left half-scaffolded.
#
# Contract (identical in all four frameworks):
#  - `generate route` takes a nested name (it is a URL path): the folders it
#    needs are created and the co-emitted spec is written (flattened name).
#  - Every other generator whose name becomes an identifier refuses a nested
#    name BEFORE writing anything: clear message, non-zero exit.
#  - A name with an empty, `.` or `..` segment, or a backslash/colon, is refused.
#  - A generate that fails part-way rolls back: the tree is exactly as before.
#  - --dry-run reports a target that cannot be written instead of promising it.
#
# Real subprocesses through the real exe entry point against real temp
# projects; the emitted nested route spec is run with real rspec. No mocks.
require "spec_helper"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "json"
require "open3"
require "tina4/cli"

RSpec.describe "CLI generate: nested names, rollback, entry point" do
  NESTED_EXE = File.join(REPO_ROOT, "exe", "tina4ruby")
  NESTED_GEMFILE = File.join(REPO_ROOT, "Gemfile")

  around(:each) do |example|
    Dir.mktmpdir("tina4_nested") do |dir|
      @project = dir
      example.run
    end
  end

  # [exit status, combined output, stdout only]
  def cli(*args, exe: NESTED_EXE)
    out, err, st = Open3.capture3(RbConfig.ruby, exe, *args, chdir: @project)
    [st.exitstatus, out + err, out]
  end

  # Every file AND folder under the project, relative and sorted: the whole tree.
  def tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @project).reject { |p| %w[. ..].include?(File.basename(p)) }.sort
  end

  def write_spec_helper
    FileUtils.mkdir_p(File.join(@project, "spec"))
    File.write(File.join(@project, "spec", "spec_helper.rb"), <<~RUBY)
      $LOAD_PATH.unshift #{REPO_LIB.inspect}
      require "tina4"
      require "stringio"
      RSpec.configure do |c|
        c.after(:each) do
          Tina4::Router.clear! if defined?(Tina4::Router)
          Tina4.instance_variable_set(:@database, nil)
          Tina4.instance_variable_set(:@databases, {})
        end
      end
    RUBY
  end

  def run_emitted_spec(spec_rel)
    write_spec_helper
    out = nil
    status = nil
    run = lambda do
      out = IO.popen({ "BUNDLE_GEMFILE" => NESTED_GEMFILE }, ["bundle", "exec", "rspec", "-Ispec", spec_rel],
                     chdir: @project, err: [:child, :out], &:read)
      status = $?.exitstatus
    end
    defined?(Bundler) ? Bundler.with_unbundled_env(&run) : run.call
    [status, out]
  end

  describe "a nested route" do
    it "writes the route under its folders and a flattened spec that passes" do
      status, out = cli("generate", "route", "reports/sales")
      expect(status).to eq(0), out
      expect(File).to exist(File.join(@project, "src/routes/reports/sales.rb"))
      expect(File).to exist(File.join(@project, "spec/reports_sales_spec.rb"))
      st, spec_out = run_emitted_spec("spec/reports_sales_spec.rb")
      expect(st).to eq(0), spec_out
    end

    it "bound to a model, requires the model from the right depth and its gate spec passes" do
      expect(cli("generate", "model", "Sale").first).to eq(0)
      status, out = cli("generate", "route", "reports/sales", "--model", "Sale")
      expect(status).to eq(0), out
      route = File.read(File.join(@project, "src/routes/reports/sales.rb"))
      expect(route).to include('require_relative "../../orm/sale"')
      st, spec_out = run_emitted_spec("spec/reports_sales_spec.rb")
      expect(st).to eq(0), spec_out
    end

    it "is discovered by the real route loader" do
      cli("generate", "route", "reports/sales")
      Tina4::Router.clear!
      Tina4::Router.load_routes(File.join(@project, "src/routes"))
      paths = Tina4::Router.routes.map { |r| [r.method, r.path] }
      expect(paths).to include(["GET", "/api/reports/sales"])
    ensure
      Tina4::Router.clear!
    end

    it "leaves a flat route unchanged" do
      status, out = cli("generate", "route", "sales")
      expect(status).to eq(0), out
      expect(File).to exist(File.join(@project, "src/routes/sales.rb"))
      expect(File).to exist(File.join(@project, "spec/sales_spec.rb"))
    end
  end

  describe "generators whose name is an identifier" do
    {
      "model" => "reports/Sale", "crud" => "reports/Sale", "migration" => "reports/add_sale",
      "middleware" => "reports/Sale", "test" => "reports/sales", "form" => "reports/Sale",
      "view" => "reports/Sale", "service" => "reports/Sale", "validator" => "reports/Sale",
      "seeder" => "reports/Sale"
    }.each do |what, name|
      it "#{what} #{name}: refused, non-zero, nothing written" do
        before = tree
        status, out = cli("generate", what, name)
        expect(status).not_to eq(0)
        expect(out).to match(/nested names .* are not supported/)
        expect(out).to include("Nothing was written")
        expect(tree).to eq(before)
      end
    end
  end

  describe "unsafe route names" do
    ["../escape", "a/../b", "a//b", "a/", "a\\b", "C:/x"].each do |bad|
      it "refuses #{bad.inspect} and writes nothing" do
        before = tree
        status, out = cli("generate", "route", bad)
        expect(status).not_to eq(0), out
        expect(tree).to eq(before)
      end
    end
  end

  describe "the slug-flattening generators" do
    [
      ["queue", "reports/sale", "src/services/reports_sale_consumer.rb"],
      ["websocket", "reports/sales", "src/routes/ws_reports_sales.rb"],
      ["listener", "reports/sale", "src/listeners/reports_sale.rb"]
    ].each do |what, name, file|
      it "#{what} #{name} still works as a flat slug" do
        status, out = cli("generate", what, name)
        expect(status).to eq(0), out
        expect(File).to exist(File.join(@project, file))
      end
    end
  end

  describe "rollback" do
    before { File.write(File.join(@project, "spec"), "a file where the spec folder should go") }

    it "removes everything a failed route generate wrote" do
      before = tree
      status, out = cli("generate", "route", "reports/sales")
      expect(status).not_to eq(0)
      expect(out).to include("Nothing was written")
      expect(out).not_to include("lib/tina4/cli.rb") # a clean message, not a backtrace
      expect(tree).to eq(before)
      expect(File).not_to exist(File.join(@project, "src"))
    end

    it "reports the unwritable target under --dry-run and writes nothing" do
      before = tree
      status, out = cli("generate", "route", "reports/sales", "--dry-run", "--json")
      expect(status).not_to eq(0), out
      expect(tree).to eq(before)
    end
  end

  # The pre-flight check refuses most unwritable targets before a byte is
  # written, so the rollback itself is driven directly: a generator that fails
  # AFTER writing (a disk error, a bug) must leave the tree as it found it.
  describe "transactional_generate (real filesystem, real CLI object)" do
    let(:cli_obj) { Tina4::CLI.new }

    it "rolls back every file and created folder, keeping what already existed" do
      FileUtils.mkdir_p(File.join(@project, "keep"))
      File.write(File.join(@project, "keep", "mine.txt"), "mine")
      before = tree
      Dir.chdir(@project) do
        expect do
          expect do
            cli_obj.send(:transactional_generate, "route") do
              cli_obj.send(:gen_write, "src/a/b/one.rb", "1")
              cli_obj.send(:gen_write, "keep/two.rb", "2")
              raise "disk went away"
            end
          end.to output(/Generate route failed: disk went away.*Nothing was written/m).to_stderr
        end.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
      end
      expect(tree).to eq(before)
      expect(File.read(File.join(@project, "keep", "mine.txt"))).to eq("mine")
    end

    it "keeps everything when the block succeeds" do
      Dir.chdir(@project) do
        cli_obj.send(:transactional_generate, "route") { cli_obj.send(:gen_write, "src/a/one.rb", "1") }
      end
      expect(File.read(File.join(@project, "src/a/one.rb"))).to eq("1")
    end

    it "refuses to write outside the project, and writes nothing" do
      before = tree
      Dir.chdir(@project) do
        expect do
          expect { cli_obj.send(:transactional_generate, "route") { cli_obj.send(:gen_write, "../outside.rb", "x") } }
            .to output(/outside the project/).to_stderr
        end.to raise_error(SystemExit)
      end
      expect(File).not_to exist(File.join(File.dirname(@project), "outside.rb"))
      expect(tree).to eq(before)
    end
  end

  describe "--dry-run on a good nested route" do
    it "lists the flattened spec path and writes nothing" do
      before = tree
      status, out, stdout = cli("generate", "route", "reports/sales", "--dry-run", "--json")
      expect(status).to eq(0), out
      env = JSON.parse(stdout)
      body = env["resolution"] || env
      expect(body["test_paths"]).to include("spec/reports_sales_spec.rb")
      expect(tree).to eq(before)
    end
  end

  describe "entry point reached through a link" do
    # Windows cannot make file symlinks without Developer Mode, but a directory
    # junction needs no privilege and resolves the same way; POSIX gets a file
    # symlink shaped like a gem binstub.
    it "runs `help` when exe/tina4ruby is started through a link" do
      link = File.join(@project, "linked")
      target = nil
      if Gem.win_platform?
        ok = system("cmd", "/c", "mklink", "/J", link.tr("/", "\\"), REPO_ROOT.tr("/", "\\"), out: File::NULL)
        expect(ok).to be(true)
        target = File.join(link, "exe", "tina4ruby")
      else
        File.symlink(NESTED_EXE, link)
        target = link
      end
      begin
        status, out = cli("help", exe: target)
        expect(status).to eq(0), out
        expect(out).to include("Usage: tina4ruby")
      ensure
        Gem.win_platform? ? Dir.rmdir(link) : File.delete(link)
      end
    end
  end
end
