# coding: utf-8
require 'helper'
require 'webmock/test_unit'
require 'json'
require 'openssl'
require 'socket'
require 'stringio'
require 'tmpdir'
require 'zlib'


class SplunkHECOutputBehaviourTest < Test::Unit::TestCase
  URL = 'https://splunk.example.com:8443/services/collector/event'
  TOKEN = 'SECRET-TOKEN-0123'

  CONFIG = %[
    host splunk.example.com
    protocol https
    port 8443
    token #{TOKEN}
    event_host some_host
  ]

  # What write() needs from a buffer chunk
  Chunk = Struct.new(:entries) do
    def msgpack_each
      entries.each { |entry| yield entry }
    end
  end

  # Minimal keep-alive HTTP(S) server: webmock cannot show how connections are used
  class Server
    attr_reader :port

    def initialize(ssl_context = nil, reply: true, delay: 0, drop: false)
      @drop = drop
      @tcp = TCPServer.new('127.0.0.1', 0)
      @port = @tcp.addr[1]
      @requests = []
      @connections = 0
      @mutex = Mutex.new
      @threads = []
      @sockets = []
      @accept = Thread.new do
        loop do
          socket = @tcp.accept
          id = @mutex.synchronize { @sockets << socket; @connections += 1 }
          @threads << Thread.new { serve(socket, id, ssl_context, reply, delay) }
        end
      end
    end

    def requests
      @mutex.synchronize { @requests.dup }
    end

    def connections
      @mutex.synchronize { @connections }
    end

    def close
      @accept.kill.join
      @threads.each { |t| t.kill.join }
      @sockets.each { |s| s.close unless s.closed? }
      @tcp.close
    end

    private

    def serve(socket, id, ssl_context, reply, delay)
      if ssl_context
        socket = OpenSSL::SSL::SSLSocket.new(socket, ssl_context)
        socket.accept
      end
      while socket.gets
        headers = {}
        while (line = socket.gets) && line != "\r\n"
          key, value = line.split(':', 2)
          headers[key.downcase] = value.strip
        end
        body = socket.read(headers['content-length'].to_i)
        @mutex.synchronize { @requests << {:connection => id, :headers => headers, :body => body} }
        sleep if !reply
        sleep delay
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
        # close without announcing it, as some proxies do
        if @drop
          sleep 0.05 # the client has already sent its next request
          break socket.close
        end
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      # the client closed the connection or refused the certificate
    end
  end

  def setup
    Fluent::Test.setup
    @requests = []
    stub_request(:post, URL).to_return do |request|
      @requests << request
      {:status => 200}
    end
  end

  def teardown
    if @server
      @server.close
      WebMock.enable!
    end
  end

  def driver(extra = '', base = CONFIG)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::SplunkHECOutput).configure(base + "\n" + extra)
  end

  def emit(d, records, tag: 'app.web.access', time: 123456)
    d.run(default_tag: tag) do
      # the array form is the one that accepts records which are not a Hash
      d.feed(records.map { |record| [time, record] })
    end
    d
  end

  def bodies
    @requests.map(&:body)
  end

  def events
    bodies.flat_map { |body| body.split("\n") }.map { |line| JSON.parse(line) }
  end

  def chunk(*records, tag: 'test')
    Chunk.new(records.map { |record| [tag, 123456, record] })
  end

  def start_server(*args, **options)
    WebMock.disable!
    @server = Server.new(*args, **options)
  end

  def server_config(protocol = 'http', host = '127.0.0.1')
    %[
      host #{host}
      protocol #{protocol}
      port #{@server.port}
      token #{TOKEN}
      event_host some_host
    ]
  end

  def test_reconnects_when_the_server_drops_a_reused_connection
    start_server(drop: true)
    d = driver('', server_config)

    5.times { d.instance.write(chunk({'n' => 1}, {'n' => 2}, {'n' => 3})) }

    assert_equal 15, @server.requests.size
  end

  def test_invalid_utf8_is_replaced
    d = driver('send_event_as_json true')

    d.instance.write(chunk({'message' => "x\xFF".b}, {'message' => 'ok'}))

    assert bodies.all?(&:valid_encoding?)
    assert_equal ["x\uFFFD", 'ok'], events.map { |e| e['event']['message'] }
  end

  def test_token_with_line_break_is_not_sent
    d = driver("token ${record['tk']}")

    emit(d, [{'tk' => "a\nb"}])

    assert_empty @requests
    assert_equal 1, d.error_events.size
  end

  def test_failed_events_are_not_emitted_when_the_chunk_has_to_be_retried
    stub_request(:post, URL).to_return(:status => 503)
    d = driver("index ${record['i']}")
    emitted = []
    d.instance.router.define_singleton_method(:emit_error_event) { |*args| emitted << args }

    assert_raise(Fluent::Plugin::SplunkHECOutputError) do
      d.instance.write(chunk({'n' => 1}, {'i' => 'main'}))
    end
    assert_empty emitted
  end

  # parameters

  def test_new_parameters_have_defaults
    plugin = driver.instance
    assert_equal '.', plugin.delimiter
    assert_equal 1_000_000, plugin.max_batch_bytes
    assert_equal 60, plugin.open_timeout
    assert_equal 60, plugin.read_timeout
    assert_nil plugin.ca_file
    assert_equal false, plugin.gzip
  end

  def test_new_parameters_can_be_set
    plugin = driver(<<~'CONF').instance
      delimiter _
      max_batch_bytes 2k
      open_timeout 5
      read_timeout 1m
      ca_file /tmp/ca.pem
      gzip true
    CONF
    assert_equal '_', plugin.delimiter
    assert_equal 2048, plugin.max_batch_bytes
    assert_equal 5, plugin.open_timeout
    assert_equal 60, plugin.read_timeout
    assert_equal '/tmp/ca.pem', plugin.ca_file
    assert_equal true, plugin.gzip
  end

  # 1. placeholders

  def test_tag_placeholder
    emit(driver('index ${tag}'), [{'m' => 1}])
    assert_equal 'app.web.access', events[0]['index']
  end

  def test_tag_parts_with_positive_and_negative_index_and_surrounding_text
    emit(driver('index pre-${tag_parts[0]}-${tag_parts[-1]}-post'), [{'m' => 1}])
    assert_equal 'pre-app-access-post', events[0]['index']
  end

  def test_record_placeholders_with_both_quote_styles_and_nesting
    conf = <<~'CONF'
      index ${record['a']}
      sourcetype ${record["k"]["ns"]}:${record['k']['pod']}
      event_host node-${record["host"]}
    CONF
    emit(driver(conf), [{'a' => 'idx', 'k' => {'ns' => 'n1', 'pod' => 'p1'}, 'host' => 'h1'}])
    assert_equal 'idx', events[0]['index']
    assert_equal 'n1:p1', events[0]['sourcetype']
    assert_equal 'node-h1', events[0]['host']
  end

  def test_time_placeholder_is_epoch_seconds
    emit(driver('index i-${time}'), [{'m' => 1}], time: Fluent::EventTime.new(123456, 789_000_000))
    assert_equal 'i-123456', events[0]['index']
  end

  def test_token_placeholder
    conf = <<~'CONF'
      host splunk.example.com
      protocol https
      port 8443
      token ${record['token']}
    CONF
    emit(driver('', conf), [{'token' => 'abc'}])
    assert_equal 'Splunk abc', @requests[0].headers['Authorization']
  end

  def test_source_is_not_expanded
    emit(driver('source ${tag}-${anything}'), [{'m' => 1}])
    assert_equal '${tag}-${anything}', events[0]['source']
  end

  def test_other_expressions_are_rejected_in_configure
    expressions = ['${tag.upcase}', '${record.to_s}', "${record['a'].to_s}", "${system('id')}", '${1+1}',
                   '${tag_parts}', '${tag_parts[x]}', '${record[a]}', 'ok-${tag}-${hostname}']
    accepted = []
    %w[index sourcetype event_host token].each do |param|
      expressions.each do |expression|
        conf = "host splunk.example.com\n#{param} #{expression}\n"
        conf << "token t\n" unless param == 'token'
        begin
          driver('', conf)
          accepted << "#{param} #{expression}"
        rescue Fluent::ConfigError
          # expected
        end
      end
    end
    assert_equal [], accepted
  end

  def test_record_value_containing_placeholder_is_not_evaluated
    Dir.mktmpdir do |dir|
      marker = File.join(dir, 'evaluated')
      value = "${File.write('#{marker}', 'x')}"
      conf = <<~'CONF'
        index ${record['v']}
        sourcetype ${record['v']}
        event_host ${record['v']}
        send_event_as_json true
      CONF
      emit(driver(conf), [{'v' => value}])
      assert_false File.exist?(marker)
      assert_equal value, events[0]['index']
      assert_equal value, events[0]['sourcetype']
      assert_equal value, events[0]['host']
      assert_equal value, events[0]['event']['v']
    end
  end

  def test_substituted_values_are_not_expanded_again
    conf = <<~'CONF'
      index ${record['v']}
      sourcetype ${record['v']}-${tag}
    CONF
    emit(driver(conf), [{'v' => "${tag} ${record['w']} \\0 \\1", 'w' => 'no'}])
    assert_equal "${tag} ${record['w']} \\0 \\1", events[0]['index']
    assert_equal "${tag} ${record['w']} \\0 \\1-app.web.access", events[0]['sourcetype']
  end

  def test_missing_record_field_goes_to_error_stream_and_others_are_sent
    d = emit(driver("index ${record['a']['b']}"),
             [{'a' => {'b' => 'one'}}, {'x' => 1}, {'a' => {}}, {'a' => 'text'}, {'a' => {'b' => 'two'}}])
    assert_equal ['one', 'two'], events.map { |e| e['index'] }
    assert_equal [{'x' => 1}, {'a' => {}}, {'a' => 'text'}], d.error_events.map { |e| e[2] }
  end

  def test_missing_tag_part_goes_to_error_stream
    d = emit(driver('index ${tag_parts[5]}'), [{'m' => 1}])
    assert_equal 1, d.error_events.size
    assert_equal 'app.web.access', d.error_events[0][0]
    assert_equal 0, @requests.size
  end

  def test_record_placeholder_on_non_hash_record_goes_to_error_stream
    d = emit(driver("index ${record['a']}"), ['plain a', 42])
    assert_equal 2, d.error_events.size
    assert_equal 0, @requests.size
  end

  # 2. delimiter

  def test_delimiter_splits_the_tag
    emit(driver("delimiter -\nindex ${tag_parts[1]}"), [{'m' => 1}], tag: 'a.b-c.d')
    assert_equal 'c.d', events[0]['index']
  end

  # 3. encoding

  NASTY = "q\"uote b\\ack\\slash new\nline\ttab \u0001 \u00e9 \u20ac </x> \\\" end\\"

  def test_default_event_is_the_record_as_json_string
    record = {'message' => NASTY, NASTY => {'list' => [1, 2.5, nil, true, NASTY]}}
    emit(driver, [record])
    assert_instance_of String, events[0]['event']
    assert_equal record, JSON.parse(events[0]['event'])
  end

  def test_send_event_as_json_sends_the_record_itself
    record = {'message' => NASTY, 'nested' => {'n' => 1}}
    emit(driver('send_event_as_json true'), [record])
    assert_equal record, events[0]['event']
  end

  def test_metadata_fields_are_escaped
    conf = <<~'CONF'
      source so"ur\ce
      index ${record['v']}
      sourcetype ${record['v']}
      event_host ${record['v']}
    CONF
    d = emit(driver(conf), [{'v' => NASTY}])
    assert_equal d.instance.source, events[0]['source']
    assert_equal NASTY, events[0]['index']
    assert_equal NASTY, events[0]['sourcetype']
    assert_equal NASTY, events[0]['host']
    assert_equal %w[event host index source sourcetype time], events[0].keys.sort
  end

  def test_non_hash_records
    [false, true].each do |as_json|
      @requests.clear
      emit(driver("send_event_as_json #{as_json}"), [42, "say \"hi\"\n\\o/"])
      assert_equal ['42', "say \"hi\"\n\\o/"], events.map { |e| e['event'] }, "send_event_as_json #{as_json}"
    end
  end

  def test_binary_strings_holding_utf8_bytes
    record = {'message' => "\xC2\xA92017 \"x\"".b, 'nested' => {'list' => ["\xE2\x82\xAC".b]}}
    expected = {'message' => "\u00a92017 \"x\"", 'nested' => {'list' => ["\u20ac"]}}

    emit(driver, [record, "\xC2\xA9".b])
    assert_equal expected, JSON.parse(events[0]['event'])
    assert_equal "\u00a9", events[1]['event']

    @requests.clear
    emit(driver('send_event_as_json true'), [record])
    assert_equal expected, events[0]['event']
  end

  # 4. sourcetype

  def test_sourcetype_default_is_the_tag
    emit(driver, [{'m' => 1}])
    assert_equal 'app.web.access', events[0]['sourcetype']
  end

  def test_sourcetype_literal_and_expanded
    emit(driver('sourcetype my:type'), [{'m' => 1}])
    emit(driver('sourcetype k:${tag_parts[1]}'), [{'m' => 1}])
    assert_equal ['my:type', 'k:web'], events.map { |e| e['sourcetype'] }
  end

  # 5. time

  def test_time_keeps_milliseconds
    {789_000_000 => 123456.789, 5_000_000 => 123456.005, 700_000_000 => 123456.7}.each do |nsec, expected|
      @requests.clear
      emit(driver, [{'m' => 1}], time: Fluent::EventTime.new(123456, nsec))
      assert_equal expected, events[0]['time']
    end
  end

  def test_time_without_milliseconds_is_an_integer
    [123456, Fluent::EventTime.new(123456, 0), Fluent::EventTime.new(123456, 400_000)].each do |time|
      @requests.clear
      emit(driver, [{'m' => 1}], time: time)
      assert_match(/"time"\s*:\s*123456\s*[,}]/, bodies[0])
    end
  end

  # 6. usejson false

  def test_raw_mode_time_and_event
    message = "a \"quoted\" \\ message\nsecond line"
    emit(driver('usejson false'), [{'time' => '2017-07-02 20:52:39.123', 'message' => message}])
    assert_equal '1499028759123', events[0]['time']
    assert_equal "2017-07-02 20:52:39.123 #{message}", events[0]['event']
  end

  def test_raw_mode_bad_records_go_to_error_stream
    bad = ['just a string', 42, {'message' => 'no time'}, {'time' => 'not a date', 'message' => 'x'},
           {'time' => 12, 'message' => 'x'}]
    good = {'time' => '2017-07-02 20:52:39', 'message' => 'ok'}
    d = emit(driver('usejson false'), bad + [good])
    assert_equal bad, d.error_events.map { |e| e[2] }
    assert_equal ['2017-07-02 20:52:39 ok'], events.map { |e| e['event'] }
  end

  # 7. batching

  def test_batch_is_one_request_with_newline_separated_events
    emit(driver('send_batched_events true'), [{'n' => 1}, {'n' => 2}, {'n' => 3}])
    assert_equal 1, @requests.size
    assert_equal [1, 2, 3], events.map { |e| JSON.parse(e['event'])['n'] }
  end

  def test_batches_are_grouped_by_expanded_token
    conf = <<~'CONF'
      host splunk.example.com
      protocol https
      port 8443
      token ${record['t']}
      send_batched_events true
      send_event_as_json true
    CONF
    emit(driver('', conf), [{'t' => 'A', 'n' => 1}, {'t' => 'B', 'n' => 2}, {'t' => 'A', 'n' => 3}])
    sent = @requests.map do |r|
      [r.headers['Authorization'], r.body.split("\n").map { |l| JSON.parse(l)['event']['n'] }]
    end
    assert_equal [['Splunk A', [1, 3]], ['Splunk B', [2]]], sent.sort
  end

  def test_batch_is_split_at_max_batch_bytes
    records = (1..5).map { |n| {'n' => n, 'pad' => 'x' * 100} }
    emit(driver('send_batched_events true'), records.take(1))
    size = bodies[0].chomp.bytesize
    @requests.clear

    limit = 2 * size + 10
    emit(driver("send_batched_events true\nmax_batch_bytes #{limit}"), records)
    assert_equal [2, 2, 1], bodies.map { |b| b.split("\n").size }
    assert_true bodies.all? { |b| b.bytesize <= limit }
    assert_equal [1, 2, 3, 4, 5], events.map { |e| JSON.parse(e['event'])['n'] }
  end

  def test_batch_limit_counts_bytes_not_characters
    records = (1..2).map { {'pad' => "\u20ac" * 100} }
    emit(driver('send_batched_events true'), records.take(1))
    line = bodies[0].chomp
    @requests.clear

    # two events fit by character count but not by byte count
    emit(driver("send_batched_events true\nmax_batch_bytes #{2 * line.length + 10}"), records)
    assert_equal 2, @requests.size
  end

  def test_event_larger_than_max_batch_bytes_is_sent_alone
    records = [{'n' => 1}, {'n' => 2, 'pad' => 'x' * 2000}, {'n' => 3}]
    emit(driver("send_batched_events true\nmax_batch_bytes 1000"), records)
    assert_equal [[1], [2], [3]],
                 bodies.map { |b| b.split("\n").map { |l| JSON.parse(JSON.parse(l)['event'])['n'] } }
  end

  def test_no_request_when_nothing_to_send
    [false, true].each do |batched|
      d = emit(driver("send_batched_events #{batched}\nindex ${record['missing']}"), [{'m' => 1}])
      assert_equal 1, d.error_events.size
      driver("send_batched_events #{batched}").instance.write(chunk)
      assert_equal 0, @requests.size, "send_batched_events #{batched}"
    end
  end

  # 8. connections, TLS, timeouts, gzip

  def test_one_connection_is_reused_for_a_chunk
    start_server
    plugin = driver('', server_config).instance
    plugin.write(chunk({'n' => 1}, {'n' => 2}, {'n' => 3}))
    assert_equal 3, @server.requests.size
    assert_equal 1, @server.connections
    plugin.write(chunk({'n' => 4}, {'n' => 5}))
    assert_equal 5, @server.requests.size
    assert_equal 2, @server.connections
  end

  def test_concurrent_writes_do_not_share_state
    start_server(delay: 0.005)
    plugin = driver('', server_config).instance
    threads = (0...4).map do |t|
      Thread.new { plugin.write(chunk(*(0...20).map { |n| {'id' => "#{t}-#{n}"} })) }
    end
    threads.each(&:join)

    ids = @server.requests.map { |r| JSON.parse(JSON.parse(r[:body])['event'])['id'] }
    assert_equal (0...4).to_a.product((0...20).to_a).map { |t, n| "#{t}-#{n}" }.sort, ids.sort
    assert_equal 4, @server.connections
    per_connection = @server.requests.group_by { |r| r[:connection] }.values.map do |requests|
      requests.map { |r| JSON.parse(JSON.parse(r[:body])['event'])['id'].split('-').first }.uniq.size
    end
    assert_equal [1, 1, 1, 1], per_connection
  end

  def test_several_flush_threads_deliver_every_event_once
    start_server(delay: 0.005)
    d = driver(%[
      <buffer>
        flush_mode immediate
        flush_thread_count 4
        flush_thread_burst_interval 0.01
        chunk_limit_records 5
      </buffer>
    ], server_config)
    d.end_if { @server.requests.size >= 40 }
    d.run(default_tag: 'test', timeout: 10) do
      40.times { |n| d.feed({'n' => n}) }
    end
    sent = @server.requests.map { |r| JSON.parse(JSON.parse(r[:body])['event'])['n'] }
    assert_equal (0...40).to_a, sent.sort
  end

  def test_gzip
    emit(driver("gzip true\nsend_batched_events true"), [{'n' => 1}, {'n' => 2}])
    assert_equal 'gzip', @requests[0].headers['Content-Encoding']
    text = Zlib::GzipReader.new(StringIO.new(@requests[0].body.b)).read
    assert_equal 2, text.split("\n").map { |l| JSON.parse(l) }.size
  end

  def test_no_content_encoding_without_gzip
    emit(driver, [{'n' => 1}])
    assert_nil @requests[0].headers['Content-Encoding']
    assert_equal 1, events.size
  end

  def test_ca_file_is_used_to_verify_the_server
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    factory = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(factory.create_extension('basicConstraints', 'CA:TRUE', true))
    cert.add_extension(factory.create_extension('subjectAltName', 'DNS:localhost'))
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    start_server(context)

    Dir.mktmpdir do |dir|
      ca = File.join(dir, 'ca.pem')
      File.write(ca, cert.to_pem)

      assert_raise(OpenSSL::SSL::SSLError) do
        driver('', server_config('https', 'localhost')).instance.write(chunk({'n' => 1}))
      end
      assert_equal 0, @server.requests.size

      driver("ca_file #{ca}", server_config('https', 'localhost')).instance.write(chunk({'n' => 1}))
      assert_equal 1, @server.requests.size
    end
  end

  def test_read_timeout
    start_server(reply: false)
    plugin = driver('read_timeout 1', server_config).instance
    started = Time.now
    assert_raise(Net::ReadTimeout) { plugin.write(chunk({'n' => 1})) }
    assert_operator Time.now - started, :<, 10
  end

  # 9. HTTP errors

  # batched by default: only there a 400 reaches the caller
  def write_with_response(status, body, extra = 'send_batched_events true')
    stub_request(:post, URL).to_return(:status => status, :body => body)
    driver(extra).instance.write(chunk({'m' => 1}))
    nil
  rescue => e
    e
  end

  def test_400_and_413_are_unrecoverable
    [400, 413].each do |status|
      error = write_with_response(status, '{"text":"Invalid data format","code":6}')
      assert_kind_of Fluent::UnrecoverableError, error
      assert_include error.message, status.to_s
      assert_include error.message, 'Invalid data format'
    end
  end

  def test_unbatched_rejected_event_goes_to_error_stream_and_others_are_sent
    [400, 413].each do |status|
      sent = []
      stub_request(:post, URL).to_return do |request|
        sent << request.body
        {:status => request.body.include?('bad') ? status : 200}
      end
      d = driver

      emit(d, [{'m' => 'one'}, {'m' => 'bad'}, {'m' => 'three'}])

      assert_equal 3, sent.size
      assert_equal [{'m' => 'bad'}], d.error_events.map { |_, _, record| record }
    end
  end

  def test_other_statuses_are_retried
    [201, 401, 403, 404, 429, 500, 503].each do |status|
      error = write_with_response(status, '{"text":"nope","code":1}')
      assert_instance_of Fluent::Plugin::SplunkHECOutputError, error, "status #{status}"
      assert_not_kind_of Fluent::UnrecoverableError, error
      assert_include error.message, status.to_s
    end
  end

  def test_non_json_error_bodies
    ['<html>Bad Gateway</html>', '', '[1]', '"text"', 'null'].each do |body|
      error = write_with_response(502, body)
      assert_instance_of Fluent::Plugin::SplunkHECOutputError, error, "body #{body.inspect}"
      assert_include error.message, '502'

      error = write_with_response(400, body)
      assert_kind_of Fluent::UnrecoverableError, error, "body #{body.inspect}"
      assert_include error.message, '400'
    end
  end

  def test_rejected_chunk_goes_to_secondary
    stub_request(:post, URL).to_return(:status => 400, :body => 'bad')
    Dir.mktmpdir do |dir|
      d = driver(%[
        send_batched_events true
        <secondary>
          @type secondary_file
          directory #{dir}
        </secondary>
      ])
      emit(d, [{'m' => 'kept-in-secondary'}])
      written = Dir.glob(File.join(dir, '**', '*')).select { |f| File.file?(f) }
      assert_true written.any? { |f| File.binread(f).include?('kept-in-secondary') }
    end
  end

  # 10. logging

  def test_token_and_event_bodies_are_never_logged
    [200, 400, 503].each do |status|
      stub_request(:post, URL).to_return(:status => status, :body => '{"text":"x","code":1}')
      d = driver("@log_level trace")
      begin
        emit(d, [{'m' => 'PRIVATE-BODY'}])
      rescue Fluent::Plugin::SplunkHECOutputError
        # the test driver re-raises retryable errors
      end
      logs = d.logs.join
      assert_not_include logs, TOKEN, "status #{status}"
      assert_not_include logs, 'PRIVATE-BODY', "status #{status}"
    end
  end

  def test_nothing_is_written_to_the_http_debug_output
    start_server
    d = driver('@log_level trace', server_config)
    emit(d, [{'m' => 'PRIVATE-BODY'}])
    logs = d.logs.join
    assert_not_include logs, TOKEN
    assert_not_include logs, 'PRIVATE-BODY'
    assert_equal 1, @server.requests.size
  end

  # 11. event_host default

  def test_event_host_defaults_to_the_hostname
    d = driver('', "token t\n")
    assert_equal Socket.gethostname, d.instance.event_host
  end

  def test_event_host_is_unknown_when_the_hostname_cannot_be_read
    original = Socket.method(:gethostname)
    verbose, $VERBOSE = $VERBOSE, nil
    begin
      Socket.define_singleton_method(:gethostname) { raise SocketError, 'no hostname' }
      assert_equal 'unknown', driver('', "token t\n").instance.event_host
    ensure
      Socket.define_singleton_method(:gethostname, original)
      $VERBOSE = verbose
    end
  end
end
