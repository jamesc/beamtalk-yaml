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
in CI: **318 of 402 cases pass (79%)**. A case passes when valid input parses to the
suite's expected JSON and invalid input is rejected with a `Result error:`. The cases
that fail today are in [known-failures.txt](test/yaml-test-suite/known-failures.txt),
grouped by YAML feature; most come from the underlying yamerl parser. CI fails if a
case regresses or if a listed case starts passing, so the list only shrinks.

## Development

```bash
just build    # Build the package
just test     # Run tests
just fmt      # Check formatting
just ci       # Full CI check (fmt + lint + build + test)
```

## License

Apache-2.0 -- Copyright 2026 James Casey
