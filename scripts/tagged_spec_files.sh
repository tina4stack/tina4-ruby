#!/usr/bin/env bash
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# Print the spec files holding at least one example with a tag:
#   bash scripts/tagged_spec_files.sh firebird
#
# A CI job that runs ONE tag on a runner without the other services cannot load
# all of spec/: under TINA4_REQUIRE_SERVICES a file whose top level checks for a
# missing service raises while loading, even though none of its examples are
# selected. So the job lists the files that hold its examples (a dry run with
# the gate off, which runs nothing), then runs only those with the gate on.
# Fails when nothing matches, so a tag that silently vanished cannot pass as an
# empty, green run.
set -u
tag="$1"
report=$(mktemp)
env -u TINA4_REQUIRE_SERVICES bundle exec rspec --tag "$tag" --dry-run \
  --format json --out "$report" >/dev/null 2>&1 || true
ruby -rjson -e '
  files = begin
    JSON.parse(File.read(ARGV[0]))["examples"].map { |e| e["file_path"] }.uniq.sort
  rescue JSON::ParserError, Errno::ENOENT
    []
  end
  abort("::error::no example carries the :#{ARGV[1]} tag") if files.empty?
  puts files.join(" ")
' "$report" "$tag"
