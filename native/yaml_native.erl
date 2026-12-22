%% Copyright 2026 James Casey
%% SPDX-License-Identifier: Apache-2.0

%%% **DDD Context:** Object System Context

-module(yaml_native).

-moduledoc """
YAML class implementation — YAML parsing and generation via yamerl.

Yaml provides class-side methods for parsing and generating YAML strings.
Uses the `yamerl` library (pure Erlang, no NIFs) with detailed node
construction for reliable type-safe parsing.

## Type Mapping

| YAML          | Beamtalk     |
|---------------|--------------|
| mapping       | Dictionary (keys typed per scalar) |
| sequence      | List         |
| string        | String       |
| integer       | Integer      |
| float         | Float        |
| true/false    | Boolean      |
| null/~        | nil          |

Custom objects can opt into YAML generation by implementing an `asYaml`
instance method returning a YAML-representable value (mirrors `asJson`,
see beamtalk_json.erl / JsonRepresentable in the core stdlib).

## Methods

| Selector        | Description                                        |
|-----------------|----------------------------------------------------|
| `parse:`        | YAML string → Beamtalk value (first document)      |
| `parseAll:`     | YAML string → List of all documents                |
| `generate:`     | Beamtalk value → YAML string (flow style)          |
| `prettyPrint:`  | Beamtalk value → YAML string (block style)         |
| `parseFile:`    | Read file then parse first YAML document           |

`parse:options:`, `parseAll:options:` and `parseFile:options:` take the time
and heap limits of one call (see `run_limited/2`).
""".

-export(['parse:'/1, 'parseAll:'/1, 'generate:'/1, 'prettyPrint:'/1, 'parseFile:'/1]).
-export([parse/1, parseAll/1, generate/1, prettyPrint/1, parseFile/1]).
-export(['parse:options:'/2, 'parseAll:options:'/2, 'parseFile:options:'/2]).
-export([parse/2, parseAll/2, parseFile/2]).

