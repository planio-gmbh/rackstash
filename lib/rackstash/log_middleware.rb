require 'rackstash'

module Rackstash
  class LogMiddleware

    def initialize(app)
      @app = app
    end

    def call(env)
      Rackstash.with_log_buffer do
        request = request_for(env)
        fields = {
          # ActionDispatch::Request#request_method raises on unknown methods
          :method => env["REQUEST_METHOD"],
          :scheme => request.scheme,
          :path => path(request)
        }
        begin
          status, headers, result = @app.call(env)
        ensure
          fields[:status] = status
          Rackstash.logger.fields.reverse_merge!(fields) if Rackstash.logger.fields
        end
      end
    end

    private

    def request_for(env)
      if defined?(ActionDispatch::Request)
        ActionDispatch::Request.new(env)
      else
        Rack::Request.new(env)
      end
    end

    # Since Rails 3, the values of config.filter_parameters are hidden
    def path(request)
      if request.respond_to?(:filtered_path)
        request.filtered_path
      else
        request.fullpath
      end
    rescue
      "unknown"
    end
  end
end
