# beamtalk-yaml

YAML parsing and generation library for [Beamtalk](https://beamtalk.dev).

Built on [yamerl](https://github.com/yakaz/yamerl) (pure Erlang, no NIFs).

## Installation

Add the dependency to your `beamtalk.toml`:

```toml
[dependencies]
yaml = "0.2.1"
```

Then run:

```bash
beamtalk build
```

The parse methods (`parse:`, `parseAll:`, `parseFile:` and their `options:` forms) return a
`Result`: `(Yaml parse: text) unwrap` as used below raises if the text is invalid, so use
`match:` with `Result ok:` / `Result error:` arms (as in [Duplicate keys](#duplicate-keys))
where the input is not known to be good. `generate:` and `prettyPrint:` return a String.

## Usage

### Parsing

```beamtalk
(Yaml parse: "answer: 42") unwrap           // => #{"answer" => 42}
(Yaml parse: "[1, 2, 3]") unwrap            // => #(1, 2, 3)
(Yaml parse: "null") unwrap                 // => nil
```

### Multi-document parsing

```beamtalk
(Yaml parseAll: "42\n---\n43") unwrap   // => #(42, 43)
```

`parse:` and `parseFile:` read only the first document of a multi-document text; `parseAll:` reads all of them.

### Generation

`generate:` writes flow style and `prettyPrint:` writes block style. Both answer a String
(not a `Result`).

```beamtalk
Yaml generate: #{"name" => "Ada"}           // => {"name": "Ada"}
Yaml generate: #(1, 2, 3)                   // => [1, 2, 3]
Yaml generate: nil                          // => null
Yaml prettyPrint: #{"name" => "Ada"}        // => "name": "Ada"
```

A class of your own controls its YAML form by implementing `asYaml`, which answers a
Dictionary, List or other YAML-representable value. Such a class conforms to the
`YamlRepresentable` protocol, and `generate:` and `prettyPrint:` call `asYaml` on it, also
when it is nested in another value:

```beamtalk
Value subclass: User
  field: fullName = ""

  asYaml => #{"full_name" => self.fullName}
```

### File parsing

```beamtalk
(Yaml parseFile: "config.yaml") unwrap
```

A file that cannot be read answers a `Result error:` of `kind` `parse_error`, whose details hold the `#path` (a String) and the file system `#reason`.

### Limits

> Not in release 0.2.1 yet: the `options:` methods and the limits below are only in the
> development version.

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

The other options are described under [Duplicate keys](#duplicate-keys) and [Key order](#key-order).

By default the time limit is 2000 ms plus 1 ms per KB of text, and the heap limit is 64 words per byte of text, but at least 64 million words (about 512 MB) and at most 256 million (about 2 GB).
Pass the options to hold untrusted text to tighter limits, or when a valid document answers `timeout` or `memory_limit` (a slow or busy machine, or a file of many megabytes).

A parse that passes a limit answers a `Result error:` whose `kind` is `timeout`
or `memory_limit`, unlike invalid YAML (`parse_error`). Raise the limit named in
the error to read such a document. An unknown option, or a value of the wrong type, raises. A
value beyond what the runtime accepts (a timeout of more than about 49 days, or
a heap of fewer than 1000 words) is moved to the nearest one it does.

Text of up to 64 KiB with no final line break is parsed twice (once with a line
break added, to reject unfinished input at once), and both count towards
`#timeout`.

Parsing time grows in step with the text, for long lines and large flow collections (minified JSON) too.
Two kinds of text are still slow beyond a few tens of KB in flow style, and may answer `timeout`: invalid text, and
text using a flow collection of more than 1024 characters as a mapping key, which YAML allows only after a `? `.

### Duplicate keys

> Not in release 0.2.1 yet: `#uniqueKeys` is only in the development version.

YAML requires the keys of a mapping to be unique. For compatibility, parsing
accepts a repeated key and keeps its last value. Ask for the check with
`#uniqueKeys => true`, in the same options:

```beamtalk
(Yaml parse: "a: 1\na: 2\n" options: #{#uniqueKeys => true}) match: [
  Result ok: value -> value;
  Result error: e -> e details at: #duplicates
]
// => #(#{#key => "a", #line => 2, #column => 1})
```

The error's `kind` is `duplicate_key`. Its details hold every repeat in the text,
in order, under `#duplicates`, and the first one's `#key`, `#line` and `#column`.
When the text also fails to parse, that error carries the `#duplicates` found
before the failure. `#key` stops at the first `=` or `:`, so that a value written
into a key by mistake (`TOKEN=abc`) is not printed. Keys are the same when they
read as the same value (`a` and `"a"`, `1` and `0x1`, but not `1` and `"1"`).
Keys that are lists or mappings are not compared.

### Key order

> Not in release 0.2.1 yet: `#orderedMappings` and `YamlMapping` are only in the development version.

A Dictionary has no order. With `#orderedMappings => true`, every mapping at
every depth is a `YamlMapping`, which keeps its keys in file order:

```beamtalk
m := (Yaml parse: "b: 1\na: 2\n" options: #{#orderedMappings => true}) unwrap
m keys            // => #("b", "a")
m at: "a"         // => 2
```

`YamlMapping` reads like a Dictionary (`at:`, `at:ifAbsent:`, `includesKey:`,
`keys`, `values`, `size`, `isEmpty`, `do:`, `keysAndValuesDo:`), and
`asDictionary` converts it and every mapping inside it. It is its own class, so
a mapping can be told from a sequence, and `{}` from `[]`.

- Two are equal only with the same entries in the same order. One is never equal
  to a Dictionary.
- A repeated key (without `#uniqueKeys`) keeps the place of its first entry and
  the value of its last.
- A block that writes a local variable fails when passed to its
  `keysAndValuesDo:`; loop over `keys` instead, or use `do:` for the values.
- `generate:` and `prettyPrint:` write its entries, but not their order.

### Errors

Text that does not parse answers an error of `kind` `parse_error` whose details
hold `#line` (the first line is 1), `#message` (a String) and, when known,
`#column`. This includes unknown aliases and tags. For some malformed input
(a tab before the first key, a control character) the parser itself crashes;
the line is then the one it had reached. Details also hold yamerl's own
`#reason`, which may quote the text.

### Empty documents

`parse:` answers nil both for text with no document and for a null one.
`parseAll:` tells them apart: `#()` for empty or comment-only text, `#(nil)` for
`~` or a bare `---`.

## Type Mapping

| YAML          | Beamtalk     |
|---------------|--------------|
| mapping       | Dictionary (`YamlMapping` with `#orderedMappings`); keys take the type of their scalar, so `1:` is an Integer key |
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
| `YamlMapping` | A mapping that keeps the order of its keys |
| `YamlRepresentable` | Protocol for classes with an `asYaml` method, which `generate:` and `prettyPrint:` call |

## Conformance

beamtalk-yaml runs the official [yaml-test-suite](https://github.com/yaml/yaml-test-suite)
in CI: **325 of 402 cases pass (81%)**, and **none returns a silent wrong value**. A case
passes when valid input parses to the suite's expected JSON and invalid input is rejected
with a `Result error:`. The other 77 cases are listed with their outcome in
[known-failures.txt](test/yaml-test-suite/known-failures.txt), grouped by YAML feature. CI
compares every case's outcome with that list: it fails if a passing case regresses, if a
listed case changes outcome or starts passing, and on any wrong value.

Parsing is done by [yamerl](https://github.com/yakaz/yamerl), which gets a few constructs
wrong without reporting an error. `Yaml` corrects the ones it can recognise from yamerl's
output (the stream `-` is `#(nil)`). It also works around yamerl attaching the anchor of a
flow collection or of an empty node to a later node (`a: &x [1, 2]` then `b: *x` is
`#(1, 2)`; `a: &x` then `b: *x` is `nil`), and writes empty values out as `~` when yamerl
crashes on one (see [Known gaps](#known-gaps)). For the others it raises an
`unsupported_construct` error (`e kind`) whose `details` name the `feature`, instead of
returning a wrong value:

- a folded block scalar (`>`) with a more-indented line directly before a regular line
- a block scalar ending in a line of only whitespace with no line break after it
- an escaped tab (`\<TAB>`) at the end of a line in a double-quoted scalar
- a tab before a top-level flow collection
- a tab on an otherwise blank line before a document marker
- an anchor that cannot be placed (on an alias, or in a `%YAML 1.1` document using a
  non-ASCII line break)

### Known gaps

- yamerl accepts 41 invalid inputs (for example invalid escapes, multi-line implicit keys,
  and some malformed flow collections) and rejects 27 valid ones: tag handles and
  directives (`%TAG`, `!!set`, `!!omap`, `!!binary`), some anchors, and explicit or empty
  keys.
- yamerl crashes when a less indented key follows an empty value it has not yet
  emitted. `Yaml` reads an anchored or `!!null` empty entry (`- &x`) and a flow
  value left empty (`{x: }`) there as null. A flow key with no `:` (`{x}`,
  `{? x}`) or an empty tagged string (`- !!str`) in that place still answers a
  `parse_error`; write `null`, or `""` for the string.
- The constructs above raise an error instead of parsing.
- YAML tags other than the core schema and anchors with custom tags are not supported.

## Development

```bash
just build    # Build the package
just test     # Run tests
just fmt      # Check formatting
just fmt-fix  # Format sources in place
just lint     # Style and redundancy checks
just ci       # Full CI check (fmt + lint + build + test)
```

## License

Apache-2.0 -- Copyright 2026 James Casey