%% Unless the caller's options say otherwise, the limits grow with the text, so
%% that large valid files are read while a short text (nested aliases) is held
%% to the floor: 2000 ms plus 1 ms per KB, and 64 words per byte of text from 64
%% million (about 512 MB) up to 256 million (about 2 GB).
-define(BASE_TIMEOUT_MS, 2000).
-define(TIMEOUT_BYTES_PER_MS, 1000).
-define(HEAP_WORDS_PER_BYTE, 64).
-define(MIN_DEFAULT_HEAP_WORDS, 64000000).
-define(MAX_DEFAULT_HEAP_WORDS, 256000000).
%% The largest values `receive ... after` and `max_heap_size` accept (with room
%% for the watchdog's margin), and the smallest heap `spawn_opt` accepts.
-define(MAX_TIMEOUT_MS, 16#FFFFF000).
-define(MIN_HEAP_WORDS, 1000).
-define(MAX_HEAP_WORDS, (1 bsl 58)).
%% The longest text also tried with a final line break (see
%% `probe_final_newline/2`), which parses it twice. A longer unfinished text
%% waits for the time limit instead of costing valid ones half of it.
-define(MAX_PROBE_BYTES, 65536).
%% The worker's initial heap, in words per byte of text, up to a ceiling (64
%% MB). Without it, garbage collection copies the growing tree over and over,
%% and a large document takes two or three times as long.
-define(INITIAL_WORDS_PER_BYTE, 12).
-define(MAX_INITIAL_HEAP_WORDS, 8000000).
%% The longest an implicit mapping key may be, in characters (YAML 1.2, 7.4.2).
-define(MAX_IMPLICIT_KEY, 1024).
%% The yamerl whose parser state `expire_keys/1` knows.
-define(YAMERL_VERSION, "0.10.0").
%% The bytes of text fed to yamerl at a time (see `feed_text/2`).
-define(CHUNK_BYTES, 512).
%% How far apart the marks of a line are, in characters (see `line_marks/1`).
-define(MARK_STEP, 64).

-include_lib("beamtalk_runtime/include/beamtalk.hrl").
-include_lib("kernel/include/logger.hrl").
-include_lib("yamerl/include/yamerl_errors.hrl").
-include_lib("yamerl/include/yamerl_tokens.hrl").

%%% ============================================================================
%%% Public API
%%% ============================================================================

-doc """
Parse a YAML string into a Beamtalk value (first document).

YAML mappings become Dictionaries (maps whose key types follow the YAML
scalar type — string keys become Strings, integer keys become Integers),
sequences become Lists, strings become Strings, integers become Integers,
floats become Floats, true/false become booleans, null/~ become nil.

Returns `Result ok: value` on success, `Result error:` on invalid YAML.
Type error (non-String argument) still raises.
""".
-spec 'parse:'(binary() | beamtalk_string:t()) -> beamtalk_result:t().
'parse:'({beamtalk_string, YamlStr}) when is_binary(YamlStr) ->
    %% BT-4173: a String arrives tagged — unwrap to bytes for yamerl.
    'parse:'(YamlStr);
'parse:'(YamlStr) when is_binary(YamlStr) ->
    parse_first(YamlStr, 'parse:', #{});
'parse:'(_) ->
    Error0 = beamtalk_error:new(type_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, 'parse:'),
    Error2 = beamtalk_error:with_hint(Error1, <<"Argument must be a String">>),
    beamtalk_error:raise(Error2).

-doc """
Parse a YAML string containing multiple documents.

Returns `Result ok: list` where list contains one value per YAML document
(separated by ---). Returns `Result error:` on invalid YAML.
Type error (non-String argument) still raises.
""".
-spec 'parseAll:'(binary() | beamtalk_string:t()) -> beamtalk_result:t().
'parseAll:'({beamtalk_string, YamlStr}) when is_binary(YamlStr) ->
    %% BT-4173: a String arrives tagged — unwrap to bytes for yamerl.
    'parseAll:'(YamlStr);
'parseAll:'(YamlStr) when is_binary(YamlStr) ->
    parse_all(YamlStr, 'parseAll:', #{});
'parseAll:'(_) ->
    Error0 = beamtalk_error:new(type_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, 'parseAll:'),
    Error2 = beamtalk_error:with_hint(Error1, <<"Argument must be a String">>),
    beamtalk_error:raise(Error2).

-doc """
Generate a YAML string from a Beamtalk value (flow style).

Produces valid YAML 1.2 in flow style. Dictionaries become YAML mappings,
Lists become sequences, Strings become YAML strings, Integer/Float become
numbers, true/false become YAML booleans, nil becomes null. Custom objects
that implement `asYaml` are converted via that hook (see the module doc).
""".
-spec 'generate:'(term()) -> beamtalk_string:t().
'generate:'(Value) ->
    try
        Prepared = prepare_for_encode(Value),
        %% BT-4173: generated YAML text answers a String.
        beamtalk_primitive:string_from_binary(generate_flow(Prepared))
    catch
        error:#{error := #beamtalk_error{}} = E:_ ->
            error(E);
        _:Reason ->
            Error0 = beamtalk_error:new(type_error, 'Yaml'),
            Error1 = beamtalk_error:with_selector(Error0, 'generate:'),
            Error2 = beamtalk_error:with_details(Error1, #{reason => Reason}),
            Error3 = beamtalk_error:with_hint(Error2, <<"Value cannot be converted to YAML">>),
            beamtalk_error:raise(Error3)
    end.

-doc """
Generate a pretty-printed YAML string in block style (indented, no `{}`/`[]`).

Shares the same `asYaml` hook and type coercion as `generate:` — only the
container layout differs.
""".
-spec 'prettyPrint:'(term()) -> beamtalk_string:t().
'prettyPrint:'(Value) ->
    try
        Prepared = prepare_for_encode(Value),
        %% BT-4173: generated YAML text answers a String.
        beamtalk_primitive:string_from_binary(generate_block(Prepared))
    catch
        error:#{error := #beamtalk_error{}} = E:_ ->
            error(E);
        _:Reason ->
            Error0 = beamtalk_error:new(type_error, 'Yaml'),
            Error1 = beamtalk_error:with_selector(Error0, 'prettyPrint:'),
            Error2 = beamtalk_error:with_details(Error1, #{reason => Reason}),
            Error3 = beamtalk_error:with_hint(Error2, <<"Value cannot be converted to YAML">>),
            beamtalk_error:raise(Error3)
    end.

-doc """
Read a file and parse it as YAML (first document).

Returns `Result ok: value` on success, `Result error:` if the file cannot
be read or the YAML is invalid. Type error (non-String argument) still raises.
""".
-spec 'parseFile:'(binary() | beamtalk_string:t()) -> beamtalk_result:t().
'parseFile:'({beamtalk_string, Path}) when is_binary(Path) ->
    %% BT-4173: a String path arrives tagged — unwrap for file:read_file.
    'parseFile:'(Path);
'parseFile:'(Path) when is_binary(Path) ->
    parse_file(Path, 'parseFile:', 'parse:', #{});
'parseFile:'(_) ->
    Error0 = beamtalk_error:new(type_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, 'parseFile:'),
    Error2 = beamtalk_error:with_hint(Error1, <<"Argument must be a String">>),
    beamtalk_error:raise(Error2).

-doc """
`parse:` with the limits of this call. `Options` may hold `#timeout`
(milliseconds) and `#maxHeapWords`, both positive Integers; any other key
raises.
""".
-spec 'parse:options:'(binary() | beamtalk_string:t(), map()) -> beamtalk_result:t().
'parse:options:'(Yaml, Options) ->
    Selector = 'parse:options:',
    parse_first(text(Yaml, Selector), Selector, options(Options, Selector)).

-doc "`parseAll:` with the limits of this call (see `'parse:options:'/2`).".
-spec 'parseAll:options:'(binary() | beamtalk_string:t(), map()) -> beamtalk_result:t().
'parseAll:options:'(Yaml, Options) ->
    Selector = 'parseAll:options:',
    parse_all(text(Yaml, Selector), Selector, options(Options, Selector)).

-doc "`parseFile:` with the limits of this call (see `'parse:options:'/2`).".
-spec 'parseFile:options:'(binary() | beamtalk_string:t(), map()) -> beamtalk_result:t().
'parseFile:options:'(Path, Options) ->
    Selector = 'parseFile:options:',
    parse_file(text(Path, Selector), Selector, Selector, options(Options, Selector)).

parse_first(YamlStr, Selector, Limits) ->
    Shape = mapping_shape(Limits),
    Convert = fun
        ([]) -> nil;
        ([Doc | _]) -> convert_node(Doc, Selector, Shape)
    end,
    beamtalk_result:from_tagged_tuple(parse_yaml_string(YamlStr, Selector, Limits, Convert)).

parse_all(YamlStr, Selector, Limits) ->
    Shape = mapping_shape(Limits),
    Convert = fun(Docs) -> [convert_node(Doc, Selector, Shape) || Doc <- Docs] end,
    beamtalk_result:from_tagged_tuple(parse_yaml_string(YamlStr, Selector, Limits, Convert)).

%% What a mapping is answered as.
mapping_shape(#{orderedMappings := true}) -> ordered;
mapping_shape(_) -> dictionary.

%% `ParseSelector` is the one errors in the file's text name.
parse_file(Path, Selector, ParseSelector, Limits) ->
    case file:read_file(Path) of
        {ok, Content} ->
            parse_first(Content, ParseSelector, Limits);
        {error, Reason} ->
            Error0 = beamtalk_error:new(parse_error, 'Yaml'),
            Error1 = beamtalk_error:with_selector(Error0, Selector),
            Error2 = beamtalk_error:with_details(Error1, #{path => Path, reason => Reason}),
            Error3 = beamtalk_error:with_hint(
                Error2, <<"Check that the file exists and is readable">>
            ),
            beamtalk_result:from_tagged_tuple({error, Error3})
    end.

text({beamtalk_string, Bin}, _Selector) when is_binary(Bin) ->
    Bin;
text(Bin, _Selector) when is_binary(Bin) ->
    Bin;
text(_, Selector) ->
    Error0 = beamtalk_error:new(type_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_hint(Error1, <<"Argument must be a String">>),
    beamtalk_error:raise(Error2).

%% The settings `Options` holds; `default_options/1` supplies the others.
options(Options, Selector) when is_map(Options) ->
    maps:fold(
        fun
            ('$beamtalk_class', _, Limits) ->
                Limits;
            (Key, Value, Limits) when
                (Key =:= uniqueKeys orelse Key =:= orderedMappings), is_boolean(Value)
            ->
                Limits#{Key => Value};
            (Key, _, _) when Key =:= uniqueKeys; Key =:= orderedMappings ->
                raise_option_error(type_error, Selector, Key, "must be a Boolean");
            (Key, Value, Limits) when Key =:= timeout; Key =:= maxHeapWords ->
                case is_integer(Value) andalso Value > 0 of
                    true ->
                        Limits#{Key => clamp(Key, Value)};
                    false ->
                        raise_option_error(type_error, Selector, Key, "must be a positive Integer")
                end;
            (Key, _, _) ->
                raise_option_error(
                    argument_error,
                    Selector,
                    Key,
                    "is not an option: use #timeout, #maxHeapWords, #uniqueKeys or #orderedMappings"
                )
        end,
        #{},
        Options
    );
options(_, Selector) ->
    Error0 = beamtalk_error:new(type_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_hint(Error1, <<"Options must be a Dictionary">>),
    beamtalk_error:raise(Error2).

clamp(timeout, Ms) -> min(Ms, ?MAX_TIMEOUT_MS);
clamp(maxHeapWords, Words) -> max(?MIN_HEAP_WORDS, min(Words, ?MAX_HEAP_WORDS)).

-spec raise_option_error(atom(), atom(), term(), string()) -> no_return().
raise_option_error(Kind, Selector, Key, Problem) ->
    Name =
        case Key of
            {beamtalk_string, Bin} -> [$", Bin, $"];
            _ when is_atom(Key) -> [$#, atom_to_binary(Key)];
            _ -> io_lib:format("~0tp", [Key])
        end,
    Error0 = beamtalk_error:new(Kind, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_details(Error1, #{key => Key}),
    Error3 = beamtalk_error:with_hint(
        Error2, unicode:characters_to_binary([Name, " ", Problem])
    ),
    beamtalk_error:raise(Error3).

%%% ============================================================================
%%% FFI aliases — no-colon names for Erlang FFI dispatch
%%% ============================================================================

-doc "FFI alias for parse:/1 — called via (Erlang yaml_native) parse: str.".
-spec parse(binary() | beamtalk_string:t()) -> beamtalk_result:t().
parse(X) -> 'parse:'(X).

-doc "FFI alias for parseAll:/1 — called via (Erlang yaml_native) parseAll: str.".
-spec parseAll(binary() | beamtalk_string:t()) -> beamtalk_result:t().
parseAll(X) -> 'parseAll:'(X).

-doc "FFI alias for generate:/1 — called via (Erlang yaml_native) generate: val.".
-spec generate(term()) -> beamtalk_string:t().
generate(X) -> 'generate:'(X).

-doc "FFI alias for prettyPrint:/1 — called via (Erlang yaml_native) prettyPrint: val.".
-spec prettyPrint(term()) -> beamtalk_string:t().
prettyPrint(X) -> 'prettyPrint:'(X).

-doc "FFI alias for parseFile:/1 — called via (Erlang yaml_native) parseFile: str.".
-spec parseFile(binary() | beamtalk_string:t()) -> beamtalk_result:t().
parseFile(X) -> 'parseFile:'(X).

-doc "FFI alias for parse:options:/2 — `delegate` uses the first keyword.".
-spec parse(binary() | beamtalk_string:t(), map()) -> beamtalk_result:t().
parse(X, Options) -> 'parse:options:'(X, Options).

-doc "FFI alias for parseAll:options:/2.".
-spec parseAll(binary() | beamtalk_string:t(), map()) -> beamtalk_result:t().
parseAll(X, Options) -> 'parseAll:options:'(X, Options).

-doc "FFI alias for parseFile:options:/2.".
-spec parseFile(binary() | beamtalk_string:t(), map()) -> beamtalk_result:t().
parseFile(X, Options) -> 'parseFile:options:'(X, Options).

%%% ============================================================================
%%% Internal Functions — Parsing
%%% ============================================================================
-doc """
Parse a YAML binary using yamerl detailed mode, and convert the documents
with `Convert`.

Returns `{ok, Value}` or `{error, #beamtalk_error{}}`.

Uses `{detailed_constr, true}` to get typed yamerl node records, which
allows reliable type-safe conversion without the string/sequence ambiguity
present in simplified mode.

Ensures yamerl is started before use. The test runner does not start OTP
applications via application:ensure_all_started, so yamerl must be started
lazily here.
""".
-spec parse_yaml_string(binary(), atom(), map(), fun(([term()]) -> term())) ->
    {ok, term()} | {error, #beamtalk_error{}}.
parse_yaml_string(YamlStr, Selector, Overrides, Convert) ->
    Options = maps:merge(default_options(byte_size(YamlStr)), Overrides),
    case ensure_yamerl_started(Selector) of
        {error, _} = Err ->
            Err;
        ok ->
            #{uniqueKeys := Unique} = Options,
            Work = fun() -> parse_worker(YamlStr, Selector, Unique, Convert) end,
            try run_limited(Work, byte_size(YamlStr), Options) of
                {ok, Result} -> Result;
                {limit, Kind} -> {error, limit_error(Kind, Selector, Options)}
            catch
                _:Reason ->
                    {error, invalid_yaml(Selector, Reason, YamlStr)}
            end
    end.

%% Runs in the throwaway process of `run_limited/3`. What the token functions
%% found (duplicate keys, the line reached) is in its process dictionary, so
%% failures are turned into errors here.
parse_worker(YamlStr, Selector, Unique, Convert) ->
    try
        ok = probe_final_newline(YamlStr, Selector),
        %% `Read` is the text the documents' positions are in.
        {Constructed, Read} = construct_spelled(YamlStr, Selector, Unique),
        Docs = [unwrap_doc(D) || D <- Constructed],
        Convert(guard_docs(Read, Docs, Selector))
    of
        Value ->
            case duplicates() of
                [] -> {ok, Value};
                Duplicates -> {error, duplicate_key_error(Selector, Duplicates)}
            end
    catch
        throw:{yaml_unsupported, Unsupported} ->
            {error, with_duplicates(Unsupported)};
        error:#{error := #beamtalk_error{} = Error} ->
            {error, with_duplicates(Error)};
        _:Reason ->
            {error, with_duplicates(invalid_yaml(Selector, Reason, YamlStr))}
    end.

%% A `parse_error` for text yamerl rejected or crashed on. Its details hold the
%% `line` and `message` (and `column`, when yamerl gives one).
invalid_yaml(Selector, Reason, Source) ->
    Where = #{line := Line, message := Message} = problem(Reason, Source),
    Error0 = beamtalk_error:new(parse_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_details(Error1, Where#{
        message := beamtalk_primitive:string_from_binary(Message),
        reason => Reason
    }),
    Hint = io_lib:format("Line ~b: ~ts. Check that the string is valid YAML", [Line, Message]),
    beamtalk_error:with_hint(Error2, unicode:characters_to_binary(Hint)).

problem({yamerl_exception, [_ | _] = Errors}, Source) ->
    Fatal = [E || #yamerl_parsing_error{type = error} = E <- Errors],
    #yamerl_parsing_error{text = Text, line = Line, column = Column, extra = Extra} =
        hd(Fatal ++ Errors),
    Message = shorten_quoted(unicode:characters_to_binary(Text)),
    case is_integer(Line) of
        true when is_integer(Column) ->
            #{line => Line, column => Column, message => Message};
        true ->
            #{line => Line, message => Message};
        false ->
            #{line => line_of_byte(Extra, Source), message => Message}
    end;
problem(yaml_empty_value, _Source) ->
    #{
        line => reached_line(),
        message => <<
            "the YAML parser cannot read an empty value before a less "
            "indented line (write `null` for the empty value)"
        >>
    };
problem(_Crash, _Source) ->
    #{
        line => reached_line(),
        message => <<
            "the YAML parser could not read this text "
            "(look for a tab or a control character)"
        >>
    }.

%% yamerl crashed, so it names no place: the line it had got to.
reached_line() ->
    case get(yaml_line) of
        undefined -> 1;
        Reached -> Reached
    end.

%% The line of the byte that an encoding error names.
line_of_byte(Extra, Source) ->
    case lists:keyfind(byte, 1, Extra) of
        {byte, N} ->
            Before = binary:part(Source, 0, max(0, min(N - 1, byte_size(Source)))),
            1 + length(binary:matches(Before, <<"\n">>));
        false ->
            1
    end.

%% yamerl quotes aliases and tags from the text in its messages. A name there
%% may hold a value by mistake (`TOKEN=abc`), so it is cut like a key is.
shorten_quoted(Message) ->
    case binary:split(Message, <<"\"">>, [global]) of
        [_] ->
            Message;
        Parts ->
            iolist_to_binary(
                lists:join($", [
                    case {N rem 2, Part} of
                        %% A standard tag's URI holds colons and no value.
                        {0, <<"tag:yaml.org,2002:", _/binary>>} -> Part;
                        {0, _} -> key_name(Part);
                        {1, _} -> Part
                    end
                 || {N, Part} <- lists:enumerate(Parts)
                ])
            )
    end.

%% A key as errors name it: up to the first `=` or `:`, so that `TOKEN=abc`
%% written where `TOKEN: abc` was meant does not print the value.
key_name(Key) ->
    hd(binary:split(Key, [<<"=">>, <<":">>])).

duplicates() ->
    case get(yaml_duplicates) of
        undefined -> [];
        Found -> lists:reverse(Found)
    end.

duplicate_key_error(Selector, [First | _] = Duplicates) ->
    #{key := {beamtalk_string, Key}, line := Line} = First,
    Error0 = beamtalk_error:new(duplicate_key, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_details(Error1, First#{duplicates => Duplicates}),
    Hint = io_lib:format("Line ~b: duplicate mapping key \"~ts\"", [Line, Key]),
    beamtalk_error:with_hint(Error2, unicode:characters_to_binary(Hint)).

%% Duplicate keys found before a parse failed are reported with the failure.
with_duplicates(#beamtalk_error{details = Details} = Error) ->
    case duplicates() of
        [] -> Error;
        Found -> beamtalk_error:with_details(Error, Details#{duplicates => Found})
    end.

default_options(TextBytes) ->
    Words = max(?MIN_DEFAULT_HEAP_WORDS, TextBytes * ?HEAP_WORDS_PER_BYTE),
    #{
        uniqueKeys => false,
        orderedMappings => false,
        timeout => ?BASE_TIMEOUT_MS + TextBytes div ?TIMEOUT_BYTES_PER_MS,
        maxHeapWords => min(Words, ?MAX_DEFAULT_HEAP_WORDS)
    }.

%% A `timeout` or `memory_limit` error names the option that raises the limit,
%% so that a large valid document can still be read.
limit_error(Kind, Selector, #{timeout := Ms, maxHeapWords := Words}) ->
    {Option, Limit, Problem} =
        case Kind of
            timeout -> {timeout, Ms, "Parsing took longer than the time limit"};
            memory_limit -> {maxHeapWords, Words, "Parsing needs more memory than the limit"}
        end,
    Hint = io_lib:format(
        "~s (#~s => ~b). For a large valid document, pass a larger #~s "
        "to parse:options:, parseAll:options: or parseFile:options:",
        [Problem, Option, Limit, Option]
    ),
    Error0 = beamtalk_error:new(Kind, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_details(Error1, #{option => Option, limit => Limit}),
    beamtalk_error:with_hint(Error2, iolist_to_binary(Hint)).

%% yamerl loops on some unfinished input that lacks a final line break (`a: [:`)
%% but rejects it at once when there is one. So text without one is first tried
%% with one added, and an error from that is the answer. The value always comes
%% from the text as given: adding the line break would change a block scalar at
%% the end of it (`|+`). Only UTF-8 is probed: `parseFile:` also passes on
%% UTF-16 files, where appending a byte would corrupt the text.
probe_final_newline(<<>>, _Selector) ->
    ok;
probe_final_newline(YamlStr, Selector) ->
    Last = binary:last(YamlStr),
    Probe =
        byte_size(YamlStr) =< ?MAX_PROBE_BYTES andalso
            Last =/= $\n andalso Last =/= $\r andalso
            binary:match(YamlStr, <<0>>) =:= nomatch andalso
            beamtalk_primitive:is_utf8(YamlStr),
    case Probe of
        true ->
            _ = construct_spelled(<<YamlStr/binary, $\n>>, Selector, false),
            %% Set by the token function; the real parse must not see it.
            _ = erase(yaml_stream_end),
            _ = erase(yaml_line),
            ok;
        false ->
            ok
    end.

%% yamerl never returns on some malformed input, and nested aliases ("billion
%% laughs") expand to gigabytes. Parsing and building the value run in a
%% throwaway process with a time and a heap limit, so any text gets an answer.
%% A worker's own exception is re-raised here. The worker also kills itself
%% at the deadline, so it cannot outlive a caller that dies mid-parse.
-spec run_limited(fun(() -> term()), non_neg_integer(), map()) ->
    {ok, term()} | {limit, timeout | memory_limit}.
run_limited(Work, TextBytes, #{timeout := TimeoutMs, maxHeapWords := MaxHeapWords}) ->
    %% A quarter of the limit at most: `spawn_opt` rounds the size up, and
    %% refuses one above `max_heap_size`.
    InitialWords = lists:min([
        TextBytes * ?INITIAL_WORDS_PER_BYTE, ?MAX_INITIAL_HEAP_WORDS, MaxHeapWords div 4
    ]),
    Parent = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_opt(
        fun() ->
            spawn_watchdog(self(), TimeoutMs + 500),
            Result =
                try
                    {ok, Work()}
                catch
                    Class:Reason:Stack -> {raised, Class, Reason, Stack}
                end,
            Parent ! {Ref, Result}
        end,
        [
            monitor,
            {min_heap_size, InitialWords},
            {max_heap_size, #{size => MaxHeapWords, kill => true, error_logger => false}}
        ]
    ),
    receive
        {Ref, {ok, Value}} ->
            erlang:demonitor(MRef, [flush]),
            {ok, Value};
        {Ref, {raised, Class, Reason, Stack}} ->
            erlang:demonitor(MRef, [flush]),
            erlang:raise(Class, Reason, Stack);
        {'DOWN', MRef, process, Pid, killed} ->
            {limit, memory_limit};
        {'DOWN', MRef, process, Pid, Reason} ->
            erlang:error({yamerl_crashed, Reason})
    after TimeoutMs ->
        exit(Pid, kill),
        erlang:demonitor(MRef, [flush]),
        receive
            {Ref, _} -> ok
        after 0 -> ok
        end,
        {limit, timeout}
    end.

%% Kills `Pid` after `Ms` unless it ends first. A process per parse, not
%% `timer:kill_after/2`, which would queue every parse on the global timer server.
-spec spawn_watchdog(pid(), non_neg_integer()) -> pid().
spawn_watchdog(Pid, Ms) ->
    spawn(fun() ->
        MRef = erlang:monitor(process, Pid),
        receive
            {'DOWN', MRef, process, Pid, _} -> ok
        after Ms ->
            exit(Pid, kill)
        end
    end).

%% Ensure yamerl is started as an OTP application.
%%
%% yamerl requires its application to be started before use. The beamtalk
%% test runner does not use application:ensure_all_started, so yamerl must
%% be started lazily. This call is idempotent.
%%
%% Returns `ok` on success or `{error, #beamtalk_error{}}` on failure.
-doc false.
-spec ensure_yamerl_started(atom()) -> ok | {error, #beamtalk_error{}}.
ensure_yamerl_started(Selector) ->
    case application:ensure_all_started(yamerl) of
        {ok, _Started} ->
            ok;
        {error, Reason} ->
            Error0 = beamtalk_error:new(parse_error, 'Yaml'),
            Error1 = beamtalk_error:with_selector(Error0, Selector),
            Error2 = beamtalk_error:with_hint(
                Error1, <<"Failed to start yamerl YAML library">>
            ),
            Error3 = beamtalk_error:with_details(Error2, #{reason => Reason}),
            {error, Error3}
    end.

%%% ============================================================================
%%% Internal Functions — Empty nodes that crash yamerl
%%% ============================================================================
%%%
%%% yamerl emits some empty nodes late (an anchored `- &x`, the value in
%%% `{x: }`), and then miscounts where the next mapping key goes: a less
%%% indented key after one crashes it. When it does, those nodes are written out
%%% as `~`, which means the same, and the text is parsed again. A place for a
%%% `~` is only guessed from the source, so the answer is kept only when yamerl
%%% reads every `~` added as a null node of its own, where it was added. One
%%% inside a string or a comment is not, and is left out of the next try.
%%% A site is `{Line, Offset}`: a line and the characters before the `~`.

%% `construct/3`, answering the documents and the text they were read from.
construct_spelled(YamlStr, Selector, Unique) ->
    try
        {construct(YamlStr, Selector, Unique), YamlStr}
    catch
        error:badarg:Stack ->
            case Stack of
                [{lists, split, _, _}, {yamerl_parser, do_queue_token, _, _} | _] ->
                    case spell_out(YamlStr, Selector, Unique) of
                        none -> erlang:raise(error, yaml_empty_value, Stack);
                        Spelled -> Spelled
                    end;
                _ ->
                    erlang:raise(error, badarg, Stack)
            end
    end.

spell_out(YamlStr, Selector, Unique) ->
    case unicode:characters_to_list(YamlStr) of
        [16#FEFF | Chars] -> spell_out_chars(Chars, Selector, Unique);
        Chars when is_list(Chars) -> spell_out_chars(Chars, Selector, Unique);
        _ -> none
    end.

spell_out_chars(Chars, Selector, Unique) ->
    %% Lines and the breaks between them, in turn: `[Line, Break, ..., Line]`.
    Parts = re:split(Chars, "(\r\n|\r|\n)", [unicode, {return, list}]),
    Lines = [Line || {N, Line} <- lists:enumerate(Parts), N rem 2 =:= 1],
    Reached = [{Key, get(Key)} || Key <- [yaml_line, yaml_duplicates]],
    case try_sites(empty_sites(Lines), Parts, Selector, Unique) of
        none ->
            %% The first parse's line is the one the error names.
            _ = [put(Key, Value) || {Key, Value} <- Reached, Value =/= undefined],
            none;
        Spelled ->
            Spelled
    end.

try_sites([], _Parts, _Selector, _Unique) ->
    none;
try_sites(Sites, Parts, Selector, Unique) ->
    Text = unicode:characters_to_binary(write_sites(Parts, Sites, 1)),
    _ = [erase(Key) || Key <- [yaml_stream_end, yaml_line, yaml_duplicates]],
    try construct(Text, Selector, Unique) of
        Docs ->
            Nulls = lists:foldl(fun null_positions/2, #{}, [unwrap_doc(D) || D <- Docs]),
            Written = written_positions(Sites),
            case [Site || {Site, At} <- Written, is_map_key(At, Nulls)] of
                Sites ->
                    restore_columns(Written),
                    {Docs, Text};
                Confirmed ->
                    try_sites(Confirmed, Parts, Selector, Unique)
            end
    catch
        _:_ -> none
    end.

%% Where each site's `~` is in the written text, as yamerl counts: the line and
%% column, after the `~`s added before it on that line.
written_positions(Sites) ->
    {Written, _} = lists:mapfoldl(
        fun({Line, Offset} = Site, Added) ->
            Before = maps:get(Line, Added, 0),
            At = {Line, Offset + 2 + 2 * Before},
            {{Site, At}, Added#{Line => Before + 1}}
        end,
        #{},
        Sites
    ),
    Written.

%% Duplicate keys were found in the written text; name their columns in the
%% text as given.
restore_columns(Written) ->
    case get(yaml_duplicates) of
        undefined ->
            ok;
        Found ->
            _ = put(yaml_duplicates, [
                D#{
                    column := Column -
                        2 * length([x || {_, {L, C}} <- Written, L =:= Line, C < Column])
                }
             || #{line := Line, column := Column} = D <- Found
            ]),
            ok
    end.

write_sites([Line | Rest], Sites, N) ->
    {Here, Later} = lists:splitwith(fun({L, _}) -> L =:= N end, Sites),
    Written = lists:foldr(
        fun({_, Offset}, Text) ->
            {Before, After} = lists:split(Offset, Text),
            Before ++ " ~" ++ After
        end,
        Line,
        Here
    ),
    case Rest of
        [Break | Lines] -> [Written, Break | write_sites(Lines, Later, N + 1)];
        [] -> [Written]
    end.

null_positions({yamerl_null, _, _, Pres}, Found) ->
    Found#{{proplists:get_value(line, Pres), node_column(Pres)} => true};
null_positions({yamerl_seq, _, _, _, Items, _}, Found) ->
    lists:foldl(fun null_positions/2, Found, Items);
null_positions({yamerl_map, _, _, _, Pairs}, Found) ->
    lists:foldl(
        fun({K, V}, Acc) -> null_positions(V, null_positions(K, Acc)) end, Found, Pairs
    );
null_positions(_Scalar, Found) ->
    Found.

%% Where an empty node may be: in a flow collection, after a `:`, anchor or
%% tag that a `,`, `]` or `}` follows; outside one, after an anchor or tag that
%% nothing on its line or below it can belong to. Quoted scalars, comments and
%% block scalars are passed over, roughly: a `~` in one would be left out, or
%% would only cost the retry. `State` is `{Quote, Depth}`: the quote a scalar is
%% open with, or `none`, and the number of open flow collections.
empty_sites(Lines) ->
    empty_sites(Lines, 1, {none, 0}).

empty_sites([Line | Later], N, State) ->
    Indent = content_indent(Line),
    Dedents = fun() -> next_indent(Later) < Indent end,
    {Sites, Block, State1} = line_sites(Line, 0, $\s, State, Dedents),
    {Next, Skipped} =
        case Block of
            true -> skip_block(Later, leading_spaces(Line));
            false -> {Later, 0}
        end,
    [{N, Offset} || Offset <- Sites] ++ empty_sites(Next, N + 1 + Skipped, State1);
empty_sites([], _N, _State) ->
    [].

%% The lines after a block scalar's text, and how many it took.
skip_block(Lines, Indent) ->
    {Text, Rest} = lists:splitwith(
        fun(L) -> string:trim(L, both, " \t") =:= [] orelse leading_spaces(L) > Indent end,
        Lines
    ),
    {Rest, length(Text)}.

%% The sites of a line from `Offset` on, whether it opens a block scalar, and
%% the state at its end. `Prev` is the character before.
line_sites([$\\, _ | Rest], Offset, _Prev, {$", _} = State, Dedents) ->
    line_sites(Rest, Offset + 2, $\\, State, Dedents);
line_sites([Quote | Rest], Offset, _Prev, {Quote, Depth}, Dedents) ->
    line_sites(Rest, Offset + 1, Quote, {none, Depth}, Dedents);
line_sites([C | Rest], Offset, _Prev, {Quote, _} = State, Dedents) when Quote =/= none ->
    line_sites(Rest, Offset + 1, C, State, Dedents);
line_sites([C | Rest], Offset, Prev, {none, Depth} = State, Dedents) ->
    %% Whether a node may start here.
    Starts = lists:member(Prev, " \t[{,:"),
    case C of
        $# when Prev =:= $\s; Prev =:= $\t ->
            {[], false, State};
        _ when Starts, (C =:= $" orelse C =:= $') ->
            line_sites(Rest, Offset + 1, C, {C, Depth}, Dedents);
        _ when (C =:= $[ orelse C =:= $\{), (Starts orelse Depth > 0) ->
            line_sites(Rest, Offset + 1, C, {none, Depth + 1}, Dedents);
        _ when (C =:= $] orelse C =:= $\}), Depth > 0 ->
            line_sites(Rest, Offset + 1, C, {none, Depth - 1}, Dedents);
        $: when Depth > 0 ->
            add_site(
                flow_end_next(Rest), Offset + 1, line_sites(Rest, Offset + 1, C, State, Dedents)
            );
        _ when Starts, (C =:= $& orelse C =:= $!) ->
            {Name, After} = lists:splitwith(fun is_anchor_char/1, Rest),
            End = Offset + 1 + length(Name),
            Ends =
                case Depth of
                    0 -> ends_line(After) andalso Dedents();
                    _ -> flow_end_next(After)
                end,
            add_site(Ends, End, line_sites(After, End, C, State, Dedents));
        _ when Starts, Depth =:= 0, (C =:= $| orelse C =:= $>) ->
            Header = lists:dropwhile(fun(X) -> lists:member(X, "+-123456789") end, Rest),
            case ends_line(Header) of
                true -> {[], true, State};
                false -> line_sites(Rest, Offset + 1, C, State, Dedents)
            end;
        _ ->
            line_sites(Rest, Offset + 1, C, State, Dedents)
    end;
line_sites([], _Offset, _Prev, State, _Dedents) ->
    {[], false, State}.

add_site(true, Offset, {Sites, Block, State}) -> {[Offset | Sites], Block, State};
add_site(false, _Offset, Found) -> Found.

%% Whether only blanks and a comment are left.
ends_line(Text) ->
    case string:trim(Text, leading, " \t") of
        [] -> true;
        [C | _] -> C =:= $#
    end.

flow_end_next(Text) ->
    case string:trim(Text, leading, " \t") of
        [C | _] -> C =:= $, orelse C =:= $] orelse C =:= $\};
        [] -> false
    end.

%% The column (from 0) of the innermost block node that starts a line: its
%% indentation, counting any `- ` and `? ` as part of it.
content_indent([$\s | Rest]) ->
    1 + content_indent(Rest);
content_indent([C, $\s | Rest]) when C =:= $-; C =:= $? ->
    2 + content_indent(Rest);
content_indent(_) ->
    0.

%% The indentation of the next line that holds more than a comment, or -1.
next_indent([Line | Later]) ->
    case string:trim(Line, leading, " \t") of
        [] -> next_indent(Later);
        [$# | _] -> next_indent(Later);
        _ -> leading_spaces(Line)
    end;
next_indent([]) ->
    -1.

%%% ============================================================================
%%% Internal Functions — Anchors on flow collections and empty nodes
%%% ============================================================================
%%%
%%% yamerl does not attach an anchor to a flow collection that starts on the
%%% anchor's line (`&x [1, 2]`): it holds the anchor back and attaches it to the
%%% next scalar, so `*x` answers that scalar. The token stream is corrected on
%%% its way from yamerl's parser to its constructor: the anchor is handed over
%%% just before the collection it belongs to, and the late one is dropped.
%%% yamerl still builds every value.
%%%
%%% An anchor on an empty node (`a: &x` then `b: 1`) goes the same way. yamerl
%%% places the empty scalar at the indicator before the anchor (the `:` or `-`),
%%% so holds the anchor back and attaches it to a later node. When yamerl emits
%%% an empty scalar with no anchor, the source after it says whether an anchor
%%% is its own, and that anchor is handed over just before the scalar.
%%%
%%% A late anchor that neither rule recognised is recognisable by coming after a
%%% token that starts later in the text, and raises.
%%%
%%% While yamerl holds an anchor back, a second anchor makes it report
%%% "multiple anchor properties" (`&x [&y 1]`). That report is wrong for an
%%% anchor already handed over, so it is ignored.

-spec construct(binary(), atom(), boolean()) -> list().
construct(YamlStr, Selector, Unique) ->
    %% A text too short to hold a key candidate that expires gains nothing from
    %% being fed in chunks, nor does one without a flow collection.
    Chunked =
        byte_size(YamlStr) > ?MAX_IMPLICIT_KEY andalso
            binary:match(YamlStr, [<<"[">>, <<"{">>]) =/= nomatch andalso
            application:get_key(yamerl, vsn) =:= {ok, ?YAMERL_VERSION},
    case Chunked of
        false ->
            construct(YamlStr, Selector, Unique, fun yamerl_constr:last_chunk/2);
        true ->
            try
                construct(YamlStr, Selector, Unique, fun feed_text/2)
            catch
                _:_ ->
                    %% Invalid, or it has a key longer than YAML allows, which
                    %% yamerl accepts: read whole, for yamerl's own answer.
                    _ = [erase(Key) || Key <- [yaml_stream_end, yaml_line, yaml_duplicates]],
                    construct(YamlStr, Selector, Unique, fun yamerl_constr:last_chunk/2)
            end
    end.

construct(YamlStr, Selector, Unique, Feed) ->
    Constr = yamerl_constr:new(string, [{detailed_constr, true}]),
    %% Only text with an `&` can hold an anchor.
    Lines =
        case binary:match(YamlStr, <<"&">>) of
            nomatch -> {};
            _ -> source_lines(YamlStr)
        end,
    %% The duplicate key check sees the tokens as the constructor gets them.
    Receiver =
        case Unique of
            true -> key_fun(yamerl_parser:get_token_fun(Constr), [], #{});
            false -> yamerl_parser:get_token_fun(Constr)
        end,
    Hooked = yamerl_parser:set_token_fun(
        Constr,
        anchor_fun(Receiver, #{
            lines => Lines,
            marks => line_marks(Lines),
            anchors => flow_anchors(Lines),
            %% Positions of the anchors already handed over.
            moved => #{},
            %% The furthest position of any token so far.
            furthest => {0, 0},
            %% Whether the latest token was an anchor.
            anchored => false,
            selector => Selector
        })
    ),
    try
        Feed(Hooked, YamlStr)
    catch
        throw:{yamerl_exception, Errors} = Exception:Stack ->
            %% Set at the end of the stream, so absent when parsing stopped early.
            case get(yaml_stream_end) of
                {Constructor, Held} ->
                    case only_held_anchor_errors(Errors, Held) of
                        true -> Constructor(get_docs);
                        false -> erlang:raise(throw, Exception, Stack)
                    end;
                undefined ->
                    erlang:raise(throw, Exception, Stack)
            end
    end.

%%% A flow collection may turn out to be a mapping key (`[a, b]: c`), so yamerl
%%% holds back every token from its start to its end, and goes through all of
%%% them for each new one: the time grows with the square of the collection's
%%% size. YAML limits such a key to 1024 characters, so a longer collection is
%%% not one. yamerl does not use that, so the text is fed to it in chunks, and
%%% between chunks the candidates that have grown too long are withdrawn.
%%%
%%% When a withdrawn candidate is followed by a `:` after all, yamerl reports an
%%% error (a value that is not allowed there, or a collection right after
%%% another), never a value; `construct/3` then reads the text whole.

feed_text(Constr, <<Chunk:?CHUNK_BYTES/binary, Rest/binary>>) when Rest =/= <<>> ->
    {continue, Next} = yamerl_constr:next_chunk(Constr, Chunk),
    feed_text(expire_keys(Next), Rest);
feed_text(Constr, Last) ->
    yamerl_constr:last_chunk(Constr, Last).

%% Positions in yamerl 0.10.0's `#yamerl_parser{}` and `#impl_key{}`, whose
%% header cannot be included. Any other version is fed the text whole: slower,
%% which fails the tests of long texts, but never wrong. Check these positions
%% before changing `YAMERL_VERSION`.
-define(PARSER_CHARS_IDX, 9).
-define(PARSER_PARENT_COLLS, 20).
-define(PARSER_CUR_COLL, 21).
-define(PARSER_IK_STACK, 25).

expire_keys(Parser) when
    element(1, Parser) =:= yamerl_parser,
    is_integer(element(?PARSER_CHARS_IDX, Parser)),
    is_list(element(?PARSER_PARENT_COLLS, Parser)),
    is_tuple(element(?PARSER_CUR_COLL, Parser)),
    is_list(element(?PARSER_IK_STACK, Parser))
->
    case element(?PARSER_IK_STACK, Parser) of
        [Newest | Keys] ->
            Oldest = element(?PARSER_CHARS_IDX, Parser) - ?MAX_IMPLICIT_KEY,
            Colls = [element(?PARSER_CUR_COLL, Parser) | element(?PARSER_PARENT_COLLS, Parser)],
            setelement(?PARSER_IK_STACK, Parser, [Newest | expire_keys(Keys, Colls, Oldest)]);
        [] ->
            Parser
    end;
expire_keys(Parser) ->
    Parser.

%% `Keys` holds, innermost first, one entry for each open flow collection: the
%% candidate that it is a key. The pair in `[a: b]` counts as a collection of
%% its own in `Colls`, without an entry. Within a flow mapping a collection
%% that is no key's value is always a key, so its entry stays.
expire_keys(Keys, [Coll | Colls], Oldest) when
    element(1, Coll) =:= fcoll, element(2, Coll) =:= single_mapping
->
    expire_keys(Keys, Colls, Oldest);
expire_keys([Key | Keys], [Coll, Parent | Colls], Oldest) when element(1, Coll) =:= fcoll ->
    Key1 =
        case Key of
            {impl_key, true, false, Line, Column, Start, Token} when
                Start < Oldest,
                element(1, Parent) =:= bcoll orelse element(2, Parent) =:= sequence
            ->
                {impl_key, false, false, Line, Column, Start, Token};
            _ ->
                Key
        end,
    [Key1 | expire_keys(Keys, [Parent | Colls], Oldest)];
expire_keys(Keys, _Colls, _Oldest) ->
    Keys.

%% `Held` are the anchors handed over that yamerl never released: each explains
%% one "multiple anchor properties" error, at the next anchor after it.
only_held_anchor_errors(Errors, Held) ->
    Positions = lists:sort([
        {Name, L, C}
     || #yamerl_parsing_error{type = error, name = Name, line = L, column = C} <- Errors
    ]),
    explain(Positions, lists:sort(maps:keys(Held))).

explain([], _Held) ->
    true;
explain([{multiple_anchor_properties, L, C} | Errors], [First | Held]) when First < {L, C} ->
    explain(Errors, Held);
explain(_Errors, _Held) ->
    false.

%% Wraps the constructor's token function. It answers `ok` to keep itself, or
%% `{ok, NewFun}`; an atom is a query (`get_docs`), not a token.
anchor_fun(Fun, State) ->
    fun
        (Query) when is_atom(Query) ->
            Fun(Query);
        (#yamerl_anchor{line = L, column = C} = Token) ->
            #{moved := Moved, furthest := Furthest, selector := Selector} = State,
            case Moved of
                #{{L, C} := true} ->
                    {ok, anchor_fun(Fun, State#{moved := maps:remove({L, C}, Moved)})};
                _ when {L, C} < Furthest ->
                    %% A late anchor that was not recognised in the source.
                    unsupported(Selector, <<"anchor that cannot be placed">>, L);
                _ ->
                    {ok, anchor_fun(feed(Fun, Token), State#{anchored := true})}
            end;
        (#yamerl_stream_end{} = Token) ->
            Next = feed(Fun, Token),
            put(yaml_stream_end, {Next, maps:get(moved, State)}),
            {ok, anchor_fun(Next, State)};
        (Token) ->
            {Line, Column} = {element(2, Token), element(3, Token)},
            _ = put(yaml_line, Line),
            {Fun1, State1} =
                case anchor_for(Token, State) of
                    {AnchorColumn, AnchorLine, Name} ->
                        Anchor = #yamerl_anchor{
                            line = AnchorLine, column = AnchorColumn, name = Name
                        },
                        #{moved := Moved} = State,
                        {feed(Fun, Anchor), State#{
                            moved := Moved#{{AnchorLine, AnchorColumn} => true}
                        }};
                    none ->
                        {Fun, State}
                end,
            #{furthest := Furthest} = State1,
            {ok,
                anchor_fun(feed(Fun1, Token), State1#{
                    furthest := max(Furthest, {Line, Column}), anchored := false
                })}
    end.

%%% Duplicate mapping keys. yamerl keeps the last value of a repeated key, so
%%% the keys are compared as their tokens go past. `Stack` holds the open
%%% collections: `seq`, or `{map, ExpectingKey, KeysSeen}`. `Anchors` maps an
%%% anchor name to the scalar it names, for a key written as an alias; an
%%% anchor on its way to its node is held under `pending`. Keys that are
%%% themselves lists or mappings are not compared.
key_fun(Fun, Stack, Anchors) ->
    fun
        (Query) when is_atom(Query) ->
            Fun(Query);
        (Token) ->
            {Stack1, Anchors1} = scan_key(Token, Stack, Anchors),
            {ok, key_fun(feed(Fun, Token), Stack1, Anchors1)}
    end.

scan_key(#yamerl_doc_start{version = Version}, _Stack, _Anchors) ->
    %% A `%YAML 1.0` or `1.1` document reads more plain keys as booleans and
    %% numbers, so which schema applies is kept beside its anchors.
    {[], #{yaml11 => Version =:= {1, 0} orelse Version =:= {1, 1}}};
scan_key(#yamerl_anchor{name = Name}, Stack, Anchors) ->
    {Stack, Anchors#{pending => Name}};
scan_key(#yamerl_collection_start{kind = Kind}, Stack, Anchors) ->
    Frame =
        case Kind of
            mapping -> {map, false, #{}};
            sequence -> seq
        end,
    %% An anchor on a collection replaces an earlier scalar of that name.
    Anchors1 =
        case maps:take(pending, Anchors) of
            {Name, Rest} -> maps:remove(Name, Rest);
            error -> Anchors
        end,
    {[Frame | key_taken(Stack)], Anchors1};
scan_key(#yamerl_collection_end{}, [_ | Stack], Anchors) ->
    {Stack, Anchors};
scan_key(#yamerl_mapping_key{}, [{map, _, Seen} | Stack], Anchors) ->
    {[{map, true, Seen} | Stack], Anchors};
scan_key(#yamerl_mapping_value{}, Stack, Anchors) ->
    {key_taken(Stack), Anchors};
scan_key(#yamerl_scalar{line = Line, column = Column} = Token, Stack, Anchors) ->
    Yaml11 = maps:get(yaml11, Anchors, false),
    Scalar = {key_identity(Token, Yaml11), Token#yamerl_scalar.text},
    Anchors1 =
        case maps:take(pending, Anchors) of
            {Name, Rest} -> Rest#{Name => Scalar};
            error -> Anchors
        end,
    {compare_key(Scalar, Line, Column, Stack), Anchors1};
scan_key(#yamerl_alias{name = Name, line = Line, column = Column}, Stack, Anchors) ->
    case Anchors of
        #{Name := Scalar} -> {compare_key(Scalar, Line, Column, Stack), Anchors};
        _ -> {key_taken(Stack), Anchors}
    end;
scan_key(_Token, Stack, Anchors) ->
    {Stack, Anchors}.

key_taken([{map, true, Seen} | Stack]) -> [{map, false, Seen} | Stack];
key_taken(Stack) -> Stack.

compare_key({Identity, Text}, Line, Column, [{map, true, Seen} | Stack]) ->
    case Seen of
        #{Identity := true} ->
            Found = #{
                key => beamtalk_primitive:string_from_binary(
                    key_name(unicode:characters_to_binary(Text))
                ),
                line => Line,
                column => Column
            },
            _ = put(yaml_duplicates, [Found | reversed_duplicates()]),
            ok;
        _ ->
            ok
    end,
    [{map, false, Seen#{Identity => true}} | Stack];
compare_key(_Scalar, _Line, _Column, Stack) ->
    Stack.

reversed_duplicates() ->
    case get(yaml_duplicates) of
        undefined -> [];
        Found -> Found
    end.

%% Two keys are the same when they read as the same value: `a` and `"a"`, or
%% `1` and `0x1`, but not `1` and `"1"`. yamerl's schema for the document does
%% the reading; text that cannot be anything but a string is not handed to it.
key_identity(#yamerl_scalar{tag = #yamerl_tag{uri = Uri}, text = Text}, _Yaml11) when
    Uri =:= {non_specific, "!"}; Uri =:= "tag:yaml.org,2002:str"
->
    {string, Text};
key_identity(#yamerl_scalar{text = Text}, Yaml11) ->
    case may_be_typed(Text, Yaml11) of
        true -> read_key(Text, Yaml11);
        false -> {string, Text}
    end.

may_be_typed([], _Yaml11) ->
    true;
may_be_typed([First | _] = Text, Yaml11) ->
    (First >= $0 andalso First =< $9) orelse
        lists:member(First, "+-.~") orelse
        lists:member(Text, ["null", "Null", "NULL", "true", "True", "TRUE"]) orelse
        lists:member(Text, ["false", "False", "FALSE"]) orelse
        (Yaml11 andalso
            lists:member(string:lowercase(Text), ["y", "n", "yes", "no", "on", "off"])).

%% Plain decimal integers, the common numeric key, are read without a parse.
read_key([First | Rest] = Text, false) when First >= $1, First =< $9 ->
    case yamerl_node_int:base10_to_integer(Rest, First - $0) of
        error -> parse_key(Text, false);
        Integer -> Integer
    end;
read_key(Text, Yaml11) ->
    parse_key(Text, Yaml11).

parse_key([], _Yaml11) ->
    null;
parse_key(Text, Yaml11) ->
    Directive =
        case Yaml11 of
            true -> "%YAML 1.1\n--- ";
            false -> ""
        end,
    try yamerl_constr:string(unicode:characters_to_binary([Directive, Text])) of
        [Value] when is_number(Value); is_atom(Value) -> Value;
        _ -> {string, Text}
    catch
        _:_ -> {string, Text}
    end.

%% The anchor in the source that `Token` should have been given, if any.
anchor_for(#yamerl_collection_start{style = flow, line = L, column = C, kind = Kind}, State) ->
    case State of
        #{anchors := #{{L, C, Kind} := {Column, Name}}} -> {Column, L, Name};
        _ -> none
    end;
anchor_for(
    #yamerl_scalar{style = flow, substyle = plain, text = "", line = L, column = C},
    #{anchored := false, lines := Lines, marks := Marks}
) when L =< tuple_size(Lines) ->
    case text_at(L, C, Marks) of
        [Indicator | Rest] when
            Indicator =:= $:;
            Indicator =:= $-;
            Indicator =:= $?;
            Indicator =:= $,;
            Indicator =:= $[;
            Indicator =:= $\{
        ->
            empty_node_anchor(Rest, L, C + 1, Lines);
        Rest ->
            empty_node_anchor(Rest, L, C, Lines)
    end;
anchor_for(_Token, _State) ->
    none.

%% `Text` is what follows an empty node's position. Its anchor is the next
%% thing there (after blanks, comments, line breaks and tags), provided nothing
%% that could be the anchored node follows on the same line.
empty_node_anchor([C | Rest], Line, Column, Lines) when C =:= $\s; C =:= $\t ->
    empty_node_anchor(Rest, Line, Column + 1, Lines);
empty_node_anchor(Text, Line, _Column, Lines) when Text =:= []; hd(Text) =:= $# ->
    case Line < tuple_size(Lines) of
        true -> empty_node_anchor(element(Line + 1, Lines), Line + 1, 1, Lines);
        false -> none
    end;
empty_node_anchor([$! | _] = Text, Line, Column, Lines) ->
    {Rest, Column1} = skip_tags(Text, Column),
    empty_node_anchor(Rest, Line, Column1, Lines);
empty_node_anchor([$& | Rest], Line, Column, _Lines) ->
    {Name, After} = lists:splitwith(fun is_anchor_char/1, Rest),
    case skip_tags(After, Column + 1 + length(Name)) of
        {[], _} -> {Column, Line, Name};
        {[C | _], _} when C =:= $#; C =:= $,; C =:= $]; C =:= $\}; C =:= $: -> {Column, Line, Name};
        _ -> none
    end;
empty_node_anchor(_Text, _Line, _Column, _Lines) ->
    none.

feed(Fun, Token) ->
    case Fun(Token) of
        ok -> Fun;
        {ok, Next} -> Next
    end.

%% Every `&name [` and `&name {` in the source (a `!tag` may sit between), keyed
%% by the bracket's line, column and collection kind, as yamerl counts them.
%% A match inside a string or a comment is harmless: yamerl reports no flow
%% collection at that position.
flow_anchors(Lines) ->
    maps:from_list(
        lists:append([
            line_anchors(Text, N, 1, $\s)
         || {N, Text} <- lists:enumerate(tuple_to_list(Lines))
        ])
    ).

line_anchors([$& | Rest], Line, Column, Prev) when
    Prev =:= $\s;
    Prev =:= $\t;
    Prev =:= $[;
    Prev =:= $\{;
    Prev =:= $,;
    Prev =:= $:
->
    {Name, After} = lists:splitwith(fun is_anchor_char/1, Rest),
    AfterColumn = Column + 1 + length(Name),
    Found =
        case skip_tags(After, AfterColumn) of
            {[$[ | _], C} -> [{{Line, C, sequence}, {Column, Name}}];
            {[$\{ | _], C} -> [{{Line, C, mapping}, {Column, Name}}];
            _ -> []
        end,
    Found ++ line_anchors(After, Line, AfterColumn, $&);
line_anchors([C | Rest], Line, Column, _Prev) ->
    line_anchors(Rest, Line, Column + 1, C);
line_anchors([], _Line, _Column, _Prev) ->
    [].

is_anchor_char(C) -> not lists:member(C, " \t[]{},").

%% Skips blanks and `!tag` properties, keeping count of the column.
skip_tags([C | Rest], Column) when C =:= $\s; C =:= $\t ->
    skip_tags(Rest, Column + 1);
skip_tags([$! | _] = Text, Column) ->
    {Tag, Rest} = lists:splitwith(fun(C) -> C =/= $\s andalso C =/= $\t end, Text),
    skip_tags(Rest, Column + length(Tag));
skip_tags(Text, Column) ->
    {Text, Column}.

-doc """
Unwrap a {yamerl_doc, Node} document wrapper.
""".
-spec unwrap_doc(term()) -> term().
unwrap_doc({yamerl_doc, Node}) -> Node;
unwrap_doc(Node) -> Node.
-doc """
Convert a yamerl detailed node to a Beamtalk value.

yamerl detailed nodes are tagged tuples with type information.
This converter handles all standard YAML types. Unsupported node types
(anchors, aliases, custom tags) raise a parse_error.
The Selector parameter is used for error attribution (parse: vs parseAll:).
""".
-spec convert_node(term(), atom(), dictionary | ordered) -> term().
convert_node({yamerl_str, _, _, _, Charlist}, Selector, _Shape) ->
    %% Strings are returned as charlists in yamerl detailed mode.
    %% Use unicode:characters_to_binary/1 (not list_to_binary/1) to safely
    %% handle codepoints > 255, which list_to_binary/1 would crash on.
    string_node(Charlist, Selector);
convert_node({yamerl_int, _, _, _, Value}, _Selector, _Shape) ->
    Value;
convert_node({yamerl_float, _, _, _, Value}, _Selector, _Shape) ->
    Value;
convert_node({yamerl_bool, _, _, _, true}, _Selector, _Shape) ->
    true;
convert_node({yamerl_bool, _, _, _, false}, _Selector, _Shape) ->
    false;
convert_node({yamerl_null, _, _, _}, _Selector, _Shape) ->
    nil;
convert_node({yamerl_seq, _, _, _, Items, _Count}, Selector, Shape) ->
    [convert_node(Item, Selector, Shape) || Item <- Items];
convert_node({yamerl_map, _, _, _, Pairs}, Selector, Shape) ->
    Entries = [
        {convert_node(K, Selector, Shape), convert_node(V, Selector, Shape)}
     || {K, V} <- Pairs
    ],
    case Shape of
        dictionary -> maps:from_list(Entries);
        ordered -> ordered_mapping(Entries)
    end;
convert_node(Other, Selector, _Shape) ->
    %% Fallback for unsupported node types: anchors, aliases, custom tags.
    %% Log only the node type tag to avoid exposing potentially sensitive values
    %% from YAML files (e.g. API keys, passwords) in log output.
    NodeType = element(1, Other),
    ?LOG_WARNING("yaml_native: unsupported yamerl node type", #{node_type => NodeType}),
    Error0 = beamtalk_error:new(parse_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_details(Error1, #{node_type => NodeType}),
    Error3 = beamtalk_error:with_hint(
        Error2,
        <<"YAML anchors/aliases and custom tags are not supported">>
    ),
    beamtalk_error:raise(Error3).

%% A `YamlMapping`: the keys in the order they are first written and, as for a
%% Dictionary, the last value of a repeated one.
ordered_mapping(Entries) ->
    {Reversed, Table} = lists:foldl(
        fun({Key, Value}, {Order, Seen}) ->
            case Seen of
                #{Key := _} -> {Order, Seen#{Key := Value}};
                _ -> {[Key | Order], Seen#{Key => Value}}
            end
        end,
        {[], #{}},
        Entries
    ),
    #{'$beamtalk_class' => 'YamlMapping', order => lists:reverse(Reversed), table => Table}.

-doc """
Construct a validated String from a yamerl string scalar (BT-4171).

This is Yaml's native text boundary: string leaves and mapping keys are
constructed as validated Strings rather than binaries that merely sniff
as text.

Conversion can fail two ways, both answered as a `Yaml` `parse_error`
naming `Selector` (which `parse:/1` / `parseAll:/1` report as `Result
error:`):

- `unicode:characters_to_binary/1` answers `{error, _, _}` /
  `{incomplete, _, _}` for unrepresentable code points — previously that
  tuple leaked into the parsed result as a non-String value;
- the converted binary is checked with
  `beamtalk_primitive:is_utf8/1` (the same check as
  `beamtalk_binary:check_utf8/1`, already released — reused here rather
  than duplicating validation logic) and rejected when it is not valid
  UTF-8.

yamerl pre-validates its input and throws before a malformed scalar can
reach this function, so the failure arms are defense-in-depth and the
explicit seam the BT-4170 dispatch flip will build on. Hints carry no
values, matching this module's policy of never logging scalar content.
""".
-spec string_node(term(), atom()) -> beamtalk_string:t().
string_node(Charlist, Selector) when is_list(Charlist) ->
    case unicode:characters_to_binary(Charlist) of
        Bin when is_binary(Bin) ->
            case beamtalk_primitive:is_utf8(Bin) of
                true ->
                    %% BT-4173: the flip seam — validated text answers
                    %% a tagged String so class_of/1 answers String.
                    beamtalk_primitive:string_from_binary(Bin);
                false ->
                    raise_string_error(
                        Selector, <<"YAML string is not valid UTF-8">>
                    )
            end;
        {error, _, _} ->
            raise_string_error(
                Selector, <<"YAML string contains code points that cannot be encoded as UTF-8">>
            );
        {incomplete, _, _} ->
            raise_string_error(
                Selector, <<"YAML string ends in the middle of a character">>
            )
    end;
string_node(_NotList, Selector) ->
    raise_string_error(
        Selector, <<"YAML string node does not contain a character list">>
    ).

-doc "Raise a `Yaml` `parse_error` for a malformed string scalar.".
-spec raise_string_error(atom(), binary()) -> no_return().
raise_string_error(Selector, Hint) ->
    Error0 = beamtalk_error:new(parse_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_hint(Error1, Hint),
    beamtalk_error:raise(Error2).

%%% ============================================================================
%%% Internal Functions — Guarding yamerl's silent wrong values (yaml-test-suite)
%%% ============================================================================
%%%
%%% yamerl accepts a few constructs and answers a wrong value for them.
%%% `guard_docs/3` runs on yamerl's output, before conversion, and either
%%% corrects the value or raises an `unsupported_construct` error:
%%%
%%% - Corrected, because yamerl's output identifies the mistake: an alias to an
%%%   empty anchor (`a: &x` then `b: *x`) comes back as the key's own text, and
%%%   the stream `-` comes back as the integer 0.
%%% - Raised, because the text yamerl needed is already gone (folded and
%%%   literal block scalar whitespace, escaped tabs, tabs before a flow
%%%   collection, a tab-only line before a document marker). The source is read
%%%   only to recognise the construct at the position yamerl reports for a
%%%   node; it is never re-parsed to produce a value.
%%%
%%% Anything the guard does not recognise is left exactly as yamerl answered.

-spec guard_docs(binary(), [term()], atom()) -> [term()].
guard_docs(Source, Docs, Selector) ->
    case string:trim(Source, trailing, " \t\r\n") of
        <<"-">> ->
            %% yamerl answers the integer 0 for a stream holding just `-`.
            [{yamerl_seq, yamerl_node_seq, "tag:yaml.org,2002:seq", [], [nil_node()], 1}];
        _ ->
            Lines = source_lines(Source),
            Marks = line_marks(Lines),
            lists:foreach(fun(Doc) -> guard_root(Doc, Lines, Marks, Selector) end, Docs),
            Docs
    end.

%% A node standing for YAML null; `convert_node/2` turns it into `nil`.
nil_node() ->
    {yamerl_null, yamerl_node_null, "tag:yaml.org,2002:null", []}.

%% Source as a tuple of lines (lists of code points), indexed from 1 like
%% yamerl's `{line, N}` and `{column, N}`.
source_lines(Source) ->
    Text =
        case unicode:characters_to_list(Source) of
            %% yamerl does not count a byte order mark as a column.
            [16#FEFF | L] -> L;
            L when is_list(L) -> L;
            _ -> []
        end,
    %% yamerl breaks lines at CR LF, LF and a lone CR.
    Unix = lists:flatten(string:replace(Text, "\r\n", "\n", all)),
    Broken = lists:flatten(string:replace(Unix, "\r", "\n", all)),
    list_to_tuple(string:split(Broken, "\n", all)).

%% For each line, the text from every 64th column on, so that the text at a
%% column of a very long line is found without walking the line up to it.
line_marks(Lines) ->
    list_to_tuple([list_to_tuple(marks(Line)) || Line <- tuple_to_list(Lines)]).

marks(Text) ->
    case drop(?MARK_STEP, Text) of
        [] -> [Text];
        Rest -> [Text | marks(Rest)]
    end.

%% The text of a line from `Column` on; empty past its end.
text_at(Line, Column, Marks) ->
    LineMarks = element(Line, Marks),
    case (Column - 1) div ?MARK_STEP + 1 of
        N when N =< tuple_size(LineMarks) ->
            drop((Column - 1) rem ?MARK_STEP, element(N, LineMarks));
        _ ->
            []
    end.

drop(N, [_ | Rest]) when N > 0 -> drop(N - 1, Rest);
drop(_, Text) -> Text.

guard_root({yamerl_null, _, _, Pres}, Lines, _Marks, Selector) ->
    %% A null document positioned on a line holding only blanks and a tab:
    %% yamerl read the tab as the start of a document.
    case node_line(Pres, Lines) of
        {Line, Text} ->
            case lists:member($\t, Text) andalso string:trim(Text, both, " \t") =:= [] of
                true ->
                    unsupported(
                        Selector, <<"tab on a blank line before a document marker">>, Line
                    );
                false ->
                    ok
            end;
        none ->
            ok
    end;
guard_root(Node, Lines, Marks, Selector) ->
    guard_node(Node, -1, Lines, Marks, Selector).

guard_node({yamerl_map, _, _, Pres, Pairs}, _Parent, Lines, Marks, Selector) ->
    Indent = node_column(Pres) - 1,
    lists:foreach(
        fun({K, V}) ->
            guard_node(K, Indent, Lines, Marks, Selector),
            guard_node(V, Indent, Lines, Marks, Selector)
        end,
        Pairs
    );
guard_node({yamerl_seq, _, _, Pres, Items, _}, _Parent, Lines, Marks, Selector) ->
    Indent = node_column(Pres) - 1,
    lists:foreach(fun(I) -> guard_node(I, Indent, Lines, Marks, Selector) end, Items);
guard_node({yamerl_str, _, _, Pres, _}, ParentIndent, Lines, Marks, Selector) ->
    case node_line(Pres, Lines) of
        {Line, _} ->
            Rest = skip_properties(text_at(Line, node_column(Pres), Marks)),
            guard_scalar(Rest, Line, ParentIndent, Lines, Selector);
        none ->
            ok
    end;
guard_node(_Other, _Parent, _Lines, _Marks, _Selector) ->
    ok.

%% What the scalar's first character says about its style.
guard_scalar([C | _], Line, _Parent, _Lines, Selector) when C =:= $[; C =:= $\{ ->
    %% No plain scalar starts with a flow indicator: a tab before a flow
    %% collection made yamerl read the whole collection as text.
    unsupported(Selector, <<"tab before a flow collection">>, Line);
guard_scalar([$" | _] = Rest, Line, _Parent, Lines, Selector) ->
    case double_quoted_has_escaped_tab(Rest, Line, Lines) of
        true -> unsupported(Selector, <<"escaped tab in a double-quoted scalar">>, Line);
        false -> ok
    end;
guard_scalar([C | Header], Line, Parent, Lines, Selector) when C =:= $>; C =:= $| ->
    guard_block_scalar(C, Header, Line, Parent, Lines, Selector);
guard_scalar(_, _Line, _Parent, _Lines, _Selector) ->
    ok.

%% Skip `!tag` and `&anchor` properties in front of a scalar.
skip_properties([C | _] = Text) when C =:= $!; C =:= $& ->
    skip_properties(string:trim(lists:dropwhile(fun(X) -> X =/= $\s end, Text), leading, " "));
skip_properties(Text) ->
    Text.

node_column(Pres) -> proplists:get_value(column, Pres, 1).

node_line(Pres, Lines) ->
    case proplists:get_value(line, Pres) of
        N when is_integer(N), N >= 1, N =< tuple_size(Lines) -> {N, element(N, Lines)};
        _ -> none
    end.

%% Scans a double-quoted scalar (starting at its opening quote, possibly over
%% several lines) for a backslash and a literal tab ending a line.
double_quoted_has_escaped_tab([$" | Rest], Line, Lines) ->
    scan_dq(Rest, Line, Lines).

scan_dq([$\\, $\t | Rest], Line, Lines) ->
    %% An escaped tab is only mishandled at the end of a line (a tab inside a
    %% line is read correctly).
    case lists:all(fun(C) -> C =:= $\s orelse C =:= $\t end, Rest) of
        true -> true;
        false -> scan_dq(Rest, Line, Lines)
    end;
scan_dq([$\\, _ | Rest], Line, Lines) ->
    scan_dq(Rest, Line, Lines);
scan_dq([$" | _], _Line, _Lines) ->
    false;
scan_dq([_ | Rest], Line, Lines) ->
    scan_dq(Rest, Line, Lines);
scan_dq([], Line, Lines) when Line < tuple_size(Lines) ->
    scan_dq(element(Line + 1, Lines), Line + 1, Lines);
scan_dq([], _Line, _Lines) ->
    false.

%% A block scalar (`|` literal, `>` folded). yamerl folds a more-indented line
%% (one starting with a blank after the indentation) into the regular line
%% right after it, where YAML keeps the line break, and drops a final line made
%% only of blanks that has no line break. Both change the value, so both raise.
guard_block_scalar(Style, Header, Line, Parent, Lines, Selector) ->
    Body = body_lines(Line + 1, Lines),
    Indent = block_indent(Header, Parent, Body),
    Content = take_body(Body, Indent, Parent),
    case Style =:= $> andalso folds_into_regular_line(Content, Indent) of
        true ->
            unsupported(Selector, <<"folded block scalar with more-indented lines">>, Line);
        false ->
            case ends_in_blank_line_without_break(Content, Line, Lines) of
                true ->
                    unsupported(
                        Selector,
                        <<"block scalar ending in a line of only whitespace with no line break">>,
                        Line
                    );
                false ->
                    ok
            end
    end.

body_lines(From, Lines) ->
    [element(N, Lines) || N <- lists:seq(From, tuple_size(Lines))].

%% The indentation of the scalar's text: the explicit indicator digit added to
%% the parent's indentation, else that of the first line that is not blank.
block_indent(Header, Parent, Body) ->
    case [D || D <- Header, D >= $1, D =< $9] of
        [D | _] ->
            max(Parent, 0) + (D - $0);
        [] ->
            case [L || L <- Body, string:trim(L, both, " ") =/= []] of
                [First | _] -> leading_spaces(First);
                [] -> 0
            end
    end.

leading_spaces(Line) -> length(lists:takewhile(fun(C) -> C =:= $\s end, Line)).

%% Lines of the scalar: blank lines, and lines indented at least `Indent`,
%% up to the first line that is neither (or a document marker).
take_body(Body, Indent, Parent) when Indent =< Parent ->
    %% No text under the header: only blank lines can belong to it.
    lists:takewhile(fun(L) -> string:trim(L, both, " ") =:= [] end, Body);
take_body(Body, Indent, _Parent) ->
    lists:takewhile(
        fun(L) ->
            Blank = string:trim(L, both, " ") =:= [],
            Marker = document_marker(L),
            (not Marker) andalso (Blank orelse leading_spaces(L) >= Indent)
        end,
        Body
    ).

%% A more-indented line directly followed by a regular (not blank, not
%% more-indented) line.
folds_into_regular_line([A, B | Rest], Indent) ->
    (more_indented(A, Indent) andalso regular_line(B, Indent)) orelse
        folds_into_regular_line([B | Rest], Indent);
folds_into_regular_line(_, _Indent) ->
    false.

regular_line(L, Indent) ->
    string:trim(L, both, " ") =/= [] andalso not more_indented(L, Indent).

%% `---` or `...` at the start of a line, followed by a blank or the line end:
%% `---text` is content, not a marker.
document_marker([A, A, A | Rest]) when A =:= $-; A =:= $. ->
    Rest =:= [] orelse hd(Rest) =:= $\s orelse hd(Rest) =:= $\t;
document_marker(_) ->
    false.

%% Text after the indentation starts with a blank: a more-indented line.
more_indented(L, Indent) ->
    case lists:nthtail(min(Indent, length(L)), L) of
        [C | _] -> C =:= $\s orelse C =:= $\t;
        [] -> false
    end.

ends_in_blank_line_without_break(Content, Line, Lines) ->
    case Content of
        [] ->
            false;
        _ ->
            Last = lists:last(Content),
            ReachesEnd = Line + length(Content) =:= tuple_size(Lines),
            NoBreak = element(tuple_size(Lines), Lines) =:= Last,
            ReachesEnd andalso NoBreak andalso Last =/= [] andalso
                string:trim(Last, both, " \t") =:= []
    end.

-spec unsupported(atom(), binary(), pos_integer()) -> no_return().
unsupported(Selector, Feature, Line) ->
    Error0 = beamtalk_error:new(unsupported_construct, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, Selector),
    Error2 = beamtalk_error:with_details(Error1, #{
        feature => beamtalk_primitive:string_from_binary(Feature), line => Line
    }),
    Error3 = beamtalk_error:with_hint(
        Error2,
        <<"Unsupported YAML construct: ", Feature/binary>>
    ),
    throw({yaml_unsupported, Error3}).

%%% ============================================================================
%%% Internal Functions — Generation
%%% ============================================================================

-doc """
Prepare a Beamtalk value for YAML encoding.

Beamtalk uses `nil` for null; YAML generator expects `null`.
Maps with `$beamtalk_class` tags are stripped of metadata.

Custom objects (Value instances, actors, ...) that implement `asYaml`
are converted via that hook (mirrors `asJson`, BT-2818): the hook's return
value is prepared recursively, so it may itself contain further `asYaml`
objects. Tagged maps whose class does not implement `asYaml` keep the
legacy behaviour of encoding their user fields directly as a YAML mapping.
""".
-spec prepare_for_encode(term()) -> term().
prepare_for_encode(Value) ->
    prepare_for_encode(Value, []).

-doc """
Same as `prepare_for_encode/1`, threading `Seen` — the receivers whose
`asYaml` hook is currently being resolved higher up this call chain.

Only actors can produce a cycle (Value instances are immutable, so a
Beamtalk value can never contain itself): actor A's `asYaml` embedding
actor B, whose `asYaml` embeds A back, would otherwise recurse until the
process runs out of stack. `Seen` is extended only at the point a hook is
about to be invoked (`try_as_yaml_hook/2`), so plain Dictionary/List
recursion is unaffected.
""".
-spec prepare_for_encode(term(), [term()]) -> term().
prepare_for_encode(nil, _Seen) ->
    null;
prepare_for_encode(Map, Seen) when is_map(Map) ->
    case beamtalk_tagged_map:class_of(Map) of
        undefined ->
            encode_map_fields(Map, Seen);
        'Dictionary' ->
            encode_map_fields(Map, Seen);
        _Class ->
            case try_as_yaml_hook(Map, Seen) of
                {ok, Prepared} -> Prepared;
                no_hook -> encode_map_fields(Map, Seen)
            end
    end;
prepare_for_encode(List, Seen) when is_list(List) ->
    [prepare_for_encode(E, Seen) || E <- List];
prepare_for_encode(true, _Seen) ->
    true;
prepare_for_encode(false, _Seen) ->
    false;
prepare_for_encode(V, _Seen) when is_integer(V) -> V;
prepare_for_encode(V, _Seen) when is_float(V) -> V;
prepare_for_encode({beamtalk_string, Bin}, _Seen) when is_binary(Bin) ->
    %% BT-4173: a String emits as its bytes (bare binaries — Binary
    %% values — pass through unchanged below).
    Bin;
prepare_for_encode(V, _Seen) when is_binary(V) -> V;
prepare_for_encode(V, _Seen) when is_atom(V) ->
    %% Convert atoms (symbols) to strings for YAML compatibility
    atom_to_binary(V, utf8);
prepare_for_encode(Other, Seen) ->
    case try_as_yaml_hook(Other, Seen) of
        {ok, Prepared} ->
            Prepared;
        no_hook ->
            %% No selector — callers add the correct one via their catch blocks
            Error0 = beamtalk_error:new(type_error, 'Yaml'),
            Error1 = beamtalk_error:with_details(Error0, #{value => Other}),
            Error2 = beamtalk_error:with_hint(
                Error1,
                <<
                    "Only Dictionary, List, String, Integer, Float, Boolean, and nil "
                    "convert to YAML natively; implement asYaml to give this class "
                    "a YAML representation"
                >>
            ),
            beamtalk_error:raise(Error2)
    end.

-doc """
Encode a map's entries as a YAML mapping, stripping the `$beamtalk_class` tag.
""".
-spec encode_map_fields(map(), [term()]) -> map().
encode_map_fields(Map, Seen) ->
    Cleaned = maps:remove('$beamtalk_class', Map),
    maps:from_list([
        {prepare_map_key(K), prepare_for_encode(V, Seen)}
     || {K, V} <- maps:to_list(Cleaned)
    ]).

-doc """
Prepare a map key for YAML emission (BT-4173): String keys arrive
tagged — unwrap to bytes. Every other key passes through to
`render_key/1` exactly as before.
""".
-spec prepare_map_key(term()) -> term().
prepare_map_key({beamtalk_string, Bin}) when is_binary(Bin) -> Bin;
prepare_map_key(K) -> K.

-doc """
Dispatch the `asYaml` conversion hook on a custom object (mirrors `asJson`).

Returns `{ok, Prepared}` when the object understands `asYaml`, `no_hook`
otherwise. Uses `beamtalk_message_dispatch` (the unified send entry point)
so the check and the call behave exactly like Beamtalk-level
`value respondsTo: #asYaml` / `value asYaml` for every receiver shape —
value-type tagged maps and live actors alike.

A receiver already in `Seen` — either because its hook returned itself
directly, or because it reappears deeper inside its own YAML output via
one or more intermediate objects — raises a type error instead of
recursing forever.
""".
-spec try_as_yaml_hook(term(), [term()]) -> {ok, term()} | no_hook.
try_as_yaml_hook(Value, Seen) ->
    case lists:member(Value, Seen) of
        true ->
            Error0 = beamtalk_error:new(type_error, 'Yaml'),
            Error1 = beamtalk_error:with_details(Error0, #{value => Value}),
            Error2 = beamtalk_error:with_hint(
                Error1,
                <<
                    "asYaml produced a cycle: this object reappeared inside "
                    "its own YAML output"
                >>
            ),
            beamtalk_error:raise(Error2);
        false ->
            case beamtalk_message_dispatch:send(Value, 'respondsTo:', ['asYaml']) of
                true ->
                    Yaml = beamtalk_message_dispatch:send(Value, 'asYaml', []),
                    {ok, prepare_for_encode(Yaml, [Value | Seen])};
                _ ->
                    no_hook
            end
    end.

-doc """
Generate YAML in flow style from a prepared Erlang term.

Flow-style YAML is valid YAML 1.2 and is parseable by yamerl.
All string values and map keys are double-quoted for unambiguous round-trip.
""".
-spec generate_flow(term()) -> binary().
generate_flow(null) ->
    <<"null">>;
generate_flow(true) ->
    <<"true">>;
generate_flow(false) ->
    <<"false">>;
generate_flow(N) when is_integer(N) -> integer_to_binary(N);
generate_flow(F) when is_float(F) -> float_to_binary(F, [short]);
generate_flow(B) when is_binary(B) -> yaml_double_quote(B);
generate_flow(Map) when is_map(Map), map_size(Map) =:= 0 -> <<"{}">>;
generate_flow(Map) when is_map(Map) ->
    Pairs = [
        <<(render_key(K))/binary, ": ", (generate_flow(V))/binary>>
     || {K, V} <- maps:to_list(Map)
    ],
    <<"{", (iolist_to_binary(lists:join(<<", ">>, Pairs)))/binary, "}">>;
generate_flow([]) ->
    <<"[]">>;
generate_flow(List) when is_list(List) ->
    Items = [generate_flow(Item) || Item <- List],
    <<"[", (iolist_to_binary(lists:join(<<", ">>, Items)))/binary, "]">>.

-doc """
Generate YAML in block style from a prepared Erlang term (used by `prettyPrint:`).

Block style is idiomatic, indented YAML: mappings are `key: value` lines
and sequences are `- item` lines, nested by two-space indentation, with no
`{}`/`[]` delimiters. Empty containers and scalars still render inline via
`generate_flow/1` — block style has no natural representation for them.

A non-empty container nested as a list item has its first line folded onto
the `- ` marker (e.g. `- name: Ada` rather than a separate line per YAML
convention), matching how most YAML tools render lists of mappings.
""".
-spec generate_block(term()) -> binary().
generate_block(Value) ->
    case block_shape(Value) of
        {scalar, Bin} -> Bin;
        container -> iolist_to_binary(lists:join(<<"\n">>, block_lines(Value, 0)))
    end.

%% Distinguish scalars (and empty containers, rendered inline via
%% generate_flow/1) from non-empty containers (rendered as a multi-line block).
-spec block_shape(term()) -> {scalar, binary()} | container.
block_shape(Map) when is_map(Map), map_size(Map) =:= 0 -> {scalar, <<"{}">>};
block_shape(List) when is_list(List), List =:= [] -> {scalar, <<"[]">>};
block_shape(Map) when is_map(Map) -> container;
block_shape(List) when is_list(List) -> container;
block_shape(Other) -> {scalar, generate_flow(Other)}.

-spec block_lines(term(), non_neg_integer()) -> [binary()].
block_lines(Map, Depth) when is_map(Map) ->
    lists:flatmap(fun({K, V}) -> map_entry_lines(K, V, Depth) end, maps:to_list(Map));
block_lines(List, Depth) when is_list(List) ->
    lists:flatmap(fun(Item) -> list_item_lines(Item, Depth) end, List).

-spec map_entry_lines(term(), term(), non_neg_integer()) -> [binary()].
map_entry_lines(K, V, Depth) ->
    KeyBin = render_key(K),
    case block_shape(V) of
        {scalar, Bin} ->
            [<<(block_indent(Depth))/binary, KeyBin/binary, ": ", Bin/binary>>];
        container ->
            [<<(block_indent(Depth))/binary, KeyBin/binary, ":">> | block_lines(V, Depth + 1)]
    end.

-spec list_item_lines(term(), non_neg_integer()) -> [binary()].
list_item_lines(Item, Depth) ->
    case block_shape(Item) of
        {scalar, Bin} ->
            [<<(block_indent(Depth))/binary, "- ", Bin/binary>>];
        container ->
            [SubFirst | SubRest] = block_lines(Item, Depth + 1),
            ChildIndentSize = byte_size(block_indent(Depth + 1)),
            <<_:ChildIndentSize/binary, Trimmed/binary>> = SubFirst,
            First = <<(block_indent(Depth))/binary, "- ", Trimmed/binary>>,
            [First | SubRest]
    end.

-spec block_indent(non_neg_integer()) -> binary().
block_indent(0) -> <<>>;
block_indent(N) -> binary:copy(<<"  ">>, N).

-doc """
Render a map key for YAML flow output.

Typed scalar keys (integer, float, boolean, nil) are emitted unquoted so
a parse → generate round-trip preserves key types. String and atom keys
are double-quoted to prevent ambiguity with YAML reserved words.
""".
-spec render_key(term()) -> binary().
render_key(nil) -> <<"null">>;
render_key(true) -> <<"true">>;
render_key(false) -> <<"false">>;
render_key(K) when is_integer(K) -> integer_to_binary(K);
render_key(K) when is_float(K) -> float_to_binary(K, [short]);
render_key(K) when is_atom(K) -> yaml_double_quote(atom_to_binary(K, utf8));
render_key(K) when is_binary(K) -> yaml_double_quote(K).

-doc """
Wrap a binary in double quotes, escaping internal special characters.
""".
-spec yaml_double_quote(binary()) -> binary().
yaml_double_quote(B) when is_binary(B) ->
    Escaped = escape_yaml_string(B),
    <<$", Escaped/binary, $">>.

-doc """
Escape special characters in a binary for YAML output.
""".
-spec escape_yaml_string(binary()) -> binary().
escape_yaml_string(B) ->
    B1 = binary:replace(B, <<"\\">>, <<"\\\\">>, [global]),
    B2 = binary:replace(B1, <<"\"">>, <<"\\\"">>, [global]),
    B3 = binary:replace(B2, <<"\n">>, <<"\\n">>, [global]),
    B4 = binary:replace(B3, <<"\r">>, <<"\\r">>, [global]),
    binary:replace(B4, <<"\t">>, <<"\\t">>, [global]).
