# frozen_string_literal: true
source "https://rubygems.org"
gemspec name: "tina4ruby"

# Optional service-client gems for the live cross-engine / cross-service test
# suite (#262). tiny_tds compiles against FreeTDS (or ships it precompiled);
# redis is the RESP client the Valkey/Redis SESSION handler hard-requires
# (`require "redis"`). They live in an OPTIONAL group so a plain `bundle install`
# on a machine without those libs stays green and the SQLite/PostgreSQL suite
# still runs. Opt in where the libs exist: CI sets BUNDLE_WITH=databases:mysql
# (and apt-installs the native libs); local dev runs
# `bundle config set --local with "databases:mysql"`. The specs gate on the
# client being loadable AND the service reachable — they exercise the REAL
# engine/service when enabled; under TINA4_REQUIRE_SERVICES a missing client
# for a promised engine FAILS the run.
group :databases, optional: true do
  gem "tiny_tds", "~> 3.4"
  gem "redis", "~> 5.0"
end

# mysql2 in its OWN optional group, SEPARATE from :databases like :firebird and
# :odbc: its C extension links against libmysqlclient / MariaDB Connector/C,
# which Windows (RubyInstaller) does not ship, so in :databases it made the
# whole group - tiny_tds and redis with it - impossible to install there.
group :mysql, optional: true do
  gem "mysql2", "~> 0.5"
end

# rdkafka (librdkafka binding) for the live Kafka queue backend specs. A
# DEFAULT group (installed by a plain `bundle install`, so Linux/macOS dev and
# CI exercise the real Kafka cycle) but a SKIPPABLE one: rdkafka compiles
# librdkafka from source with mklove, which does not run under RubyInstaller's
# MSYS2 on Windows, so `bundle install` failed outright there and nothing ran.
# On such a machine: `bundle config set --local without kafka` (or
# BUNDLE_WITHOUT=kafka), or point RDKAFKA_EXT_PATH at a prebuilt librdkafka
# (see plan/windows-test-suite.md). The Kafka specs never vanish when the gem
# is absent: under TINA4_REQUIRE_SERVICES=1 their [needs:kafka] skip FAILS the
# run, because kafka is an always-provisioned service. The framework itself
# requires rdkafka lazily, only for TINA4_QUEUE_BACKEND=kafka (ADR-0067).
group :kafka do
  gem "rdkafka", "~> 0.20"
end

# The Ultipa graph driver (tina4-ultipa, needs the native grpc gem) for the live
# graph-database specs. OPTIONAL like :databases: a plain `bundle install` skips
# it, and the framework loads it lazily only for ultipa:// connections
# (ADR-0059, ADR-0067). Opt in by appending it to your groups:
#   bundle config set --local with "databases:graph"
group :graph, optional: true do
  gem "tina4-ultipa", "~> 0.2"
end

# Competitor template engines for the Frond throughput comparison
# (benchmarks/bench_templates.rb). Erubi is the ERB implementation Rails uses, so
# it is the engine Frond is actually measured against; plain ERB needs nothing
# because it is stdlib. OPTIONAL on purpose: a benchmark dependency must never be
# something a plain `bundle install` or the gemspec drags in -- the framework core
# stays zero-dependency.
#
# Opt in by APPENDING to the groups you already have, colon-separated -- do not pass
# `benchmarks` alone, because `bundle config set --local with` REPLACES the value and
# would silently drop :databases (which is how the mysql2/tiny_tds/redis specs go quiet):
#   bundle config set --local with "databases:benchmarks"
# BUNDLE_WITH in the environment does NOT help here: a local .bundle/config `with`
# setting outranks it, so an existing local value must be replaced, not overridden.
group :benchmarks, optional: true do
  gem "erubi", "~> 1.13"
end

# The `fb` gem (native Firebird driver) lives in its OWN optional group, kept
# SEPARATE from :databases on purpose: the main `test` job installs :databases
# but does NOT apt-install libfbclient/firebird-dev, so folding fb into
# :databases would break that job's `bundle install` when fb's C extension tries
# to link. The dedicated live-Firebird CI job (see .github/workflows/test.yml)
# apt-installs firebird-dev and sets BUNDLE_WITH=firebird, so fb compiles and the
# firebird specs run against a REAL Firebird 5.0.2. Everywhere else this group is
# absent and the firebird specs skip cleanly.
group :firebird, optional: true do
  gem "fb", "~> 0.10.0"
end

# The `ruby-odbc` gem (native ODBC driver) lives in its OWN optional group, kept
# SEPARATE like :firebird: its C extension links against unixODBC (libodbc), which
# the main `test` job does NOT apt-install, so folding it into :databases would
# break that job's `bundle install`. A machine with unixODBC + a driver opts in
# (`bundle config set --local with odbc`; the lab sets BUNDLE_WITH=odbc), and the
# ODBC-provider spec runs against a REAL ODBC source. Everywhere else this group
# is absent and the spec skips cleanly.
group :odbc, optional: true do
  gem "ruby-odbc", "~> 0.9"
end

# The `nats-pure` client (pure Ruby, no native extension) for the live WebSocket
# NATS-backplane specs. OPTIONAL like the rest: a plain `bundle install` skips it
# and the framework loads it lazily only when TINA4_WS_BACKPLANE=nats
# (ADR-0067). Opt in where a NATS server is reachable — the lab exports
# TINA4_TEST_NATS_URL and sets `bundle config set --local with nats`; everywhere
# else the group is absent and the NATS-backplane specs skip cleanly.
group :nats, optional: true do
  gem "nats-pure", "~> 2.4"
end
