# Changelog

## Unreleased

### Added

- `Yaml parse:options:`, `parseAll:options:` and `parseFile:options:`, with the
  options `#timeout` (milliseconds) and `#maxHeapWords`. By default the time
  limit is 2000 ms plus 1 ms per KB of text, and the heap limit 64 words per
  byte, from 64000000 to 256000000.

### Fixed

- Parsing is bounded in memory as well as time, including building the value, so
  nested aliases can no longer exhaust the node's memory. Passing a limit answers
  an error of kind `timeout` or `memory_limit` instead of `parse_error`.
- Unfinished input with no final line break (`a: [:`) answers its syntax error at
  once instead of after the time limit. A truncated `%YAML` directive with no
  line break is now an error, as it already was with one.
- A large document parses faster: the worker no longer copies the tree it is
  building over and over in garbage collection.
- An alias to an anchor on an empty node (`a: &x`, `b: 1`, `c: *x`) is `nil`
  instead of a later node's value.
