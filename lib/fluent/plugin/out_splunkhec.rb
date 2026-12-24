require 'date'
require 'fluent/plugin/output'
require 'net/http'
require 'socket'
require 'yajl'
require 'zlib'

module Fluent::Plugin
  class SplunkHECOutput < Output
    Fluent::Plugin.register_output('splunkhec', self)

    helpers :compat_parameters, :event_emitter

    DEFAULT_BUFFER_TYPE = "memory"

    # ${tag}, ${time}, ${tag_parts[N]}, ${record['a']["b"]}
    PLACEHOLDER = /\$\{(?:tag|time|tag_parts\[-?\d+\]|record(?:\['[^']*'\]|\["[^"]*"\])+)\}/

    # Primary Splunk HEC configuration parameters
    config_param :host,     :string, :default => 'localhost'
    config_param :protocol, :string, :default => 'http'
    config_param :port,     :string, :default => '8088'
    config_param :token,    :string, :secret => true

    # Connection parameters
    config_param :open_timeout, :time,   :default => 60
    config_param :read_timeout, :time,   :default => 60
    config_param :ca_file,      :string, :default => nil
    config_param :gzip,         :bool,   :default => false

    # Splunk event parameters
    config_param :index,               :string, :default => 'main'
    config_param :event_host,          :string, :default => nil
    config_param :source,              :string, :default => 'fluentd'
    config_param :sourcetype,          :string, :default => 'tag'
    config_param :send_event_as_json,  :bool,   :default => false
    config_param :usejson,             :bool,   :default => true
    config_param :send_batched_events, :bool,   :default => false
    config_param :max_batch_bytes,     :size,   :default => 1000000
    config_param :delimiter,           :string, :default => '.'

    config_section :buffer do
      config_set_default :@type, DEFAULT_BUFFER_TYPE
    end

    # This method is called before starting.
    # Here we construct the Splunk HEC URL to POST data to
    # If the configuration is invalid, raise Fluent::ConfigError.
    def configure(conf)
      compat_parameters_convert(conf, :buffer)
      super
      @splunk_url = @protocol + '://' + @host + ':' + @port + '/services/collector/event'
      log.info 'splunkhec: sending data to ' + @splunk_url

      if conf['event_host'] == nil
        begin
          @event_host = Socket.gethostname
        rescue
          @event_host = 'unknown'
        end
      end

      validate_placeholders('index', @index)
      validate_placeholders('sourcetype', @sourcetype)
      validate_placeholders('event_host', @event_host)
      validate_placeholders('token', @token)
    end

    def start
      super
    end

    def shutdown
      super
    end

    def formatted_to_msgpack_binary?
      true
    end

    def multi_workers_ready?
      true
    end

    # This method is called when an event reaches to Fluentd.
    # Use msgpack to serialize the object.
    def format(tag, time, record)
      # Several input threads can call this at once, so no packer is shared
      Fluent::MessagePackFactory.engine_factory.dump([tag, time, record])
    end

    def validate_placeholders(name, value)
      unknown = value.gsub(PLACEHOLDER, ' ')[/\$\{.*?\}/m]
      raise Fluent::ConfigError, "splunkhec: unsupported placeholder #{unknown} in #{name}" if unknown
    end

    def expand_param(param, tag, time, record)
      # gsub does not scan the replacement, so event data is never expanded
      param.gsub(PLACEHOLDER) do |placeholder|
        value = placeholder_value(placeholder, tag, time, record)
        raise ArgumentError, "splunkhec: no value for #{placeholder}" if value.nil?
        value.to_s
      end
    end

    def placeholder_value(placeholder, tag, time, record)
      case placeholder
      when '${tag}'
        tag
      when '${time}'
        time.to_i
      when /\A\$\{tag_parts\[(-?\d+)\]/
        tag.split(@delimiter)[$1.to_i]
      else
        keys = placeholder.scan(/\['([^']*)'\]|\["([^"]*)"\]/).map {|single, double| single || double }
        keys.reduce(record) {|value, key| value.is_a?(Hash) ? value[key] : nil }
      end
    end

    # Loop through all records and sent them to Splunk
    def write(chunk)
      http = create_http
      batches = {}
      failed = []

      chunk.msgpack_each {|(tag,time,record)|
        begin
          token = expand_token(tag, time, record)
          body = build_body(tag, time, record)
        rescue => e
          failed << [tag, time, record, e]
          next
        end

        if !@send_batched_events
          begin
            send_to_splunk(http, body, token)
          rescue Fluent::UnrecoverableError => e
            # One rejected event must not stop the ones after it
            failed << [tag, time, record, e]
          end
          next
        end

        batch = batches[token]
        if batch && batch.bytesize + 1 + body.bytesize > @max_batch_bytes
          send_to_splunk(http, batch, token)
          batch = nil
        end
        batches[token] = batch ? batch << "\n" << body : body
      }

      batches.each {|token, batch| send_to_splunk(http, batch, token) }

      # Emitted last, otherwise every retry of the chunk would emit them again
      failed.each {|args| router.emit_error_event(*args) }
    ensure
      http.finish if http && http.started?
    end

    def expand_token(tag, time, record)
      token = expand_param(@token, tag, time, record)
      # Net::HTTP rejects these too, but with the token in the error message
      raise ArgumentError, 'splunkhec: line break in token' if token =~ /[\r\n]/n
      token
    end

    def build_body(tag, time, record)
      if @usejson
        event_time = splunk_time(time)
        event = splunk_event(record)
      else
        raise ArgumentError, 'splunkhec: usejson false needs a record with a time field' unless record.is_a?(Hash) && record['time']
        event_time = DateTime.parse(record['time']).strftime('%Q')
        message = record['message']
        message = Yajl::Encoder.encode(message) unless message.is_a?(String)
        event = "#{record['time']} #{message}"
      end

      Yajl::Encoder.encode({
        'time' => event_time,
        'event' => event,
        'sourcetype' => @sourcetype == 'tag' ? tag : expand_param(@sourcetype, tag, time, record),
        'source' => @source,
        'index' => expand_param(@index, tag, time, record),
        'host' => expand_param(@event_host, tag, time, record)
      # Yajl copies invalid bytes through, and Splunk may reject the whole request
      }).scrub
    end

    # Epoch seconds with millisecond precision
    def splunk_time(time)
      millis = time.is_a?(Fluent::EventTime) ? time.nsec / 1_000_000 : 0
      millis == 0 ? time.to_i : (time.to_i * 1000 + millis) / 1000.0
    end

    def splunk_event(record)
      case record
      when Integer
        record.to_s
      when Hash
        @send_event_as_json ? record : Yajl::Encoder.encode(record)
      else
        record
      end
    end

    def create_http
      uri = URI(@splunk_url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = @open_timeout
      http.read_timeout = @read_timeout

      # Handle SSL
      if @protocol == 'https'
        http.use_ssl = true
        http.ca_file = @ca_file if @ca_file
      end
      http
    end

    def send_to_splunk(http, body, token)
      # Opened on the first request, then reused for the rest of the chunk
      reused = http.started?
      http.start unless reused

      # Create request
      req = Net::HTTP::Post.new(URI(@splunk_url), "Content-Type" => "application/json; charset=utf-8", "Authorization" => "Splunk #{token}")
      if @gzip
        req['Content-Encoding'] = 'gzip'
        body = Zlib.gzip(body)
      end
      req.body = body

      # Send Request
      begin
        res = http.request(req)
      rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
        # The server may close an idle keep-alive connection, and Net::HTTP does not resend a POST
        raise unless reused
        reused = false
        http.finish if http.started?
        http.start
        retry
      end

      log.debug "splunkhec: HTTP Response Status Code is #{res.code}"

      handle_error(res) if res.code.to_i != 200
    end

    def handle_error(res)
      begin
        body = Yajl::Parser.parse(res.body.to_s)
      rescue Yajl::ParseError
        # Proxies and load balancers answer with HTML or plain text
      end
      body = {'text' => res.body.to_s[0, 200]} unless body.is_a?(Hash)

      # Sending the same data again gives the same answer
      if ['400', '413'].include?(res.code)
        raise Fluent::UnrecoverableError, "#{body['text']} (http status code #{res.code}, status code #{body['code']}, invalid event number #{body['invalid-event-number']})"
      end
      raise SplunkHECOutputError.new(body['text'], body['code'], body['invalid-event-number'], res.code)
    end
  end

  class SplunkHECOutputError < StandardError
    def initialize(message, status_code, invalid_event_number, http_status_code)
      super("#{message} (http status code #{http_status_code}, status code #{status_code}, invalid event number #{invalid_event_number})")
    end
  end

end
