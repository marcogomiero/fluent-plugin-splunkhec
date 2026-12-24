## 3.0

### Fixed

- Duplicated events: the msgpack buffer was never cleared, so each event was stored again with all the previous ones
- Code execution through `eval` in parameter expansion, including on values read from log records
- Invalid JSON with quotes, and altered content with backslashes and newlines
- `sourcetype` placeholders were expanded and then discarded
- Dynamic tokens were not expanded with batching
- `tag_parts` split the tag on whitespace
- Event time lost its milliseconds
- A non-JSON error response raised a parse error that hid the HTTP status

### Changed

- Placeholders are limited to `${tag}`, `${tag_parts[N]}`, `${record['key']}` (also nested) and `${time}`. Other expressions are a configuration error
- `${tag_parts[0]}` is the first part of the tag. It used to be the whole tag, which is now `${tag}`
- Batched events are grouped by token and split by size, and no request is sent for an empty batch
- One HTTP connection is reused for all requests of a chunk, and a request is sent again if the server has closed it
- HTTP 400 and 413 are not retried: without batching the rejected event goes to the error stream, with batching the chunk is unrecoverable
- Invalid UTF-8 bytes are replaced with U+FFFD
- With `usejson false`, records without a parsable time go to the error stream
- The plugin no longer writes tokens and event bodies to its debug log
- The default `event_host` is read with `Socket.gethostname`
- Compatible with Ruby 2.6 to 4.0 and Fluentd 1.15.1 to 1.20.1. CI runs on each Ruby version of that range
- The CI workflow can be started by hand from the Actions tab
- CI uses `actions/checkout@v7`, which runs on Node.js 24

### Added

- Parameters `delimiter`, `max_batch_bytes`, `open_timeout`, `read_timeout`, `ca_file` and `gzip`
- Tests for placeholders, encoding, batching, connections and error handling
- README examples for HTTPS with a file buffer and for Kubernetes

## 2.3

Updated dependencies to solve security issues

## 2.2

Replaced deprecated packet statement

## 2.1

Replaced yajl/json_ge for regular yajl

## 2.0

Migrate to use FluentD v1 API. It doesn't support backwards compatibility.

## 1.9

Reverted source and sourcetpye settings. They now reflect the README.

## 1.8

- Add expand function used in ES plugin an get variables from kubernetes tags in fluent.conf

## 1.7

- Fixed HTTP request (removed verify none)
- udpated testscript
- implemented travis.yml

## 1.6

- changed tag from sourcetype to source
- improved ruby net HTTP implementation

## 1.5

- changed yajl dependency to yajl-ruby 1.3.0 or above
- fixed typo in readme

## 1.4

Fixed undefined conversion error from ASCII-8BIT to UTF-8 by swapping json gem for yajl as used by fluentd

## 1.3

In case of error in the connection exception is raised and fluent will retry.

## 1.2

- Improved unit test coverage
- Removed superfluous instance variables
- Added feature send_batched_events
- Rescue hosts that do not have hostname command installed.

## 1.1

- Added send_event_as_json parameter to sent real json
- Added usejson parameter to have the option to sent raw data with time included
- Removed required from parameter definition

## 1.0.1

Fixed config parameters used in Splunk URI.

## 1.0.0

Added all Splunk HTTP Event Collector field options.

## 0.9.1

Replaced RestClient for net/http.

## 0.9.0

First version
