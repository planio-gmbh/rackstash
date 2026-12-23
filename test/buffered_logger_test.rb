require 'test_helper'
require 'rackstash/buffered_logger'

require 'stringio'
require 'json'

describe Rackstash::BufferedLogger do
  let(:log_output){ StringIO.new }
  let(:base_logger){ Logger.new(log_output) }

  def log_line
    log_output.string.lines.to_a.last
  end
  def json
    JSON.parse(log_line)
  end

  subject do
    Rackstash::BufferedLogger.new(base_logger)
  end

  it "must be properly initialized" do
    subject.logger.formatter.must_be_instance_of Rackstash::BufferedLogger::SimpleFormatter
    subject.buffering?.must_equal false
    subject.fields.must_equal nil
    subject.tags.must_equal nil
    subject.source.must_equal nil
  end

  describe "when passing a logger" do
    it "delegates only defined methods" do
      # sanity
      base_logger.wont_respond_to :flush
      base_logger.wont_respond_to :auto_flushing

      base_logger.instance_eval{ def flush; end }

      base_logger.must_respond_to :flush
      base_logger.wont_respond_to :auto_flushing
      subject.must_respond_to :flush
      subject.wont_respond_to :auto_flushing
    end

    it "delegates later methods too" do
      base_logger.wont_respond_to :auto_flushing # sanity
      base_logger.instance_eval{ def auto_flushing; end }

      base_logger.must_respond_to :auto_flushing
      subject.must_respond_to :auto_flushing
    end
  end

  describe "when using the Logger API" do
    it "forwards base methods to the underlying logger" do
      subject.logger.must_be_same_as base_logger

      subject.level.must_equal base_logger.level
      subject.progname.must_be_same_as base_logger.progname
    end
  end

  describe "when logging unbuffered" do
    it "supports adding log messages" do
      subject.add nil, "log_empty"
      json["@message"].must_equal "[UNKNOWN] log_empty"

      %w[debug info warn error fatal unknown].each do |severity|
        subject.send severity, "log_#{severity}"

        tag = %w[debug info].include?(severity) ? "" : "[#{severity.upcase}] "
        json["@message"].must_equal "#{tag}log_#{severity}"
      end
    end

    it "supports the << method" do
      subject << "Hello World"
      log_output.string.must_equal "Hello World"
    end

    it "ignores the instruction to not log a message" do
      subject.do_not_log!.must_equal false
      subject.info "Hello World"
      json["@message"].must_equal "Hello World"
    end

    it "includes the default fields" do
      subject.info "Foo Bar Baz"

      json = self.json
      json.keys.sort.must_equal %w[@fields @message @source @tags @timestamp]
      json["@fields"].keys.sort.must_equal %w[log_id pid]

      json["@fields"]["pid"].must_equal Process.pid
      json["@fields"]["log_id"].must_match(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/)
      json["@message"].must_equal "Foo Bar Baz"
      json["@source"].must_be_nil
      json["@tags"].must_equal []
      # Timestamp is less than 2 seconds ago
      timestamp_range = ((Time.now-2)..Time.now)
      method = timestamp_range.respond_to?(:cover?) ? :cover? : :===
      timestamp_range.must_be method, Time.parse(json["@timestamp"])
    end

    it "allows to log nil" do
      subject.info nil
      json["@message"].must_equal ""
    end

    it "allows to log numerics" do
      subject.info 12.123
      json["@message"].must_equal "12.123"
    end

    it "allows to set a source" do
      subject.source = "BufferedLoggerTest"
      subject.info nil
      json["@source"].must_equal "BufferedLoggerTest"
    end
  end

  describe "when using a buffer" do
    it "should buffer logs" do
      subject.with_buffer do
        subject.info("Hello")
        log_output.string.must_be_empty
        subject.info("World")
      end

      json["@message"].must_equal "Hello\nWorld"
    end

    it "can set additional tags" do
      subject.with_buffer do
        subject.tags << :foo
        subject.info("Hello")
      end

      json["@tags"].must_equal ["foo"]
      json["@message"].must_equal "Hello"
    end

    it "can set additional tags for the duration of a block" do
      subject.tagged("foo", "bar") { subject.info "Testing" }
      json["@tags"].must_equal ["foo", "bar"]

      subject.info "Testing"
      json["@tags"].must_equal []
    end

    it "can set additional fields" do
      subject.with_buffer do
        subject.fields[:foo] = :bar
        subject.info("Hello")
      end

      json["@fields"]["foo"].must_equal "bar"
      json["@message"].must_equal "Hello"
    end

    it "can overwrite automatically filled fields" do
      subject.with_buffer do
        subject.fields[:pid] = "foobarbaz"
        subject.info("Hello")
      end

      json["@fields"]["pid"].must_equal "foobarbaz"
      json["@message"].must_equal "Hello"
    end

    it "captures exceptions" do
      exception = Class.new(StandardError) do
        def self.name
          "SomethingWrongError"
        end
      end

      proc do
        subject.with_buffer do
          raise exception, "Something is wrong"
        end
      end.must_raise(exception)

      json["@message"].must_equal ""
      json["@fields"]["error"].must_equal "SomethingWrongError"
      json["@fields"]["error_message"].must_equal "Something is wrong"
      json["@fields"]["error_backtrace"].must_match(/\A#{__FILE__}:\d+/)
      json["@fields"]["error_backtrace"].must_match(/^#{File.expand_path("../../lib/rackstash/buffered_logger.rb", __FILE__)}:\d+:in `with_buffer'$/)
    end

    it "doesn't log anything when using do_not_log!" do
      subject.with_buffer do
        subject.do_not_log!.must_equal true
        subject.info "Hello World"
      end

      log_line.must_be :nil?
    end
  end

  describe "message truncation" do
    before do
      @old_max_message_bytesize = Rackstash.max_message_bytesize
    end

    after do
      Rackstash.max_message_bytesize = @old_max_message_bytesize
    end

    it "does not truncate when the message is under the limit" do
      Rackstash.max_message_bytesize = 1_000

      subject.with_buffer do
        subject.info("Hello")
        subject.info("World")
      end

      json["@message"].must_equal "Hello\nWorld"
      json["@message"].wont_include "... (truncated) ..."
    end

    it "truncates the message when it exceeds the limit" do
      Rackstash.max_message_bytesize = 200

      subject.with_buffer do
        20.times { |i| subject.info("Log line number #{i}: #{'x' * 40}") }
      end

      message = json["@message"]
      message.bytesize.must_be :<=, 200
      message.must_include "... (truncated) ..."
      message.must_match(/Log line number 0/)
      message.must_match(/Log line number 19/)
    end

    it "does not truncate when limit is nil" do
      Rackstash.max_message_bytesize = nil

      subject.with_buffer do
        20.times { |i| subject.info("Log line number #{i}: #{'x' * 40}") }
      end

      json["@message"].wont_include "... (truncated) ..."
    end

    it "does not truncate when limit is 0" do
      Rackstash.max_message_bytesize = 0

      subject.with_buffer do
        20.times { |i| subject.info("Log line number #{i}: #{'x' * 40}") }
      end

      json["@message"].wont_include "... (truncated) ..."
    end

    it "does not truncate when the message bytesize equals the limit exactly" do
      Rackstash.max_message_bytesize = 1_000

      subject.with_buffer do
        subject.info("Hello")
      end

      # Get the actual bytesize and set the limit to match exactly
      message = json["@message"]
      Rackstash.max_message_bytesize = message.bytesize

      subject.with_buffer do
        subject.info("Hello")
      end

      json["@message"].must_equal message
      json["@message"].wont_include "... (truncated) ..."
    end

    it "handles multi-byte UTF-8 characters without splitting them" do
      Rackstash.max_message_bytesize = 200

      subject.with_buffer do
        10.times { |i| subject.info("Line #{i}: #{'日本語テスト' * 5}") }
      end

      message = json["@message"]
      message.must_include "... (truncated) ..."
      message.bytesize.must_be :<=, 200
      message.valid_encoding?.must_equal true
    end

    it "truncates a single long line using byte-level truncation" do
      Rackstash.max_message_bytesize = 100

      subject.with_buffer do
        subject.info("x" * 500)
      end

      message = json["@message"]
      message.must_include "... (truncated) ..."
      message.bytesize.must_be :<=, 100
      message.must_match(/x{5,}/)
      parts = message.split("... (truncated) ...")
      parts[0].strip.must_match(/x+\z/)
      parts[1].strip.must_match(/x+\z/)
    end

    it "preserves content from both the head and tail" do
      Rackstash.max_message_bytesize = 200

      subject.with_buffer do
        20.times { |i| subject.info("Line #{i}: #{'a' * 30}") }
      end

      message = json["@message"]
      message.must_include "... (truncated) ..."
      message.bytesize.must_be :<=, 200
      message.must_match(/Line 0/)
      message.must_match(/Line 19/)
    end

    it "handles a limit smaller than the truncation marker" do
      Rackstash.max_message_bytesize = 10

      subject.with_buffer do
        subject.info("x" * 500)
      end

      message = json["@message"]
      message.bytesize.must_be :<=, 10
      message.bytesize.must_be :>, 0
      message.wont_include "... (truncated) ..."
    end

    it "handles a limit at the marker boundary" do
      marker_size = Rackstash::BufferedLogger::TRUNCATION_MARKER.bytesize

      Rackstash.max_message_bytesize = marker_size
      subject.with_buffer do
        subject.info("x" * 500)
      end
      json["@message"].bytesize.must_be :<=, marker_size
      json["@message"].wont_include "... (truncated) ..."

      Rackstash.max_message_bytesize = marker_size + 1
      subject.with_buffer do
        subject.info("x" * 500)
      end
      json["@message"].bytesize.must_be :<=, marker_size + 1
      json["@message"].must_include "... (truncated) ..."
    end

    it "stays within the byte limit for various sizes" do
      [50, 77, 100, 150].each do |limit|
        Rackstash.max_message_bytesize = limit

        subject.with_buffer do
          6.times { |i| subject.info("Line #{i}: #{'a' * 30}") }
        end

        message = json["@message"]
        message.must_include "... (truncated) ..."
        message.bytesize.must_be :<=, limit
      end
    end

    it "handles 4-byte UTF-8 characters (emoji) without splitting them" do
      Rackstash.max_message_bytesize = 200

      subject.with_buffer do
        10.times { |i| subject.info("Line #{i}: #{"🎉🔥💯🚀" * 3}") }
      end

      message = json["@message"]
      message.must_include "... (truncated) ..."
      message.bytesize.must_be :<=, 200
      message.valid_encoding?.must_equal true
    end

    it "returns an empty message for an empty log buffer" do
      Rackstash.max_message_bytesize = 200

      subject.with_buffer do
      end

      json["@message"].must_equal ""
      json["@message"].wont_include "... (truncated) ..."
    end

    it "handles mixed severity levels under truncation" do
      Rackstash.max_message_bytesize = 200

      subject.with_buffer do
        subject.debug("debug message: #{'d' * 40}")
        subject.info("info message: #{'i' * 40}")
        subject.warn("warn message: #{'w' * 40}")
        subject.error("error message: #{'e' * 40}")
        subject.fatal("fatal message: #{'f' * 40}")
      end

      message = json["@message"]
      message.must_include "... (truncated) ..."
      message.bytesize.must_be :<=, 200
      message.valid_encoding?.must_equal true
    end

    it "does not truncate when limit is negative" do
      Rackstash.max_message_bytesize = -1

      subject.with_buffer do
        20.times { |i| subject.info("Log line number #{i}: #{'x' * 40}") }
      end

      json["@message"].wont_include "... (truncated) ..."
    end

    it "truncates unbuffered single lines exceeding the limit" do
      Rackstash.max_message_bytesize = 100

      subject.info("a" * 500 + "z")

      message = json["@message"]
      message.must_include "... (truncated) ..."
      message.bytesize.must_be :<=, 100
      message.must_match(/\Aa+/)
      message.must_match(/a+z\z/)
    end

    it "handles invalid UTF-8 and binary byte sequences without raising" do
      Rackstash.max_message_bytesize = 200
      invalid_utf8 = "bad utf8 \xFF\xFE #{'x' * 100}".force_encoding(Encoding::UTF_8)
      binary_str = "binary \xFF\xFE #{'y' * 100}".force_encoding(Encoding::ASCII_8BIT)

      subject.with_buffer do
        subject.info(invalid_utf8)
        subject.info(binary_str)
        subject.info("trailing valid line")
      end

      message = json["@message"]
      message.valid_encoding?.must_equal true
      message.encoding.must_equal Encoding::UTF_8
      message.bytesize.must_be :<=, 200
      message.must_include "... (truncated) ..."
      message.must_match(/trailing valid line\z/)
    end

    it "bounds buffer bytesize at write time across thousands of lines" do
      limit = 1_000
      Rackstash.max_message_bytesize = limit
      max_observed_bytes = 0

      subject.with_buffer do
        5_000.times do |i|
          subject.info("Line #{i}: #{'x' * 200}")
          buffered = subject.send(:buffer)[:messages].buffered_bytesize
          max_observed_bytes = buffered if buffered > max_observed_bytes
        end
      end

      max_observed_bytes.must_be :<=, (limit * 1.5).to_i
      message = json["@message"]
      message.bytesize.must_be :<=, limit
      message.must_include "... (truncated) ..."
      message.must_match(/\ALine 0:/)
      message.must_match(/Line 4999: x+\z/)
    end

    it "clamps huge single lines at write time without retaining full strings" do
      limit = 200
      Rackstash.max_message_bytesize = limit
      max_observed_bytes = 0

      subject.with_buffer do
        50.times do |i|
          subject.info("HEAD#{i}_#{'m' * 20_000}_TAIL#{i}")
          buffered = subject.send(:buffer)[:messages].buffered_bytesize
          max_observed_bytes = buffered if buffered > max_observed_bytes
        end
      end

      max_observed_bytes.must_be :<=, limit
      message = json["@message"]
      message.bytesize.must_be :<=, limit
      message.must_include "... (truncated) ..."
      message.must_match(/\AHEAD0_/)
      message.must_match(/_TAIL49\z/)
    end

    it "detaches sliced head and tail strings so large source strings can be garbage collected" do
      begin
        require 'objspace'
      rescue LoadError
        skip "objspace unavailable on this Ruby runtime"
      end
      skip "ObjectSpace.memsize_of_all unavailable" unless ObjectSpace.respond_to?(:memsize_of_all)

      Rackstash.max_message_bytesize = 200
      log_large_lines = lambda do |logger|
        5.times do |i|
          logger.info("HEAD#{i}_#{'m' * 500_000}_TAIL#{i}")
        end
        nil
      end

      retained_delta = nil
      subject.with_buffer do
        GC.start
        before_mem = ObjectSpace.memsize_of_all(String)
        log_large_lines.call(subject)
        GC.start
        GC.start
        retained_delta = ObjectSpace.memsize_of_all(String) - before_mem
      end

      retained_delta.must_be :<, 250_000
      message = json["@message"]
      message.bytesize.must_be :<=, 200
      message.must_include "... (truncated) ..."
      message.must_match(/\AHEAD0_/)
      message.must_match(/_TAIL4\z/)
    end

    it "bounds buffer bytesize across thousands of empty lines" do
      limit = 200
      Rackstash.max_message_bytesize = limit
      max_observed_bytes = 0

      subject.with_buffer do
        5_000.times do
          subject.info("")
          buffered = subject.send(:buffer)[:messages].buffered_bytesize
          max_observed_bytes = buffered if buffered > max_observed_bytes
        end
      end

      max_observed_bytes.must_be :<=, limit
      message = json["@message"]
      message.bytesize.must_be :<=, limit
      message.must_include "... (truncated) ..."
    end

    it "bounds buffer bytesize when limit is at or below truncation marker size" do
      Rackstash.max_message_bytesize = 5
      max_observed_bytes = 0

      subject.with_buffer do
        subject.info("abc")
        subject.info("🎉")
        1_000.times do
          subject.info("z")
          buffered = subject.send(:buffer)[:messages].buffered_bytesize
          max_observed_bytes = buffered if buffered > max_observed_bytes
        end
      end

      max_observed_bytes.must_be :<=, 5
      json["@message"].must_equal "abc\n"
      json["@message"].valid_encoding?.must_equal true
    end

    it "matches full-message head/tail truncation across edge cases" do
      marker = Rackstash::BufferedLogger::TRUNCATION_MARKER
      reference_truncate = lambda do |lines, limit|
        full = lines.join("\n")
        if full.bytesize <= limit
          full
        elsif limit <= marker.bytesize
          pos = limit
          pos -= 1 while pos > 0 && (full.getbyte(pos) & 0xC0) == 0x80
          full.byteslice(0, pos)
        else
          usable = limit - marker.bytesize
          hpos = usable / 2
          hpos -= 1 while hpos > 0 && (full.getbyte(hpos) & 0xC0) == 0x80
          tpos = full.bytesize - (usable / 2)
          tpos += 1 while tpos < full.bytesize && (full.getbyte(tpos) & 0xC0) == 0x80
          full.byteslice(0, hpos) + marker + full.byteslice(tpos, full.bytesize - tpos)
        end
      end

      samples = [
        ["", "foo", "bar", "x" * 100],
        ["abc", "🎉🎉🎉", "def", "日本語" * 10, "end"],
        ["a" * 30, "b" * 30, "c" * 30, "d" * 30],
        ["short", "x" * 300, "y" * 300, "tiny"],
        ["🎉", "a", "b", "🎉", "c"],
        ["", "", "", "hello", "", "world", ""]
      ]
      limits = [1, 3, 5, 10, marker.bytesize, marker.bytesize + 1, marker.bytesize + 2, 31, 40, 77, 120]

      samples.each do |lines|
        limits.each do |limit|
          Rackstash.max_message_bytesize = limit
          subject.with_buffer do
            lines.each { |line| subject.info(line) }
          end

          expected = reference_truncate.call(lines, limit)
          actual = json["@message"]
          actual.must_equal expected
          actual.bytesize.must_be :<=, limit
          actual.valid_encoding?.must_equal true
        end
      end
    end
  end
end
