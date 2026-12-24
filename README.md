# fluent-plugin-splunkhec

[Fluentd](https://www.fluentd.org) output plugin that sends events to the Splunk HTTP Event Collector (HEC).

This repository is a fork of [cmeerbeek/fluent-plugin-splunkhec](https://github.com/cmeerbeek/fluent-plugin-splunkhec) by Coen Meerbeek.

## Requirements

- Fluentd 1.x, from 1.15.1 (tested up to 1.20.1)
- yajl-ruby 1.4.3 or later
- A Splunk HEC token allowed to write to the target index

The test suite passes with these versions. Bundler picks the newest Fluentd that each Ruby supports.

| Ruby | Fluentd |
| --- | --- |
| 2.6 | 1.16.10 |
| 2.7, 3.0 | 1.18.0 |
| 3.1 | 1.15.1, 1.18.0 |
| 3.2 | 1.19.4 |
| 3.3, 3.4, 4.0 | 1.20.1 |

## Installation

The `fluent-plugin-splunkhec` gem on rubygems.org is built from the original project. To install this fork, build it from source:

```bash
git clone https://github.com/marcogomiero/fluent-plugin-splunkhec.git
cd fluent-plugin-splunkhec
gem build fluent-plugin-splunkhec.gemspec
fluent-gem install ./fluent-plugin-splunkhec-3.0.gem
```

## Quick start

```config
<match app.**>
  @type splunkhec
  host splunk.example.com
  port 8088
  protocol https
  token 00000000-0000-0000-0000-000000000000
  index main
  send_batched_events true
</match>
```

## Examples

### HTTPS with a file buffer

Batches are compressed and buffered on disk, so they survive a restart. The token is read from the environment. Chunks rejected by the HEC go to `<secondary>`, events the plugin can't process go to `@ERROR`.

```config
<match app.**>
  @type splunkhec
  host splunk.example.com
  port 8088
  protocol https
  ca_file /etc/fluent/ssl/splunk-ca.pem
  token "#{ENV['SPLUNK_HEC_TOKEN']}"
  index main
  send_event_as_json true
  send_batched_events true
  gzip true
  <buffer>
    @type file
    path /var/log/fluent/buffer/splunkhec
    chunk_limit_size 8m
    total_limit_size 2g
    flush_interval 5s
    flush_thread_count 4
    retry_forever true
    retry_max_interval 60s
    overflow_action block
  </buffer>
  <secondary>
    @type secondary_file
    directory /var/log/fluent/splunkhec-rejected
  </secondary>
</match>

<label @ERROR>
  <match **>
    @type file
    path /var/log/fluent/splunkhec-error
  </match>
</label>
```

### Kubernetes

Index and sourcetype come from the Kubernetes metadata of each record. The `record_transformer` filter sets `unknown` when a field is missing. The token must be allowed to write to every resulting index, `k8s_unknown` included.

```config
<filter kube.**>
  @type record_transformer
  enable_ruby true
  <record>
    k8s_namespace ${record.dig("kubernetes", "namespace_name") || "unknown"}
    k8s_container ${record.dig("kubernetes", "container_name") || "unknown"}
  </record>
</filter>

<match kube.**>
  @type splunkhec
  host splunk.example.com
  port 8088
  protocol https
  token "#{ENV['SPLUNK_HEC_TOKEN']}"
  index k8s_${record['k8s_namespace']}
  sourcetype kube:${record['k8s_container']}
  send_event_as_json true
  send_batched_events true
</match>
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `host` | `localhost` | Host of the HEC (heavy forwarder, single instance or load balancer) |
| `port` | `8088` | HEC port |
| `protocol` | `http` | `http` or `https`. With `https` the server certificate is verified |
| `token` | required | HEC token. Placeholders allowed |
| `index` | `main` | Splunk index. Placeholders allowed |
| `sourcetype` | `tag` | Splunk sourcetype. `tag` means the event tag. Placeholders allowed |
| `source` | `fluentd` | Splunk source, used as written |
| `event_host` | local hostname | Splunk host field, `unknown` if the hostname can't be read. Placeholders allowed |
| `send_event_as_json` | `false` | `false` sends the record as a JSON string, `true` sends it as a JSON object |
| `usejson` | `true` | Set to `false` to take time and text from the record, see [Raw mode](#raw-mode) |
| `send_batched_events` | `false` | Send several events per request |
| `max_batch_bytes` | `1000000` | Maximum size of a batched request body, before compression |
| `delimiter` | `.` | Separator used to split the tag for `${tag_parts[N]}` |
| `open_timeout` | `60` | Seconds to wait for the connection to open |
| `read_timeout` | `60` | Seconds to wait for the response |
| `ca_file` | not set | CA certificate file used to verify the HEC certificate |
| `gzip` | `false` | Compress request bodies and set `Content-Encoding: gzip` |

The `<buffer>` section takes the standard Fluentd buffer parameters. The default buffer type is `memory`.

## Placeholders

`index`, `sourcetype`, `event_host` and `token` accept these placeholders:

| Placeholder | Value |
| --- | --- |
| `${tag}` | The event tag |
| `${tag_parts[N]}` | Part N of the tag split by `delimiter`, starting at 0. A negative N counts from the end |
| `${record['key']}` | A field of the record |
| `${record["a"]["b"]}` | A nested field of the record |
| `${time}` | The event time in epoch seconds, as an integer |

A value can hold text and several placeholders. With the tag `kube.payments`:

```config
index k8s_${tag_parts[1]}                                  # k8s_payments
sourcetype ${record["kubernetes"]["container_name"]}:log
```

Any other `${...}` expression is a configuration error. Substituted values are not expanded again. When a placeholder points to a missing field or tag part, that event goes to the `@ERROR` label and the other events are sent.

## Batching

With `send_batched_events true` the events of a chunk are grouped by token and sent with one request per group. A group larger than `max_batch_bytes` is split, and a single event larger than the limit is sent on its own. Keep the value within the `max_content_length` setting of the HEC.

All requests of a chunk use the same HTTP connection. If the server has closed it, the request is sent again on a new one.

## Event format

Event time is sent with millisecond precision: an integer when the millisecond part is 0, otherwise a number with up to three decimals. Invalid UTF-8 bytes are replaced with U+FFFD.

### Raw mode

With `usejson false` the record needs a parsable `time` field. The event is the record time followed by the `message` field, and the Splunk timestamp is taken from `time`, in milliseconds. Records without a parsable time go to the `@ERROR` label.

## Error handling

| Response | `send_batched_events false` | `send_batched_events true` |
| --- | --- | --- |
| 200 | Success | Success |
| 400, 413 | The event goes to the `@ERROR` label, the other events are sent | The chunk goes to `<secondary>` or the backup directory, without retries |
| Other status or network error | The chunk is retried as set in `<buffer>` | The chunk is retried as set in `<buffer>` |

Events sent to `@ERROR` can be kept like this:

```config
<label @ERROR>
  <match **>
    @type file
    path /var/log/fluent/splunkhec-error
  </match>
</label>
```

## Development

```bash
bundle install
bundle exec rake test
```

## License

[MIT](LICENSE), copyright (c) Coen Meerbeek.
