require 'test_helper'
require 'rackstash'

if defined?(Rack::Request)
  describe Rackstash::LogMiddleware do
    let(:log_output){ StringIO.new }
    let(:json){ JSON.parse(log_output.string.lines.to_a.last) }

    before do
      @original_logger = Rackstash.logger
      Rackstash.logger = Rackstash::BufferedLogger.new(Logger.new(log_output))
    end

    after do
      Rackstash.logger = @original_logger
    end

    def request(path, env={})
      app = lambda do |_env|
        Rackstash.logger.info("Hello")
        [200, {}, []]
      end
      Rackstash::LogMiddleware.new(app).call(Rack::MockRequest.env_for(path, env))
    end

    it "logs the request" do
      request("https://example.com/home?foo=bar")

      json["@fields"]["method"].must_equal "GET"
      json["@fields"]["scheme"].must_equal "https"
      json["@fields"]["path"].must_equal "/home?foo=bar"
      json["@fields"]["status"].must_equal 200
    end

    it "logs request methods unknown to Rails" do
      request("/home", :method => "FOO")

      json["@fields"]["method"].must_equal "FOO"
      json["@fields"]["path"].must_equal "/home"
      json["@fields"]["status"].must_equal 200
    end

    if Rackstash.framework == "rails3"
      # Rails passes config.filter_parameters in this variable
      it "hides the values of filtered parameters in the path" do
        request("/home?foo=bar&token=secret", "action_dispatch.parameter_filter" => [:token])

        json["@fields"]["path"].must_equal "/home?foo=bar&token=[FILTERED]"
      end
    end
  end
end
