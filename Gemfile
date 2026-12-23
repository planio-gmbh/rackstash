source 'https://rubygems.org'

if ENV['RAILS_VERSION']
  gem "rails", "~> #{ENV['RAILS_VERSION']}"

  if RUBY_VERSION < '2'
    gem "rack-cache", '< 1.3'
    # gem "json", "< 2"
  end
elsif ENV['RACK_VERSION']
  gem "rack", "~> #{ENV['RACK_VERSION']}"
end

if RUBY_VERSION < "2"
  gem "mime-types", "< 2.0.0"
  gem "json", "< 2"

  gem "rake", "~> 10.5.0"

  if RUBY_VERSION < '1.9.3'
    gem "i18n", "~> 0.6.11"
    gem "activesupport", "< 4"
    # minitest 5.12 uses regexp lookbehinds, which Ruby 1.8 can't parse
    gem "minitest", "< 5.12"
  else
    gem "i18n", "~> 0.7"
    gem "activesupport", "< 5"
    # rails-html-sanitizer 1.5 uses keyword arguments, which came with Ruby 2.0
    gem "rails-html-sanitizer", "< 1.5", :require => false
  end
elsif RUBY_VERSION < "2.2.2"
  gem "activesupport", "< 5"
end

if RUBY_VERSION >= "1.9.3" && RUBY_VERSION < "2.5"
  # loofah 2.21 uses Nokogiri::HTML4, which no nokogiri for these Rubies has
  gem "loofah", "< 2.21", :require => false
end

# Specify your gem's dependencies in rackstash.gemspec
gemspec
