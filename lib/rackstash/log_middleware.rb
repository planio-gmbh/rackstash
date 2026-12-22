require 'rackstash'

module Rackstash
  class LogMiddleware

    def initialize(app)
      @app = app
    end

    def call(env)
      Rackstash.with_log_buffer do
        request = Rack::Request.new(env)
        fields = {
          :method => request.request_method,
          :scheme => request.scheme,
          :path => (path(env) rescue "unknown")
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

    # Since Rails 3, the values of config.filter_parameters are hidden
    def path(env)
      if defined?(ActionDispatch::Request)
        request = ActionDispatch::Request.new(env)
        return request.filtered_path if request.respond_to?(:filtered_path)
      end
      Rack::Request.new(env).fullpath
    end
  end
end
