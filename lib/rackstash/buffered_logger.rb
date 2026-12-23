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

    TRUNCATION_MARKER = "\n\n... (truncated) ...\n\n".freeze

    # Bounds buffered log lines in memory at write time while preserving the
    # head and sliding tail of the message up to +max_bytesize+.
    class MessageBuffer
      def initialize(max_bytesize)
        @max_bytesize = max_bytesize && max_bytesize > 0 ? max_bytesize : nil
        @lines = []
        @bytesize = 0
        @truncated = false
        @head_only = false
        @head_limit = 0
        @tail_limit = 0
        @head = nil
        @tail_lines = nil
        @tail_bytes = 0

        if @max_bytesize
          if @max_bytesize <= TRUNCATION_MARKER.bytesize
            @head_only = true
            @head_limit = @max_bytesize
          else
            usable = @max_bytesize - TRUNCATION_MARKER.bytesize
            @head_limit = usable / 2
            @tail_limit = usable / 2
          end
        end
      end

      def <<(line)
        unless @max_bytesize
          @lines << line
          return self
        end

        if @truncated
          append_tail(line) unless @head_only
          return self
        end

        added_bytes = @lines.empty? ? line.bytesize : line.bytesize + 1
        if @bytesize + added_bytes <= @max_bytesize
          @lines << line
          @bytesize += added_bytes
        else
          transition_to_truncated(line)
        end

        self
      end

      def to_s
        return @lines.join("\n") unless @truncated
        return @head if @head_only

        tail = @tail_lines.empty? ? "" : keep_tail_bytes(@tail_lines.join("\n"), @tail_limit)
        @head + TRUNCATION_MARKER + tail
      end

      def buffered_bytesize
        if @truncated
          @head.bytesize + @tail_bytes
        elsif @max_bytesize
          @bytesize
        else
          @lines.empty? ? 0 : @lines.inject(0) { |sum, l| sum + l.bytesize } + (@lines.size - 1)
        end
      end

      def truncated?
        @truncated
      end

    private

      def transition_to_truncated(line)
        @truncated = true
        old_lines = @lines
        @lines = nil
        @bytesize = 0

        @head = build_head(old_lines, line)
        @tail_lines = []
        @tail_bytes = 0

        return if @head_only || @tail_limit <= 0

        if line.bytesize >= @tail_limit
          append_tail(line)
        else
          old_lines.each { |old_line| append_tail(old_line) }
          append_tail(line)
        end
      end

      def build_head(old_lines, new_line)
        return "" if @head_limit <= 0

        head = String.new(:capacity => @head_limit, :encoding => Encoding::UTF_8)
        remaining = @head_limit
        first = true

        old_lines.each do |l|
          if first
            first = false
          else
            break if remaining == 0
            head << "\n"
            remaining -= 1
          end

          if l.bytesize <= remaining
            head << l
            remaining -= l.bytesize
          else
            head << keep_head_bytes(l, remaining)
            return head
          end
        end

        unless first
          return head if remaining == 0
          head << "\n"
          remaining -= 1
        end

        head << keep_head_bytes(new_line, remaining) if remaining > 0
        head
      end

      def append_tail(line)
        return if @tail_limit <= 0

        if line.bytesize >= @tail_limit
          clamped = keep_tail_bytes(line, @tail_limit)
          @tail_lines = [clamped]
          @tail_bytes = clamped.bytesize
          return
        end

        @tail_bytes += @tail_lines.empty? ? line.bytesize : line.bytesize + 1
        @tail_lines << line

        while @tail_lines.size > 1 && (@tail_bytes - (@tail_lines[0].bytesize + 1)) >= @tail_limit
          dropped = @tail_lines.shift
          @tail_bytes -= (dropped.bytesize + 1)
        end
      end

      def keep_head_bytes(str, max)
        return str if str.bytesize <= max
        pos = max
        pos -= 1 while pos > 0 && utf8_continuation_byte?(str.getbyte(pos))
        copy_byteslice(str, 0, pos)
      end

      def keep_tail_bytes(str, max)
        return str if str.bytesize <= max
        pos = str.bytesize - max
        pos += 1 while pos < str.bytesize && utf8_continuation_byte?(str.getbyte(pos))
        copy_byteslice(str, pos, str.bytesize - pos)
      end

      def copy_byteslice(str, start, length)
        slice = str.byteslice(start, length)
        return "" if slice.nil? || slice.empty?
        String.new(:capacity => slice.bytesize, :encoding => slice.encoding) << slice
      end

      def utf8_continuation_byte?(byte)
        byte && (byte & 0xC0) == 0x80
      end
    end

    def initialize(logger)
      @logger = logger
      @logger.formatter = SimpleFormatter.new if @logger.respond_to?(:formatter=)
      @buffer = {}

      @source_is_customized = false

      # Note: Buffered logs need to be explicitly flushed to the underlying
      # logger using +flush_and_pop_buffer+. This will not flush the underlying
      # logger. If this is required, you still need to call
      # +BufferedLogger#logger.flush+
      delegate_if_required :@logger, :flush, :auto_flushing, :auto_flushing=
      delegate_if_required :@logger, :progname, :progname=
      delegate_if_required :@logger, :silencer, :silencer=, :silence
    end

    attr_accessor :formatter
    attr_reader :logger
    def_delegators :@logger, :level, :level=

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

      formatted = format_log_line(severity, message)
      if buffering?
        buffer[:messages] << formatted
        message
      else
        buf = MessageBuffer.new(max_message_bytesize)
        buf << formatted
        json = logstash_event(buf)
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

    # Rails::Rack::Logger in Rails 3.2 calls tagged with a single array of
    # tags, which is empty unless config.log_tags is set. Flatten it so the
    # tags are the array's elements and an empty array adds no tag.
    def tagged(*tags)
      Rackstash.tagged(*tags.flatten) { yield }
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
        :messages => MessageBuffer.new(max_message_bytesize),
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

      pop_buffer
    end

    def buffering?
      !!buffer
    end

    def do_not_log!(yes_or_no=true)
      return false unless buffer
      buffer[:do_not_log] = !!yes_or_no
    end

  protected
    def delegate_if_required(object_name, *methods)
      object = instance_variable_get(object_name)
      methods = Array(methods).select{|method| object.respond_to? method}

      metaclass = class << self; self; end
      methods.each do |method|
        metaclass.instance_eval{ def_delegator object_name, method }
      end
    end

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

    def max_message_bytesize
      Rackstash.respond_to?(:max_message_bytesize) ? Rackstash.max_message_bytesize : nil
    end

    def format_log_line(severity, message)
      msg = message.to_s
      if msg.respond_to?(:encode)
        msg = msg.encode(Encoding::UTF_8, :invalid => :replace, :undef => :replace)
        msg = msg.scrub unless msg.valid_encoding?
      end
      msg = msg.gsub(/[\n\r]/, "\n")
      msg = msg.sub(/\A\n+/, '').sub(/\n\z/, '')
      # Lines below WARN have no severity tag. Every buffered record is written
      # at Rackstash.log_level, so the tag is how a reader finds the warning
      # and error lines in a record.
      msg = "[#{Severities[severity]}] #{msg}" if severity >= WARN
      msg
    end

    def normalized_message(logs=[])
      return logs.to_s if logs.is_a?(MessageBuffer)

      buf = MessageBuffer.new(max_message_bytesize)
      logs.each do |log|
        buf << format_log_line(log[:severity] || UNKNOWN, log[:message])
      end
      buf.to_s
    end

    def logstash_event(logs=[], fields=default_fields, tags=[])
      rackstash_fields = Rackstash.respond_to?(:fields) ? Rackstash.fields : {}
      fields = rackstash_fields.merge(fields)

      rackstash_tags = Rackstash.respond_to?(:tags) ? Rackstash.tags : []
      tags = rackstash_tags | tags.map(&:to_s)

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
