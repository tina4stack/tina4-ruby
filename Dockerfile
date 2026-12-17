# docker.io/tina4stack/tina4-ruby
#
# Base image for Tina4 Ruby apps: the Ruby runtime plus the framework and its
# gems already installed, so a developer injects only their own src/.
#
# Usage. THREE STEPS, in this order: inherit, get the tool you need, then modify.
# That shape is the same for all four Tina4 base images.
#
#   FROM docker.io/tina4stack/tina4-ruby:3.13.93
#   COPY src/ /app/src/
#
# NOTHING TO COPY IN HERE. Unlike the Python and PHP images, this one already
# carries its package manager: gem 3.5.22 and bundler 2.5.22 are on PATH, so
# adding a driver is one line with no COPY step:
#
#   RUN gem install pg --no-document
#
# Verified: builds and `require "pg"` loads, 119 MB derived. That works even
# though the runtime stage drops build-base, which is worth knowing because the
# obvious assumption is that it would not.
#
# For comparison, the other three: Node also has its manager built in (npm), so
# `RUN npm install pg` just works. Python and PHP do NOT, and their headers
# document the one-line `COPY --from=` that brings uv or composer in.
#
# The default database is SQLite, so a plain FROM plus your code needs no gem at
# all.
#
# Pinning: prefer an exact version tag. `latest` and `v3` also exist and move.
#
# === Build Stage ===
FROM ruby:4.0.10-alpine3.23 AS builder

# Install build dependencies
RUN apk add --no-cache \
    build-base \
    libffi-dev \
    gcompat

WORKDIR /app

# The WHOLE tree, before bundle install. This deliberately gives up the usual
# copy-the-Gemfile-first layer caching, because this repo IS the gem and the
# Gemfile's line 3 is `gemspec name: "tina4ruby"`. That makes bundler resolve
# this directory as a local path gem, and a path gem must be complete when it is
# resolved. Both partial copies fail, in different ways:
#
#   Gemfile + lock only  -> "[!] There was an error parsing `Gemfile`: There are
#                            no gemspecs at /app. Bundler cannot continue."
#   + *.gemspec + version.rb -> installs, but the gemspec's
#                            spec.files = Dir.glob("{lib,exe}/**/*") is evaluated
#                            AT THAT MOMENT, so exe/ is empty, no executable is
#                            registered, and the container dies on boot with
#                            "bundler: command not found: tina4ruby".
#
# The second one is the dangerous shape: the image BUILDS CLEANLY and only fails
# when you run it. Copy everything, then install.
COPY . .

# Install gems
RUN bundle config set --local without 'development test' && \
    bundle install --jobs 4 --retry 3

# === Runtime Stage ===
FROM ruby:4.0.10-alpine3.23

# Runtime packages only
RUN apk add --no-cache libffi gcompat

WORKDIR /app

# Copy installed gems
COPY --from=builder /usr/local/bundle /usr/local/bundle

# Copy application code
COPY --from=builder /app /app

EXPOSE 7147

# Swagger defaults. These MUST carry the TINA4_ prefix.
#
# They were previously set un-prefixed (SWAGGER_TITLE, SWAGGER_VERSION,
# SWAGGER_DESCRIPTION), which are the v2/v3.11-era LEGACY names. lib/tina4/env.rb
# maps them to their TINA4_ forms and Tina4.check_legacy_env_vars! REFUSES to boot
# when it finds any of them. So this image shipped the exact misconfiguration the
# framework rejects, and every container exited 2 during startup, before serving
# a single request. Nothing caught it because no CI ever ran the image.
ENV TINA4_SWAGGER_TITLE="Tina4 API"
ENV TINA4_SWAGGER_VERSION="0.1.0"
ENV TINA4_SWAGGER_DESCRIPTION="Auto-generated API documentation"

# Required. Tina4::WebServer#start refuses to run unless it was launched by the
# tina4 CLI (--managed) or this is set -- it prints "Tina4 must be started with
# the tina4 CLI" and exits 1. A container has no CLI supervising it, so without
# this the image cannot boot. Python and PHP already set it; Ruby did not.
ENV TINA4_OVERRIDE_CLIENT=true
ENV TINA4_DEBUG=false

# Liveness for Docker and Swarm (ADR-0046): GET /health with the Ruby already in
# the image (no curl or wget here), exit 0 only on a 2xx. The client gives up
# after 1s to connect and 1.5s to answer, inside Docker's 3s timeout. /health is
# the permanent alias, so a TINA4_HEALTH_PATH change never breaks this probe.
# Kubernetes ignores HEALTHCHECK and uses its own probes: /health for
# liveness, /ready for readiness.
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 CMD ["ruby", "-rnet/http", "-e", "begin; r = Net::HTTP.start('127.0.0.1', 7147, open_timeout: 1, read_timeout: 1.5) { |h| h.get('/health') }; exit(r.is_a?(Net::HTTPSuccess) ? 0 : 1); rescue StandardError; exit 1; end"]

# --production is production mode. The image bundles no Puma, so it serves from
# Tina4's built-in server; an app that adds `gem "puma"` gets Puma (ADR-0067).
CMD ["bundle", "exec", "tina4ruby", "start", "-p", "7147", "-h", "0.0.0.0", "--production"]
