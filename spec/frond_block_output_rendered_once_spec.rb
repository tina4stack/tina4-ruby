# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Block output in an {% extends %} template is rendered exactly once.
#
# render_with_blocks used to splice each block's RENDERED output back into the
# parent template's source and then tokenize and render the whole string a
# second time (nested blocks a third time). Any context value printed inside a
# {% block %} was therefore evaluated as template code: a display name of
# {{7*7}} came out as 49 (server-side template injection). HTML autoescape does
# not touch braces, so it never stopped it.
#
# Every case renders the same value through an inheritance shape and checks it
# comes out literally, exactly as it does from a template with no extends.
# Real engine, real template files, no mocks. Parity with the Python master's
# tests/test_frond_block_output_rendered_once.py.

require_relative "spec_helper"
require_relative "../lib/tina4/frond"
require "tmpdir"
require "fileutils"

RSpec.describe "Tina4::Frond block output is rendered once" do
  payload = "{{7*7}}"

  let(:dir) { Dir.mktmpdir }
  let(:engine) { Tina4::Frond.new(template_dir: dir) }

  before(:each) do
    Tina4::Frond.clear_registry
    File.write(File.join(dir, "base.twig"), "<p>{% block content %}{% endblock %}</p>")
    File.write(File.join(dir, "base_default.twig"), "<p>{% block content %}D{{ name }}{% endblock %}</p>")
    File.write(File.join(dir, "base_nested.twig"),
               "<b>{% block outer %}[{% block inner %}{% endblock %}]{% endblock %}</b>")
    File.write(File.join(dir, "mid.twig"),
               '{% extends "base.twig" %}{% block content %}M{% block sub %}{% endblock %}{% endblock %}')
    File.write(File.join(dir, "inc.twig"), "I{{ name }}")
  end

  after(:each) do
    Tina4::Frond.clear_registry
    FileUtils.remove_entry(dir)
  end

  def child(body, parent = "base.twig")
    File.write(File.join(dir, "child.twig"), %({% extends "#{parent}" %}) + body)
    engine.render("child.twig", { "name" => "{{7*7}}", "inner_ref" => "{{ name }}", "secret" => "LEAKED" })
  end

  it "prints a value literally in a plain template (the baseline)" do
    expect(engine.render_string("Hi {{ name }}", { "name" => payload })).to eq("Hi {{7*7}}")
  end

  [
    ["{% block content %}Hi {{ name }}{% endblock %}", "<p>Hi {{7*7}}</p>"],
    ["{% block content %}{{ name|raw }}{% endblock %}", "<p>{{7*7}}</p>"],
    ["{% block content %}{% autoescape false %}{{ name }}{% endautoescape %}{% endblock %}", "<p>{{7*7}}</p>"],
    ["{% block content %}{% set v = name %}{{ v }}{% endblock %}", "<p>{{7*7}}</p>"],
    ["{% block content %}{% for x in [name] %}{% if x %}{{ x }}{% endif %}{% endfor %}{% endblock %}",
     "<p>{{7*7}}</p>"],
    ['{% block content %}{% include "inc.twig" %}{% endblock %}', "<p>I{{7*7}}</p>"],
  ].each do |body, expected|
    it "does not evaluate block output again: #{body}" do
      expect(child(body)).to eq(expected)
    end
  end

  it "keeps a raw block inside a block raw" do
    expect(child("{% block content %}{% raw %}{{ secret }}{% endraw %}{% endblock %}"))
      .to eq("<p>{{ secret }}</p>")
  end

  %w[parent super].each do |fn|
    it "renders #{fn}() output once" do
      expect(child("{% block content %}C{{ #{fn}() }}{% endblock %}", "base_default.twig"))
        .to eq("<p>CD{{7*7}}</p>")
    end
  end

  it "renders an un-overridden parent default block once" do
    expect(child("", "base_default.twig")).to eq("<p>D{{7*7}}</p>")
  end

  it "renders a nested inner block once, not three times" do
    # inner_ref is "{{ name }}": a second render turns it into {{7*7}}, a third into 49.
    expect(child("{% block inner %}{{ inner_ref }}{% endblock %}", "base_nested.twig"))
      .to eq("<b>[{{ name }}]</b>")
  end

  it "renders a nested outer override once" do
    expect(child("{% block outer %}{{ name }}{% endblock %}", "base_nested.twig")).to eq("<b>{{7*7}}</b>")
  end

  it "renders three-level inheritance once" do
    expect(child("{% block sub %}{{ name }}{% endblock %}", "mid.twig")).to eq("<p>M{{7*7}}</p>")
  end

  it "renders render_string with extends once" do
    out = engine.render_string('{% extends "base.twig" %}{% block content %}{{ name }}{% endblock %}',
                               { "name" => payload })
    expect(out).to eq("<p>{{7*7}}</p>")
  end

  it "does not let a value reach context objects" do
    File.write(File.join(dir, "probe.twig"), '{% extends "base.twig" %}{% block content %}{{ probe }}{% endblock %}')
    out = engine.render("probe.twig", { "probe" => "{{ secret_obj.token }}", "secret_obj" => { "token" => "LEAKED" } })
    expect(out).not_to include("LEAKED")
    expect(out).to eq("<p>{{ secret_obj.token }}</p>")
  end

  it "keeps inheritance features working (lock-in)" do
    File.write(File.join(dir, "layout.twig"),
               "<title>{{ title }}</title>{% if show %}{% block nav %}N{% endblock %}{% endif %}" \
               "{% block body %}B{% block inner %}i{% endblock %}{% endblock %}" \
               "{%- block tail %} T {% endblock -%}|")
    File.write(File.join(dir, "page.twig"),
               '{% extends "layout.twig" %}{% block nav %}{{ parent() }}+{{ who }}{% endblock %}' \
               "{% block inner %}<{{ who|upper }}>{% endblock %}")
    out = engine.render("page.twig", { "title" => "Home", "show" => true, "who" => "ann" })
    expect(out).to eq("<title>Home</title>N+annB<ANN> T |")
  end

  [
    '<main>{% live "feed" poll 5 %}{% block inner %}{% endblock %}{% endlive %}</main>',
    "<main>{% live\t\"feed\" poll 5 %}{% block inner %}{% endblock %}{% endlive %}</main>",
    "<main>{%- live\n\"feed\" poll 5 -%}{% block inner %}{% endblock %}{% endlive %}</main>",
    '<main>{% block c %}{% live "feed" poll 5 %}[{% block inner %}{% endblock %}]{% endlive %}{% endblock %}</main>',
    '{% live "feed" poll 5 %}{{% block inner %}{% endblock %}{% endlive %}',
    '{% live "feed" poll 5 %}{{ {% block inner %}{% endblock %}{% endlive %}',
    '{% live "feed" poll 5 %}[{% block inner %}{% endblock %}]',
  ].each do |base|
    it "never leaks from a block inside a live region: #{base.inspect}" do
      # {% live %} re-renders its region's SOURCE on every refresh, so the block
      # goes in as its own source: the value prints as text on the first paint
      # and on the refresh, which uses the fresh data.
      File.write(File.join(dir, "live_base.twig"), base)
      File.write(File.join(dir, "live_child.twig"),
                 '{% extends "live_base.twig" %}{% block inner %}Hi {{ name }} }}{{ n }}{% endblock %}')
      data = { "name" => "{{ secret }}", "secret" => "LEAKED" }
      expect(engine.render("live_child.twig", data.merge("n" => 1))).to include("Hi {{ secret }} }}1")
      expect(Tina4::Frond.render_live("feed", data.merge("n" => 2))).to include("Hi {{ secret }} }}2")
    end
  end

  it "fails loud on parent() in an expression inside a live region" do
    File.write(File.join(dir, "live_base.twig"), '{% live "feed" poll 5 %}{% block c %}D{% endblock %}{% endlive %}')
    File.write(File.join(dir, "live_child.twig"),
               '{% extends "live_base.twig" %}{% block c %}{{ parent()|upper }}{% endblock %}')
    expect { engine.render("live_child.twig", {}) }.to raise_error(Tina4::FrondSyntaxError, /parent/)
  end

  it "renders a block after a live region closed by its first endlive" do
    # The live region ends at the FIRST {% endlive %}, as handle_live reads it;
    # a block after that is outside the region and renders.
    File.write(File.join(dir, "live_base4.twig"),
               "{% if false %}{% live 'a' poll 5 %}{% live 'b' poll 5 %}{% endlive %}{% endif %}" \
               "{% block c %}{% endblock %}")
    File.write(File.join(dir, "live_child4.twig"),
               '{% extends "live_base4.twig" %}{% block c %}Hi {{ name }}{% endblock %}')
    expect(engine.render("live_child4.twig", { "name" => payload })).to eq("Hi {{7*7}}")
  end

  it "keeps live regions outside blocks and inside a block working (lock-in)" do
    File.write(File.join(dir, "live_base3.twig"),
               '{% live "top" poll 5 %}T{{ n }}{% endlive %}|{% block c %}{% endblock %}')
    File.write(File.join(dir, "live_child3.twig"),
               '{% extends "live_base3.twig" %}' \
               '{% block c %}{% live "inner" poll 5 %}I{{ n }}{% endlive %}{{ name }}{% endblock %}')
    out = engine.render("live_child3.twig", { "n" => 1, "name" => payload })
    expect(out).to include(">T1</div>|")
    expect(out).to include(">I1</div>{{7*7}}")
    expect(Tina4::Frond.render_live("top", { "n" => 2 })).to eq("T2")
    expect(Tina4::Frond.render_live("inner", { "n" => 3 })).to eq("I3")
  end

  [
    '<title>{{ "{% block title %}Def{% endblock %}"|upper }}</title>',
    '{% set t = "<{% block title %}{% endblock %}>" %}T={{ t }}',
  ].each do |base|
    it "fails loud on a block tag inside a tag: #{base}" do
      File.write(File.join(dir, "tag_base.twig"), base)
      expect { child("{% block title %}{{ name }}{% endblock %}", "tag_base.twig") }
        .to raise_error(Tina4::FrondSyntaxError)
    end
  end

  it "leaves placeholder-shaped text in the parent alone" do
    File.write(File.join(dir, "nul_base.twig"), "A\x00FROND_BLOCK_abcd_1\x00B{% block content %}{% endblock %}")
    expect(child("{% block content %}{{ name }}{% endblock %}", "nul_base.twig"))
      .to eq("A\x00FROND_BLOCK_abcd_1\x00B{{7*7}}")
  end

  [
    ["A {% block b %} X {% endblock %} {{- name }}|", "", "A  Xbob|"],
    ["{{ name -}} {% block b %} X {% endblock %}|", "", "bobX |"],
    ["{{ name -}} {% block b %}   {% endblock %} {{- name }}", "", "bobbob"],
    ["A {% block b %}{% endblock %} {{- name }}", "{% block b %} {{ name }} {% endblock %}", "A  bobbob"],
    ["{% if 1 %}a {% endif %}{% block b %}{% endblock %}{%- if 1 %} b{% endif %}", "", "a b"],
    ["{% for x in [1] %}a {% endfor %}{% block b %}{% endblock %}{%- for x in [1] %}b{% endfor %}", "", "ab"],
    ["x {% block b %}{% endblock %} {{- name }}", "", "xbob"],
    ["{{ name -}} {% block b %}{% endblock %} y", "", "boby"],
    # an empty {% raw %} is an (empty) text token of its own; {{- trims it, not
    # the value before it -- in the root and inside a block alike
    ["[{{ a }}{% raw %}{% endraw %}{{- name }}]{% block b %}{% endblock %}",
     "{% block b %}<{{ a }}{% raw %}{% endraw %}{{- name }}>{% endblock %}", "[x  bob]<x  bob>"],
  ].each do |base, kids, expected|
    it "trims whitespace around block output as before: #{base}" do
      File.write(File.join(dir, "ws_base.twig"), base)
      File.write(File.join(dir, "ws_child.twig"), '{% extends "ws_base.twig" %}' + kids)
      expect(engine.render("ws_child.twig", { "name" => "bob", "a" => "x  " })).to eq(expected)
    end
  end
end
