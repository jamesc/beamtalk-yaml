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
""".

-export(['parse:'/1, 'parseAll:'/1, 'generate:'/1, 'prettyPrint:'/1, 'parseFile:'/1]).
-export([parse/1, parseAll/1, generate/1, prettyPrint/1, parseFile/1]).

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
    case parse_yaml_string(YamlStr, 'parse:') of
        {error, _} = Err ->
            beamtalk_result:from_tagged_tuple(Err);
        {ok, Docs} ->
            try
                Value =
                    case Docs of
                        [] -> nil;
                        [Doc | _] -> convert_node(Doc, 'parse:')
                    end,
                beamtalk_result:from_tagged_tuple({ok, Value})
            catch
                error:#{error := #beamtalk_error{}} = E ->
                    beamtalk_result:from_tagged_tuple({error, maps:get(error, E)})
            end
    end;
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
    case parse_yaml_string(YamlStr, 'parseAll:') of
        {error, _} = Err ->
            beamtalk_result:from_tagged_tuple(Err);
        {ok, Docs} ->
            try
                beamtalk_result:from_tagged_tuple(
                    {ok, [convert_node(Doc, 'parseAll:') || Doc <- Docs]}
                )
            catch
                error:#{error := #beamtalk_error{}} = E ->
                    beamtalk_result:from_tagged_tuple({error, maps:get(error, E)})
            end
    end;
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
    case file:read_file(Path) of
        {ok, Content} ->
            'parse:'(Content);
        {error, Reason} ->
            Error0 = beamtalk_error:new(parse_error, 'Yaml'),
            Error1 = beamtalk_error:with_selector(Error0, 'parseFile:'),
            Error2 = beamtalk_error:with_details(Error1, #{path => Path, reason => Reason}),
            Error3 = beamtalk_error:with_hint(
                Error2, <<"Check that the file exists and is readable">>
            ),
            beamtalk_result:from_tagged_tuple({error, Error3})
    end;
'parseFile:'(_) ->
    Error0 = beamtalk_error:new(type_error, 'Yaml'),
    Error1 = beamtalk_error:with_selector(Error0, 'parseFile:'),
    Error2 = beamtalk_error:with_hint(Error1, <<"Argument must be a String">>),
    beamtalk_error:raise(Error2).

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

%%% ============================================================================
%%% Internal Functions — Parsing
%%% ============================================================================
-doc """
Parse a YAML binary using yamerl detailed mode.

Returns `{ok, Docs}` or `{error, #beamtalk_error{}}`.

Uses `{detailed_constr, true}` to get typed yamerl node records, which
allows reliable type-safe conversion without the string/sequence ambiguity
present in simplified mode.

