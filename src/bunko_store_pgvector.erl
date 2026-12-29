-module(bunko_store_pgvector).
-moduledoc """
pgvector-backed `m:bunko_store`. Uses the caller's kura repo (`opts.repo`) and
raw SQL. Vectors are bound as parameters in pgvector's text form (`[f1,f2,...]`),
typed by the server from the `embedding` column, and search orders by the `<=>`
cosine-distance operator. Every value a query takes is bound as a parameter, so
the SQL text depends only on the query shape.

`K` and the hybrid `rrf_pool` are capped at 1000 rows.

Opts: `#{repo := module()}` - a kura repo module exporting `query/2`.

## Installing the schema

Because kura discovers migrations through the *consuming* app, a consumer's repo
cannot auto-apply bunko's migrations. Call `install/1` once at setup to create
the `vector` extension, the `bunko_memories` table, and the cosine index in your
repo - idempotent, so it is safe to call on every boot:

```erlang
ok = bunko_store_pgvector:install(#{repo => myapp_repo}).
```

The embedding column is `vector(N)` where `N` is `{bunko, embedding_dim}`
(default 1536), so set that before installing and match it in your embedder.
""".
-behaviour(bunko_store).

-export([put/2, search/5, delete/2, all/2, all/3, expire/3, touch/2]).
-export([install/1, uninstall/1]).

-ifdef(TEST).
-export([parse_vector/1, vec_text/1, filter_params/1, expire_clauses/2, list_sql/2]).
-endif.

-define(MAX_ROWS, 1000).

