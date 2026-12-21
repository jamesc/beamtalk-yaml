# Changelog

## Unreleased

### Added

- `Yaml parse:options:`, `parseAll:options:` and `parseFile:options:`, with the
  options `#timeout` (milliseconds, default 2000) and `#maxHeapWords` (default
  20000000).

### Fixed

- Parsing is bounded in memory as well as time, including building the value, so
  nested aliases can no longer exhaust the node's memory. Passing a limit answers
  an error of kind `timeout` or `memory_limit` instead of `parse_error`. A large
  valid document that needs more than the default heap now has to pass
  `#maxHeapWords`.
- Unfinished input with no final line break (`a: [:`) answers its syntax error at
  once instead of after the time limit. A truncated `%YAML` directive with no
  line break is now an error, as it already was with one.