Ensures yamerl is started before use. The test runner does not start OTP
applications via application:ensure_all_started, so yamerl must be started
lazily here.
""".
-spec parse_yaml_string(binary(), atom()) -> {ok, [term()]} | {error, #beamtalk_error{}}.
parse_yaml_string(YamlStr, Selector) ->
    case ensure_yamerl_started(Selector) of
        {error, _} = Err ->
            Err;
        ok ->
            try
                Docs = construct_with_timeout(YamlStr, Selector),
                {ok, guard_docs(YamlStr, [unwrap_doc(D) || D <- Docs], Selector)}
            catch
                throw:{yaml_unsupported, Unsupported} ->
                    {error, Unsupported};
                error:#{error := #beamtalk_error{}} = E:_ ->
                    error(E);
                throw:{yamerl_exception, _} = Ex ->
                    Error0 = beamtalk_error:new(parse_error, 'Yaml'),
                    Error1 = beamtalk_error:with_selector(Error0, Selector),
                    Error2 = beamtalk_error:with_details(Error1, #{reason => Ex}),
                    Error3 = beamtalk_error:with_hint(
                        Error2, <<"Check that the string is valid YAML">>
                    ),
                    {error, Error3};
                _:Reason ->
                    Error0 = beamtalk_error:new(parse_error, 'Yaml'),
                    Error1 = beamtalk_error:with_selector(Error0, Selector),
                    Error2 = beamtalk_error:with_details(Error1, #{reason => Reason}),
                    Error3 = beamtalk_error:with_hint(
                        Error2, <<"Check that the string is valid YAML">>
                    ),
                    {error, Error3}
            end
    end.

%% yamerl never returns on some malformed flow collections (for example `[:`,
%% `{:` and `- [:`). Run it in a throwaway process and give up after
%% ?PARSE_TIMEOUT_MS, so `parse:` answers a `Result error:` for any text.
%% A worker's own exception is re-raised here so callers see it as before.
%% The cap is a deliberate tradeoff: a valid document that takes longer than
%% 2 s to parse (huge input, heavily loaded node) answers a `Result error:`.
%% The worker also kills itself at the deadline, so it cannot outlive a caller
%% that dies mid-parse.
-define(PARSE_TIMEOUT_MS, 2000).
-spec construct_with_timeout(binary(), atom()) -> list().
construct_with_timeout(YamlStr, Selector) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() ->
        spawn_watchdog(self(), ?PARSE_TIMEOUT_MS + 500),
        Result =
            try
                {ok, construct(YamlStr, Selector)}
            catch
                Class:Reason:Stack -> {raised, Class, Reason, Stack}
            end,
        Parent ! {Ref, Result}
    end),
    receive
        {Ref, {ok, Docs}} ->
            erlang:demonitor(MRef, [flush]),
            Docs;
        {Ref, {raised, Class, Reason, Stack}} ->
            erlang:demonitor(MRef, [flush]),
            erlang:raise(Class, Reason, Stack);
        {'DOWN', MRef, process, Pid, Reason} ->
            erlang:error({yamerl_crashed, Reason})
    after ?PARSE_TIMEOUT_MS ->
        exit(Pid, kill),
        erlang:demonitor(MRef, [flush]),
        receive
            {Ref, _} -> ok
        after 0 -> ok
        end,
        erlang:error(yamerl_timeout)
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

-spec construct(binary(), atom()) -> list().
construct(YamlStr, Selector) ->
    Constr = yamerl_constr:new(string, [{detailed_constr, true}]),
    %% Only text with an `&` can hold an anchor.
    Lines =
        case binary:match(YamlStr, <<"&">>) of
            nomatch -> {};
            _ -> source_lines(YamlStr)
        end,
    Hooked = yamerl_parser:set_token_fun(
        Constr,
        anchor_fun(yamerl_parser:get_token_fun(Constr), #{
            lines => Lines,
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
        yamerl_constr:last_chunk(Hooked, YamlStr)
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
            {Line, Column} = Position = {element(2, Token), element(3, Token)},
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

%% The anchor in the source that `Token` should have been given, if any.
anchor_for(#yamerl_collection_start{style = flow, line = L, column = C, kind = Kind}, State) ->
    case State of
        #{anchors := #{{L, C, Kind} := {Column, Name}}} -> {Column, L, Name};
        _ -> none
    end;
anchor_for(
    #yamerl_scalar{style = flow, substyle = plain, text = "", line = L, column = C},
    #{anchored := false, lines := Lines}
) when L =< tuple_size(Lines) ->
    Text = element(L, Lines),
    case lists:nthtail(min(C - 1, length(Text)), Text) of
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
-spec convert_node(term(), atom()) -> term().
convert_node({yamerl_str, _, _, _, Charlist}, Selector) ->
    %% Strings are returned as charlists in yamerl detailed mode.
    %% Use unicode:characters_to_binary/1 (not list_to_binary/1) to safely
    %% handle codepoints > 255, which list_to_binary/1 would crash on.
    string_node(Charlist, Selector);
convert_node({yamerl_int, _, _, _, Value}, _Selector) ->
    Value;
convert_node({yamerl_float, _, _, _, Value}, _Selector) ->
    Value;
convert_node({yamerl_bool, _, _, _, true}, _Selector) ->
    true;
convert_node({yamerl_bool, _, _, _, false}, _Selector) ->
    false;
convert_node({yamerl_null, _, _, _}, _Selector) ->
    nil;
convert_node({yamerl_seq, _, _, _, Items, _Count}, Selector) ->
    [convert_node(Item, Selector) || Item <- Items];
convert_node({yamerl_map, _, _, _, Pairs}, Selector) ->
    maps:from_list([
        {convert_node(K, Selector), convert_node(V, Selector)}
     || {K, V} <- Pairs
    ]);
convert_node(Other, Selector) ->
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
            lists:foreach(fun(Doc) -> guard_root(Doc, Lines, Selector) end, Docs),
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

guard_root({yamerl_null, _, _, Pres}, Lines, Selector) ->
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
guard_root(Node, Lines, Selector) ->
    guard_node(Node, -1, Lines, Selector).

guard_node({yamerl_map, _, _, Pres, Pairs}, _Parent, Lines, Selector) ->
    Indent = node_column(Pres) - 1,
    lists:foreach(
        fun({K, V}) ->
            guard_node(K, Indent, Lines, Selector),
            guard_node(V, Indent, Lines, Selector)
        end,
        Pairs
    );
guard_node({yamerl_seq, _, _, Pres, Items, _}, _Parent, Lines, Selector) ->
    Indent = node_column(Pres) - 1,
    lists:foreach(fun(I) -> guard_node(I, Indent, Lines, Selector) end, Items);
guard_node({yamerl_str, _, _, Pres, _}, ParentIndent, Lines, Selector) ->
    case node_line(Pres, Lines) of
        {Line, Text} ->
            Rest = skip_properties(lists:nthtail(min(node_column(Pres) - 1, length(Text)), Text)),
            guard_scalar(Rest, Line, ParentIndent, Lines, Selector);
        none ->
            ok
    end;
guard_node(_Other, _Parent, _Lines, _Selector) ->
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
