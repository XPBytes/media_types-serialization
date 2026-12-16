source "https://rubygems.org"

# Specify your gem's dependencies in media_types-serialization.gemspec
gemspec

# The Debian packages run on the Rails of their suite: 6.1 on bookworm, 7.2 on trixie and sid.
# CI tests both. To test against 7.2 locally, set RAILS_VERSION=7.2 for bundle install and bundle exec.
gem 'rails', "~> #{ENV.fetch('RAILS_VERSION', '6.1')}.0"
