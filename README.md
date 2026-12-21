# beamtalk-yaml

YAML parsing and generation library for [Beamtalk](https://beamtalk.dev).

Built on [yamerl](https://github.com/yakaz/yamerl) (pure Erlang, no NIFs).

## Installation

Add the dependency to your `beamtalk.toml`:

```toml
[dependencies]
yaml = "0.1.0"
```

Then run:

```bash
beamtalk build
```

## Usage

### Parsing

```beamtalk
(Yaml parse: "answer: 42") unwrap           // => #{"answer" => 42}
(Yaml parse: "[1, 2, 3]") unwrap            // => #(1, 2, 3)
(Yaml parse: "null") unwrap                 // => nil
```

### Multi-document parsing

`\n` inside a `"..."` literal is not a newline escape in Beamtalk — build a
real newline with `$\n asString` (see below) to separate documents with `---`.

```beamtalk
nl := $\n asString
(Yaml parseAll: "42" ++ nl ++ "---" ++ nl ++ "43") unwrap   // => #(42, 43)
```

### Generation

```beamtalk
Yaml generate: #{"name" => "Ada"}           // => {"name": "Ada"}
Yaml generate: #(1, 2, 3)                   // => [1, 2, 3]
Yaml generate: nil                          // => null
```

### File parsing

```beamtalk
(Yaml parseFile: "config.yaml") unwrap
```

### Limits

yamerl loops forever on some malformed text (`a: [:`), and nested aliases can
expand a few hundred bytes to gigabytes. Each parse therefore runs in a process
of its own with a time limit and a heap limit. `parse:options:`,
`parseAll:options:` and `parseFile:options:` set them for one call:

```beamtalk
(Yaml parse: text options: #{#timeout => 5000, #maxHeapWords => 100000000}) unwrap
```

| Option          | Meaning                                  |
|-----------------|------------------------------------------|
| `#timeout`      | Time limit in milliseconds               |
| `#maxHeapWords` | Heap the parse may hold, in 8-byte words |

By default the time limit is 2000 ms plus 1 ms per KB of text, and the heap limit is 64 words per byte of text, but at least 64 million words (about 512 MB) and at most 256 million (about 2 GB).
Pass the options to hold untrusted text to tighter limits, or when a valid document answers `timeout` or `memory_limit` (a slow or busy machine, or a file of many megabytes).

A parse that passes a limit answers a `Result error:` whose `kind` is `timeout`
or `memory_limit`, unlike invalid YAML (`parse_error`). Raise the limit named in
the error to read such a document. An unknown option, or a value that is not a positive Integer, raises. A
value beyond what the runtime accepts (a timeout of more than about 49 days, or
a heap of fewer than 1000 words) is moved to the nearest one it does.

Text of up to 64 KiB with no final line break is parsed twice (once with a line
break added, to reject unfinished input at once), and both count towards
`#timeout`.

## Type Mapping

| YAML          | Beamtalk     |
|---------------|--------------|
| mapping       | Dictionary   |
| sequence      | List         |
| string        | String       |
| integer       | Integer      |
| float         | Float        |
| true/false    | Boolean      |
| null/~        | nil          |

## Classes

| Class | Description |
|-------|-------------|
| `Yaml` | Class methods for parsing and generating YAML strings |

## Conformance

beamtalk-yaml runs the official [yaml-test-suite](https://github.com/yaml/yaml-test-suite)
in CI: **323 of 402 cases pass (80%)**, and **none returns a silent wrong value**. A case
passes when valid input parses to the suite's expected JSON and invalid input is rejected
with a `Result error:`. The other 79 cases are listed with their outcome in
[known-failures.txt](test/yaml-test-suite/known-failures.txt), grouped by YAML feature. CI
compares every case's outcome with that list: it fails if a passing case regresses, if a
listed case changes outcome or starts passing, and on any wrong value.

Parsing is done by [yamerl](https://github.com/yakaz/yamerl), which gets a few constructs
wrong without reporting an error. `Yaml` corrects the ones it can recognise from yamerl's
output (an alias to an empty anchor, `a: &x` then `b: *x`, is `nil`; the stream `-` is
`#(nil)`). It also works around yamerl attaching the anchor of a flow collection to the next
scalar (`a: &x [1, 2]` then `b: *x` is `#(1, 2)`). For the others it raises an `unsupported_construct` error (`e kind`) whose
`details` name the `feature`, instead of returning a wrong value:

- a folded block scalar (`>`) with a more-indented line directly before a regular line
- a block scalar ending in a line of only whitespace with no line break after it
- an escaped tab (`\<TAB>`) at the end of a line in a double-quoted scalar
- a tab before a top-level flow collection
- a tab on an otherwise blank line before a document marker
- an anchor on a flow collection that cannot be placed (a `%YAML 1.1` document using a
  non-ASCII line break)

### Known gaps

- yamerl accepts 42 invalid inputs (for example invalid escapes, multi-line implicit keys,
  and some malformed flow collections) and rejects 28 valid ones: tag handles and
  directives (`%TAG`, `!!set`, `!!omap`, `!!binary`), anchors on empty nodes, and explicit
  or empty keys.
- An alias to an anchor on an empty block node can answer a later node instead of null
  (`a: &x`, `b: 1`, `c: *x` gives `c => "b"`). No suite case covers it.
- The constructs above raise an error instead of parsing.
- YAML tags other than the core schema and anchors with custom tags are not supported.

## Development

```bash
just build    # Build the package
just test     # Run tests
just fmt      # Check formatting
just ci       # Full CI check (fmt + lint + build + test)
```

## License

Apache-2.0 -- Copyright 2026 James Casey
