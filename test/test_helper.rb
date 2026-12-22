ENV["RAILS_ENV"] = "test"

require 'bundler/setup'
# Rails < 7.1 uses Logger without requiring it
require 'logger'
Bundler.require :default

require 'minitest/autorun'
