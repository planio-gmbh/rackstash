require 'test_helper'
require 'rackstash'

describe Rackstash do
  let(:log_output){ StringIO.new }
  let(:base_logger){ Logger.new(log_output) }
  def json
    JSON.parse(log_output.string.lines.to_a.last)
  end

  subject do
    Rackstash::BufferedLogger.new(base_logger)
  end

  describe "fields" do
    after do
      Rackstash.fields = HashWithIndifferentAccess.new
    end

    it "can be defined as a Hash" do
      Rackstash.fields = {:foo => :bar}
      Rackstash.fields.must_be_instance_of HashWithIndifferentAccess

      subject.info("foo")
      json["@fields"]["foo"].must_equal "bar"
    end

    it "can be defined as a proc" do
      Rackstash.fields = proc do
        {:foo => :baz}
      end

      subject.info("foo")
      json["@fields"]["foo"].must_equal "baz"
    end

    it "can be defined as a lambda" do
      Rackstash.fields = lambda do
        {:foo => :baz}
      end

      subject.info("foo")
      json["@fields"]["foo"].must_equal "baz"
    end
  end

  describe "request_fields" do
    after do
      Rackstash.request_fields = HashWithIndifferentAccess.new
    end

    let(:controller) do
      controller = Class.new(Object){attr_accessor :status}.new
      controller.status = "running"
      controller
    end

    it "won't be included in unbuffered mode" do
      Rackstash.request_fields = {:foo => :bar}

      subject.info("foo")
      json["@fields"].keys.wont_include "foo"
    end

    it "can be defined as a hash" do
      Rackstash.request_fields = {:foo => :bar}

      Rackstash.request_fields(controller).must_be_instance_of HashWithIndifferentAccess
      Rackstash.request_fields(controller).must_equal({"foo" => :bar})

      # TODO: fake a real request and ensure that the field gets set in the log output
    end

    it "can be defined as a proc" do
      Rackstash.request_fields = proc do |controller|
        {
          :foo => :bar,
          :status => @status,
          :instance_status => controller.status
        }
      end

      Rackstash.request_fields(controller).must_be_instance_of HashWithIndifferentAccess
      Rackstash.request_fields(controller).must_equal({"foo" => :bar, "status" => "running", "instance_status" => "running"})

      # TODO: fake a real request and ensure that the field gets set in the log output
    end

    it "can be defined as a lambda" do
      Rackstash.request_fields = lambda do |controller|
        {
          :foo => :bar,
          :status => @status,
          :instance_status => controller.status
        }
      end

      Rackstash.request_fields(controller).must_be_instance_of HashWithIndifferentAccess
      Rackstash.request_fields(controller).must_equal({"foo" => :bar, "status" => "running", "instance_status" => "running"})

      # TODO: fake a real request and ensure that the field gets set in the log output
    end

    it "contain only the error if the proc raises one" do
      Rackstash.request_fields = proc do |controller|
        raise ArgumentError, "Something is wrong"
      end

      Rackstash.request_fields(controller).must_be_instance_of HashWithIndifferentAccess
      Rackstash.request_fields(controller).must_equal({"request_fields_error" => "ArgumentError: Something is wrong"})
    end
  end
end
