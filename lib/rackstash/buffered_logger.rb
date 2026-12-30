require 'forwardable'
require 'logger'
require 'securerandom'
require 'active_support/core_ext/hash/reverse_merge'
require 'active_support/core_ext/hash/indifferent_access'
require 'active_support/version'
if ActiveSupport::VERSION::MAJOR < 3
  Hash.send(:include, ActiveSupport::CoreExtensions::Hash::ReverseMerge) unless Hash.included_modules.include? ActiveSupport::CoreExtensions::Hash::ReverseMerge
  Hash.send(:include, ActiveSupport::CoreExtensions::Hash::IndifferentAccess) unless Hash.included_modules.include? ActiveSupport::CoreExtensions::Hash::IndifferentAccess
end

require 'rackstash/log_severity'
# MRI 1.8 doesn't set the RUBY_ENGINE constant required by logstash-event
Object.const_set(:RUBY_ENGINE, "ruby") unless Object.const_defined?(:RUBY_ENGINE)
require "logstash-event"


module Rackstash
  class BufferedLogger
    extend Forwardable
    include Rackstash::LogSeverity

    class SimpleFormatter < ::Logger::Formatter
      def call(severity, timestamp, progname, msg)
        "#{String === msg ? msg : msg.inspect}\n"
      end
    end

    def initialize(logger)
      @logger = logger
      @logger.formatter = SimpleFormatter.new if @logger.respond_to?(:formatter=)
      @buffer = {}
      @broadcasts = []

      @source_is_customized = false
    end

    attr_accessor :formatter
    attr_reader :logger
    def_delegators :@logger, :level
    def_delegators :@logger, :progname, :progname=

    def level=(level)
      @logger.level = level
      @broadcasts.each { |broadcast| broadcast.level = level }
    end

    # Passes all messages on to the given loggers, too. The console of Rails 7.1
    # and later uses this to show the log in the terminal.
    def broadcast_to(*loggers)
      @broadcasts.concat(loggers)
    end

    def add(severity, message=nil, progname=nil)
      severity ||= UNKNOWN
      return true if level > severity

      progname ||= logger.progname if logger.respond_to?(:progname)
      if message.nil?
        if block_given?
          message = yield
        else
          message = progname
        end
      end

      @broadcasts.each { |broadcast| broadcast.add(severity, message) }

      line = {:severity => severity, :message => message}
      if buffering?
        buffer[:messages] << line
        message
      else
        json = logstash_event([line])
        logger.add(severity, json)
      end
    end

    def <<(message)
      logger << message
    end

    Severities.each do |severity|
      class_eval <<-EOT, __FILE__, __LINE__ + 1
        def #{severity.to_s.downcase}(message = nil, progname = nil, &block)  # def debug(message = nil, progname = nil, &block)
          add(#{severity}, message, progname, &block)                         #   add(DEBUG, message, progname, &block)
        end                                                                   # end
                                                                              #
        def #{severity.to_s.downcase}?                                        # def debug?
          #{severity} >= level                                                #   DEBUG >= level
        end                                                                   # end
      EOT
    end

    def with_buffer
       push_buffer
       yield
    rescue Exception => exception
      # Add some details about an exception to the logs
      # This won't catch errors in Rails requests as they are catched by
      # the ActionController::Failsafe middleware before our middleware.
      if self.fields
        error_fields = {
          :error => exception.class.name,
          :error_message => exception.message,
          :error_backtrace => exception.backtrace.join("\n")
        }
        self.fields.reverse_merge!(error_fields)
      end
      raise
    ensure
      flush_and_pop_buffer
    end

    def fields
      buffer && buffer[:fields]
    end

    def tags
      buffer && buffer[:tags]
    end

    def source=(value)
      @source = value
      @source_is_customized = true
    end
    def source
      if @source_is_customized
        @source
      else
        Rackstash.respond_to?(:source) && Rackstash.source
      end
    end

    def close
      flush_and_pop_buffer while buffering?
      logger.flush if logger.respond_to?(:flush)
      logger.close if logger.respond_to?(:close)
    end

    def push_buffer
      child_buffer = {
        :messages => [],
        :fields => default_fields,
        :tags => [],
        :do_not_log => false
      }

      self.buffer_stack ||= []
      if parent_buffer = buffer
        parent_buffer[:fields][:child_log_ids] ||= []
        parent_buffer[:fields][:child_log_ids] << child_buffer[:fields][:log_id]
        child_buffer[:fields][:parent_log_id] = parent_buffer[:fields][:log_id]
      end

      self.buffer_stack << child_buffer
      nil
    end

    def flush_and_pop_buffer
      if buffer = self.buffer
        unless buffer[:do_not_log]
          json = logstash_event(buffer[:messages], buffer[:fields], buffer[:tags])
          log_level = Rackstash.respond_to?(:log_level) ? Rackstash.log_level : :info
          logger.send(log_level, json)
        end
        logger.flush if logger.respond_to?(:flush)
      end
    ensure
      # a buffer that failed to be written must not stay around for the
      # following requests of this thread
      pop_buffer
    end

    def buffering?
      !!buffer
    end

    def do_not_log!(yes_or_no=true)
      return false unless buffer
      buffer[:do_not_log] = !!yes_or_no
    end

    def progname
      @logger.progname if @logger.respond_to?(:progname)
    end

    def progname=(name)
      @logger.progname = name if @logger.respond_to?(:progname=)
    end

    def silencer
      @logger.silencer if @logger.respond_to?(:silencer)
    end

    def silencer=(name)
      @logger.silencer = name if @logger.respond_to?(:silencer=)
    end

    def silence(*args, &block)
      if @logger.respond_to?(:silence)
        @logger.silence(*args, &block)
      else
        yield self
      end
    end

    def flush
      @logger.flush if @logger.respond_to?(:flush)
    end

    def auto_flushing
      @logger.auto_flushing if logger.respond_to?(:auto_flushing)
    end

    def auto_flushing=(value)
      @logger.auto_flushing = value if logger.respond_to?(:auto_flushing=)
    end

  protected
    def default_fields
      HashWithIndifferentAccess.new({"log_id" => uuid, "pid" => Process.pid})
    end

    def buffer
      buffer_stack && buffer_stack.last
    end

    def buffer_stack
      @buffer[Thread.current.object_id]
    end

    def buffer_stack=(stack)
      @buffer[Thread.current.object_id] = stack
    end

    # This method removes the top-most buffer.
    # It does not flush the buffer in any way. Use +flush_and_pop_buffer+
    # for that.
    def pop_buffer
      poped = nil

      if buffer_stack
        poped = buffer_stack.pop
        # We need to delete the whole array to prevent a memory leak
        # from piling threads
        @buffer.delete(Thread.current.object_id) unless buffer_stack.any?
      end
      poped
    end

    # uuid generates a v4 random UUID (Universally Unique IDentifier).
    #
    #    p SecureRandom.uuid #=> "2d931510-d99f-494a-8c67-87feb05e1594"
    #    p SecureRandom.uuid #=> "bad85eb9-0713-4da7-8d36-07a8e4b00eab"
    #    p SecureRandom.uuid #=> "62936e70-1815-439b-bf89-8492855a7e6b"
    #
    # The version 4 UUID is purely random (except the version). It doesn’t
    # contain meaningful information such as MAC address, time, etc.
    #
    # See RFC 4122 for details of UUID.
    def uuid
      if SecureRandom.respond_to?(:uuid)
        # Available since Ruby 1.9.2
        SecureRandom.uuid
      else
        # Copied verbatim from SecureRandom.uuid of MRI 1.9.3
        ary = SecureRandom.random_bytes(16).unpack("NnnnnN")
        ary[2] = (ary[2] & 0x0fff) | 0x4000
        ary[3] = (ary[3] & 0x3fff) | 0x8000
        "%08x-%04x-%04x-%04x-%04x%08x" % ary
      end
    end

    def normalized_message(logs=[])
      logs.map do |line|
        # normalize newlines
        msg = line[:message].to_s.gsub(/[\n\r]/, "\n")
        # remove any leading newlines and a single trailing newline
        msg = msg.sub(/\A\n+/, '').sub(/\n\z/, '')
        msg = "[#{Severities[line[:severity]]}] ".rjust(10) + msg
        # Normalize the log line to UTF-8
        msg.encode!(Encoding::UTF_8, :invalid => :replace, :undef => :replace) if msg.respond_to?(:encode!)
        msg
      end.join("\n")
    end

    if ''.respond_to?(:encoding)
      # Returns the value with all strings in it, also inside hashes and arrays,
      # as valid UTF-8, which JSON requires. Binary strings, e.g. the request
      # path and headers as the web server passes them, are read as UTF-8.
      # Invalid bytes are replaced.
      def utf8(value)
        case value
        when String
          string = if value.encoding == Encoding::BINARY
            value.dup.force_encoding(Encoding::UTF_8)
          else
            value.encode(Encoding::UTF_8, :invalid => :replace, :undef => :replace)
          end
          return string if string.valid_encoding?
          # replaces the invalid bytes like String#scrub, which needs Ruby 2.1
          string.encode(Encoding::UTF_16BE, :invalid => :replace, :undef => :replace).encode(Encoding::UTF_8)
        when Hash
          value.inject(value.class.new) { |hash, (key, item)| hash[key] = utf8(item); hash }
        when Array
          value.map { |item| utf8(item) }
        else
          value
        end
      end
    else
      # Strings in Ruby 1.8 carry no encoding; they are logged as they are.
      def utf8(value)
        value
      end
    end

    def logstash_event(logs=[], fields=default_fields, tags=[])
      rackstash_fields = Rackstash.respond_to?(:fields) ? Rackstash.fields : {}
      fields = utf8(rackstash_fields.merge(fields))

      rackstash_tags = Rackstash.respond_to?(:tags) ? Rackstash.tags : []
      tags = utf8(rackstash_tags | tags.map(&:to_s))

      event = LogStash::Event.new(
        "@message" => normalized_message(logs),
        "@fields" => fields,
        "@tags" => tags,
        "@source" => self.source
      )
      begin
        event.to_json
      rescue Exception
        event['@message'] = '(Could not serialize message)'
        event.to_json
      end
    end
  end
end