-doc """
Insert a memory row, binding the embedding in pgvector text form and metadata as
jsonb. The memory's `id` is used as the primary key.
""".
-spec put(bunko_store:memory(), map()) -> {ok, binary()} | {error, term()}.
put(#{id := Id, namespace := NS, content := Content, embedding := Vec} = Mem, #{repo := Repo}) ->
    Meta = maps:get(metadata, Mem, undefined),
    SQL =
        ~"INSERT INTO bunko_memories (id, namespace, content, embedding, metadata, inserted_at, updated_at) VALUES ($1, $2, $3, $4, $5::jsonb, now(), now()) RETURNING id",
    case Repo:query(SQL, [Id, NS, Content, vec_text(Vec), meta_json(Meta)]) of
        {ok, _} -> {ok, Id};
        {error, _} = Err -> Err
    end.

-doc """
Run a cosine top-k search in `Namespace`; with `hybrid => true` and a binary
`text`, fuse the cosine lane with a full-text keyword lane via Reciprocal Rank
Fusion. The optional metadata `filter` and `max_distance` threshold apply to
both lanes. `K` and the hybrid `rrf_pool` are capped at 1000 rows.
""".
-spec search(binary(), [float()], pos_integer(), bunko_store:query(), map()) ->
    {ok, [bunko_store:hit()]} | {error, term()}.
search(NS, Vec, K, #{hybrid := true, text := Text} = Query, #{repo := Repo}) when
    is_binary(Text)
->
    hybrid_search(NS, Vec, K, Text, Query, Repo);
search(NS, Vec, K, Query, #{repo := Repo}) ->
    Distance = ~"(embedding <=> $3)",
    {FilterClause, Filtered} = filter_clause(Query, [NS, rows(K), vec_text(Vec)]),
    {DistClause, Params} = distance_clause(Query, Distance, Filtered),
    SQL = iolist_to_binary([
        ~"SELECT id, content, metadata, extract(epoch from now() - inserted_at) AS age_seconds, ",
        Distance,
        ~" AS distance FROM bunko_memories WHERE namespace = $1",
        FilterClause,
        DistClause,
        ~" ORDER BY ",
        Distance,
        ~" LIMIT $2"
    ]),
    case Repo:query(SQL, Params) of
        {ok, Rows} -> {ok, [to_hit(R) || R <- Rows]};
        {error, _} = Err -> Err
    end.

%% Reciprocal Rank Fusion of a cosine lane and a tsvector keyword lane: fused
%% score is the sum over lanes of 1/(rrf_k + rank). Text is bound at $3, the
%% vector at $4, the optional metadata filter at $5 (applied to both lanes), then
%% the pool size and rrf_k.
hybrid_search(NS, Vec, K, Text, Query, Repo) ->
    Distance = ~"(embedding <=> $4)",
    {FilterClause, Filtered} = filter_clause(Query, [NS, rows(K), Text, vec_text(Vec)]),
    {Pool, Pooled} = param(rrf_pool(Query, K), Filtered),
    {RrfK, Params} = param(rrf_k(Query), Pooled),
    SQL = iolist_to_binary([
        ~"WITH vec AS (",
        ~"SELECT id, content, metadata, extract(epoch from now() - inserted_at) AS age_seconds, ",
        Distance,
        ~" AS distance, row_number() OVER (ORDER BY ",
        Distance,
        ~") AS rnk FROM bunko_memories WHERE namespace = $1",
        FilterClause,
        ~" ORDER BY ",
        Distance,
        ~" LIMIT ",
        Pool,
        ~"), kw AS (",
        ~"SELECT id, content, metadata, extract(epoch from now() - inserted_at) AS age_seconds, ",
        ~"row_number() OVER (ORDER BY ts_rank_cd(to_tsvector('english', content), plainto_tsquery('english', $3)) DESC) AS rnk ",
        ~"FROM bunko_memories WHERE namespace = $1",
        FilterClause,
        ~" AND to_tsvector('english', content) @@ plainto_tsquery('english', $3) LIMIT ",
        Pool,
        ~") SELECT coalesce(vec.id, kw.id) AS id, coalesce(vec.content, kw.content) AS content, ",
        ~"coalesce(vec.metadata, kw.metadata) AS metadata, ",
        ~"coalesce(vec.age_seconds, kw.age_seconds) AS age_seconds, coalesce(vec.distance, 1.0) AS distance, ",
        ~"(coalesce(1.0 / (",
        RrfK,
        ~"::bigint + vec.rnk), 0.0) + coalesce(1.0 / (",
        RrfK,
        ~"::bigint + kw.rnk), 0.0)) AS rrf ",
        ~"FROM vec FULL OUTER JOIN kw ON vec.id = kw.id ",
        ~"ORDER BY rrf DESC LIMIT $2"
    ]),
    case Repo:query(SQL, Params) of
        {ok, Rows} -> {ok, [to_hit(R) || R <- Rows]};
        {error, _} = Err -> Err
    end.

rrf_k(Query) ->
    case maps:get(rrf_k, Query, 60) of
        N when is_integer(N), N > 0 -> N;
        _ -> 60
    end.

rrf_pool(Query, K) ->
    case maps:get(rrf_pool, Query, K * 4) of
        N when is_integer(N), N > 0 -> rows(N);
        _ -> rows(K * 4)
    end.

rows(N) -> min(N, ?MAX_ROWS).

param(Value, Params) ->
    {[$$, integer_to_binary(length(Params) + 1)], Params ++ [Value]}.

filter_clause(Query, Params) ->
    case filter_params(Query) of
        [] ->
            {~"", Params};
        [Filter] ->
            {Ref, Bound} = param(Filter, Params),
            {[~" AND metadata @> ", Ref, ~"::jsonb"], Bound}
    end.

-doc """
Return a non-empty metadata `filter` from a query map as a single JSON-encoded
parameter, or `[]` when there is none or it is empty.
""".
filter_params(#{filter := Filter}) when is_map(Filter), map_size(Filter) > 0 ->
    [iolist_to_binary(json:encode(Filter))];
filter_params(_) ->
    [].

distance_clause(#{max_distance := Max}, Distance, Params) when is_number(Max) ->
    {Ref, Bound} = param(Max * 1.0, Params),
    {[~" AND ", Distance, ~" <= ", Ref, ~"::float8"], Bound};
distance_clause(_, _, Params) ->
    {~"", Params}.

-doc "Delete rows whose id is in `Ids`. An empty list is a no-op.".
-spec delete([binary()], map()) -> ok | {error, term()}.
delete([], _Opts) ->
    ok;
delete(Ids, #{repo := Repo}) ->
    case Repo:query(~"DELETE FROM bunko_memories WHERE id = ANY($1::text[]) RETURNING id", [Ids]) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end.

-doc """
Delete memories in `Namespace` that match any expiry bound in `Expiry`
(`max_age_seconds` or `max_idle_seconds`), optionally narrowed by a metadata
`filter`, and return how many rows were deleted.
""".
-spec expire(binary(), map(), map()) -> {ok, non_neg_integer()} | {error, term()}.
expire(NS, Expiry, #{repo := Repo}) ->
    case expire_clauses(Expiry, [NS]) of
        {[], _} ->
            {ok, 0};
        {Clauses, Aged} ->
            Where = iolist_to_binary(lists:join(~" OR ", Clauses)),
            {FilterClause, Params} = filter_clause(Expiry, Aged),
            SQL = iolist_to_binary([
                ~"DELETE FROM bunko_memories WHERE namespace = $1 AND (",
                Where,
                ~")",
                FilterClause,
                ~" RETURNING id"
            ]),
            case Repo:query(SQL, Params) of
                {ok, Rows} -> {ok, length(Rows)};
                {error, _} = Err -> Err
            end
    end.

-doc """
Build the expiry predicates and bound parameters for `Expiry`, appending to
`Params`. Returns `{Clauses, Bound}` with no clauses when no bound is set.
""".
expire_clauses(Expiry, Params) ->
    {Age, Aged} = older(~"inserted_at", maps:get(max_age_seconds, Expiry, undefined), Params),
    {Idle, Bound} = older(
        ~"coalesce(last_accessed_at, inserted_at)",
        maps:get(max_idle_seconds, Expiry, undefined),
        Aged
    ),
    {Age ++ Idle, Bound}.

older(Column, Seconds, Params) when is_number(Seconds), Seconds >= 0 ->
    {Ref, Bound} = param(Seconds * 1.0, Params),
    {[iolist_to_binary([Column, ~" < now() - make_interval(secs => ", Ref, ~"::float8)"])], Bound};
older(_Column, _Seconds, Params) ->
    {[], Params}.

-doc "Set `last_accessed_at` to now for rows whose id is in `Ids`; an empty list is a no-op.".
-spec touch([binary()], map()) -> ok | {error, term()}.
touch([], _Opts) ->
    ok;
touch(Ids, #{repo := Repo}) ->
    SQL = ~"UPDATE bunko_memories SET last_accessed_at = now() WHERE id = ANY($1::text[])",
    case Repo:query(SQL, [Ids]) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end.

-doc "Return every memory in `Namespace`, including its parsed embedding.".
-spec all(binary(), map()) -> {ok, [bunko_store:memory()]} | {error, term()}.
all(NS, #{repo := Repo}) ->
    SQL =
        ~"SELECT id, namespace, content, metadata, embedding::text AS embedding FROM bunko_memories WHERE namespace = $1",
    case Repo:query(SQL, [NS]) of
        {ok, Rows} -> {ok, [to_memory(R) || R <- Rows]};
        {error, _} = Err -> Err
    end.

-doc """
Return memories in `Namespace` matching `list_query`, newest first. An empty
filter and no age bound lists the whole namespace; `embedding => false` leaves
each memory's `embedding` as `[]` and skips reading and parsing the vectors.
""".
-spec all(binary(), bunko_store:list_query(), map()) ->
    {ok, [bunko_store:memory()]} | {error, term()}.
all(NS, Query, #{repo := Repo}) ->
    {SQL, Params} = list_sql(Query, [NS]),
    case Repo:query(SQL, Params) of
        {ok, Rows} -> {ok, [to_memory(R) || R <- Rows]};
        {error, _} = Err -> Err
    end.

-doc """
Build the SELECT and bound parameters for `all/3`. Selects the embedding as
text, or `NULL` when `embedding => false`.
""".
list_sql(Query, Params) ->
    Embedding =
        case maps:get(embedding, Query, true) of
            false -> ~"NULL::text";
            _ -> ~"embedding::text"
        end,
    {FilterClause, Filtered} = filter_clause(Query, Params),
    {AgeClause, Bound} = newer(maps:get(max_age_seconds, Query, undefined), Filtered),
    SQL = iolist_to_binary([
        ~"SELECT id, namespace, content, metadata, ",
        Embedding,
        ~" AS embedding FROM bunko_memories WHERE namespace = $1",
        FilterClause,
        AgeClause,
        ~" ORDER BY inserted_at DESC, id"
    ]),
    {SQL, Bound}.

newer(Seconds, Params) when is_number(Seconds), Seconds >= 0 ->
    {Ref, Bound} = param(Seconds * 1.0, Params),
    {[~" AND inserted_at >= now() - make_interval(secs => ", Ref, ~"::float8)"], Bound};
newer(_Seconds, Params) ->
    {~"", Params}.

%% --- schema install ---

-doc """
Create the pgvector extension, the `bunko_memories` table, the cosine (HNSW)
index, and a GIN full-text index on `content` (for hybrid search) in the given
repo. Idempotent (every statement is `IF NOT EXISTS`), so it is safe to call on
every boot. The embedding column dimension is `{bunko, embedding_dim}` (default
1536).
""".
-spec install(map()) -> ok | {error, term()}.
install(#{repo := Repo}) ->
    Dim = integer_to_binary(application:get_env(bunko, embedding_dim, 1536)),
    run_all(Repo, [
        ~"CREATE EXTENSION IF NOT EXISTS vector",
        create_table_sql(Dim),
        ~"ALTER TABLE bunko_memories ADD COLUMN IF NOT EXISTS last_accessed_at timestamptz",
        ~"CREATE INDEX IF NOT EXISTS bunko_memories_embedding_idx ON bunko_memories USING hnsw (embedding vector_cosine_ops)",
        ~"CREATE INDEX IF NOT EXISTS bunko_memories_content_fts_idx ON bunko_memories USING gin (to_tsvector('english', content))"
    ]).

-doc "Drop the `bunko_memories` table. Irreversible; intended for teardown/tests.".
-spec uninstall(map()) -> ok | {error, term()}.
uninstall(#{repo := Repo}) ->
    run_all(Repo, [~"DROP TABLE IF EXISTS bunko_memories CASCADE"]).

create_table_sql(Dim) ->
    iolist_to_binary([
        ~"CREATE TABLE IF NOT EXISTS bunko_memories (",
        ~"id text PRIMARY KEY, namespace text NOT NULL, content text NOT NULL, ",
        ~"embedding vector(",
        Dim,
        ~"), metadata jsonb, inserted_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, ",
        ~"last_accessed_at timestamptz)"
    ]).

run_all(_Repo, []) ->
    ok;
run_all(Repo, [SQL | Rest]) ->
    case Repo:query(SQL, []) of
        {error, _} = Err -> Err;
        _ -> run_all(Repo, Rest)
    end.

%% --- row mapping ---

to_hit(#{id := Id, content := Content, metadata := Meta, distance := Distance} = Row) ->
    Base = #{
        id => Id,
        content => Content,
        metadata => decode_meta(Meta),
        distance => to_float(Distance)
    },
    case maps:get(age_seconds, Row, undefined) of
        undefined -> Base;
        Age -> Base#{age_seconds => to_float(Age)}
    end.

to_memory(#{id := Id, namespace := NS, content := Content, metadata := Meta, embedding := Emb}) ->
    #{
        id => Id,
        namespace => NS,
        content => Content,
        metadata => decode_meta(Meta),
        embedding => parse_vector(Emb)
    }.

%% --- vector + json encoding ---

-doc """
Render floats as pgvector's text input form (`[f1,f2,...]`), rounded to 8
decimals.
""".
vec_text(Floats) ->
    Inner = lists:join($,, [float_to_binary(F * 1.0, [{decimals, 8}]) || F <- Floats]),
    iolist_to_binary([$[, Inner, $]]).

-doc """
Parse pgvector's text form (`[f1,f2,...]`) into a list of floats. `null`,
`undefined`, or any non-binary yields `[]`, as does an empty vector.
""".
parse_vector(null) ->
    [];
parse_vector(undefined) ->
    [];
parse_vector(Text) when is_binary(Text), byte_size(Text) >= 2 ->
    Inner = binary:part(Text, 1, byte_size(Text) - 2),
    [to_float(P) || P <- binary:split(Inner, ~",", [global]), P =/= <<>>];
parse_vector(_) ->
    [].

to_float(F) when is_float(F) -> F;
to_float(I) when is_integer(I) -> float(I);
to_float(B) when is_binary(B) ->
    %% pgvector serialises small float4 values in scientific notation
    %% (e.g. ~"-2e-06"), which binary_to_float/binary_to_integer both reject.
    case binary:split(B, [~"e", ~"E"]) of
        [Mantissa, Exp] -> mantissa_to_float(Mantissa) * math:pow(10, exp_to_int(Exp));
        [Mantissa] -> mantissa_to_float(Mantissa)
    end.

mantissa_to_float(M) ->
    try
        binary_to_float(M)
    catch
        _:_ ->
            try
                float(binary_to_integer(M))
            catch
                _:_ -> binary_to_float(<<M/binary, ".0">>)
            end
    end.

exp_to_int(<<"+", E/binary>>) -> binary_to_integer(E);
exp_to_int(E) -> binary_to_integer(E).

meta_json(undefined) -> ~"null";
meta_json(Map) -> iolist_to_binary(json:encode(Map)).

decode_meta(null) ->
    #{};
decode_meta(undefined) ->
    #{};
decode_meta(Map) when is_map(Map) -> Map;
decode_meta(B) when is_binary(B) ->
    try
        json:decode(B)
    catch
        _:_ -> #{}
    end.
