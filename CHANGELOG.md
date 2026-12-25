# Changelog

## 0.3.0

It works on Beamtalk 0.9.0 and 0.10.0, so it sets no `min-beamtalk`. Running
this package's own property tests needs 0.10.0.

### Changed

- **Breaking: text that was silently read wrongly now raises** an
  `unsupported_construct` error naming the `feature`, such as a tab before a
  top-level flow collection. The README lists the constructs.
- **Breaking: every parse has a time and a memory limit.** Passing one answers an
  error of kind `timeout` or `memory_limit` instead of `parse_error`, so that
  unfinished input and nested aliases can no longer hang or exhaust the node. A
  very large document may need higher limits (see `#timeout` and
  `#maxHeapWords` below).
- The `#path` in the details of a `parseFile:` error for an unreadable file is a
  String, so it compares equal to the path you gave. It was a Binary.

### Added

- `Yaml parse:options:`, `parseAll:options:` and `parseFile:options:`, with the
  options `#timeout` (milliseconds) and `#maxHeapWords`. By default the time
  limit is 2000 ms plus 1 ms per KB of text, and the heap limit 64 words per
  byte, from 64000000 to 256000000.
- The option `#uniqueKeys => true` makes a repeated mapping key an error of kind
  `duplicate_key`, listing each repeat with its line and column. By default the
  last value still wins.
- The option `#orderedMappings => true` answers every mapping as a `YamlMapping`,
  which keeps its keys in file order. By default a mapping is still a Dictionary.
- A `parse_error` for YAML text has `line` and `message` details (and `column`
  when known), and its hint starts with the line and message. This includes text
  the parser crashes on.

### Fixed

- An anchor on a flow collection is attached to it: `a: &x [1, 2]` then `b: *x`
  is `#(1, 2)`. `b` was a later value, with no error.
- The stream `-` is `#(nil)`.
- The `type_error` that `generate:` or `prettyPrint:` raises for a value with no
  YAML form, or an `asYaml` cycle, names that selector.
- An empty value before a less indented key no longer fails to parse, as in
  `a:`, `  - &x`, `b: 1` or `a:`, `  - {x: }`, `b: 1`. The shapes that still
  fail there (`{x}`, `- !!str`) say to write the value out.
- Unfinished input with no final line break (`a: [:`) answers its syntax error at
  once instead of after the time limit. A truncated `%YAML` directive with no
  line break is now an error, as it already was with one.
- A large document parses faster: the worker no longer copies the tree it is
  building over and over in garbage collection.
- Long lines and large flow collections parse in time proportional to their size
  instead of its square: 57 KB of minified JSON on one line took about 3 s, more
  than the default time limit, and now takes about 0.04 s.
- An alias to an anchor on an empty node (`a: &x`, `b: 1`, `c: *x`) is `nil`
  instead of a later node's value.
