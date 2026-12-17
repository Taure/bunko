-module(bunko).
-moduledoc """
Agent memory and semantic retrieval.

A *context* bundles the store, embedder, namespace, and (for consolidation) a
summarizer:

```erlang
Ctx = #{
    store => {bunko_store_pgvector, #{repo => myapp_repo}},
    embedder => {my_embedder, #{}},
    namespace => ~"agent:42",
    summarizer => {my_summarizer, #{}}
}.
```

`remember` embeds then stores; `recall` embeds the query then searches (top-k
cosine); `consolidate` merges near-duplicate memories via the summarizer.
""".

-export([remember/3, remember_many/2, recall/3, consolidate/2, forget/2]).

-export_type([context/0]).

-type context() :: #{
    store := bunko_store:ref(),
    embedder := bunko_embedder:ref(),
    namespace := binary(),
    summarizer => bunko_summarizer:ref()
}.

-doc "Embed `Content` and store it as a memory in the context's namespace.".
-spec remember(context(), binary(), map()) -> {ok, binary()} | {error, term()}.
remember(Ctx, Content, Metadata) ->
    case bunko_embedder:embed(embedder(Ctx), Content) of
        {ok, Vector} ->
            Memory = #{
                id => new_id(),
                namespace => namespace(Ctx),
                content => Content,
                embedding => Vector,
                metadata => Metadata
            },
            bunko_store:put(store(Ctx), Memory);
        {error, _} = Err ->
            Err
    end.

-doc """
Embed and store several memories in one batch embedding call.

`Items` is a list of `{Content, Metadata}`. Uses the embedder's `embed_many/2`
(falling back to per-item `embed/2`), so a batch is a single embedding request,
and the content-hash cache (`cache => true` on the embedder ref) skips identical
content. Returns the new ids in input order. Stores are still per-item and
best-effort: a store error aborts and returns it, leaving earlier items written.
""".
-spec remember_many(context(), [{binary(), map()}]) ->
    {ok, [binary()]} | {error, term()}.
remember_many(Ctx, Items) ->
    Contents = [C || {C, _M} <- Items],
    case bunko_embedder:embed_many(embedder(Ctx), Contents) of
        {ok, Vectors} ->
            store_many(Ctx, lists:zip(Items, Vectors), []);
        {error, _} = Err ->
            Err
    end.

store_many(_Ctx, [], Acc) ->
    {ok, lists:reverse(Acc)};
store_many(Ctx, [{{Content, Metadata}, Vector} | Rest], Acc) ->
    Memory = #{
        id => new_id(),
        namespace => namespace(Ctx),
        content => Content,
        embedding => Vector,
        metadata => Metadata
    },
    case bunko_store:put(store(Ctx), Memory) of
        {ok, Id} -> store_many(Ctx, Rest, [Id | Acc]);
        {error, _} = Err -> Err
    end.

-doc """
Recall the most relevant memories for `Query`.

Options (all optional):

- `limit` - max hits to return (default 5; the pgvector store caps it at 1000).
- `filter` - a metadata map; only memories whose `metadata` jsonb contains it
  (SQL `@>`) are considered.
- `max_distance` - drop hits whose cosine distance exceeds this threshold.
- `hybrid => true` - fuse a keyword (tsvector) lane with the cosine lane via
  Reciprocal Rank Fusion (see `m:bunko_store_pgvector`); tune with `rrf_k` /
  `rrf_pool`.
- `rerank` - an optional second reranking stage. `recency` is the built-in
  recency + importance + similarity scorer (`m:bunko_reranker_score`); any
  `m:bunko_reranker` reference (`Module` or `{Module, Opts}`) plugs in a custom
  reranker. Per-call reranker options go under `rerank_opts` (the legacy
  `rerank_weights` is still honoured for the recency scorer).
- `touch => true` - stamp the returned hits' `last_accessed_at`, so idle-based
  forgetting (`forget/2`) treats recalled memories as recently used.
""".
-spec recall(context(), binary(), map()) -> {ok, [bunko_store:hit()]} | {error, term()}.
recall(Ctx, Query, Opts) ->
    case bunko_embedder:embed(embedder(Ctx), Query) of
        {ok, Vector} ->
            QueryOpts = query_opts(Query, Opts),
            case bunko_store:search(store(Ctx), namespace(Ctx), Vector, limit(Opts), QueryOpts) of
                {ok, Hits} ->
                    Ranked = maybe_rerank(Opts, Query, Hits),
                    _ = maybe_touch(Ctx, Opts, Ranked),
                    {ok, Ranked};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

query_opts(Query, Opts) ->
    Base = maps:with([filter, max_distance, rrf_k, rrf_pool], Opts),
    case maps:get(hybrid, Opts, false) of
        true -> Base#{hybrid => true, text => Query};
        _ -> Base
    end.

maybe_rerank(Opts, Query, Hits) ->
    case maps:get(rerank, Opts, undefined) of
        undefined ->
            Hits;
        Spec ->
            {Ref, RerankOpts} = reranker(Spec, Opts),
            case bunko_reranker:rerank(Ref, Query, Hits, RerankOpts) of
                {ok, Reranked} -> Reranked;
                {error, _} -> Hits
            end
    end.

reranker(recency, Opts) ->
    {bunko_reranker_score, maps:get(rerank_opts, Opts, maps:get(rerank_weights, Opts, #{}))};
reranker(Ref, Opts) ->
    {Ref, maps:get(rerank_opts, Opts, #{})}.

maybe_touch(Ctx, Opts, Hits) ->
    case maps:get(touch, Opts, false) of
        true -> _ = bunko_store:touch(store(Ctx), [maps:get(id, H) || H <- Hits]);
        _ -> ok
    end.

limit(Opts) ->
    case maps:get(limit, Opts, 5) of
        N when is_integer(N), N > 0 -> N;
        _ -> 5
    end.

-doc """
Consolidate the namespace: group memories whose pairwise cosine similarity is at
or above `threshold` (default 0.9), summarize each group into one memory, and
delete the originals. Returns counts of groups merged and memories removed.

Best-effort, not atomic: each group is written (summary inserted, then originals
deleted) in turn, so a store error mid-run leaves earlier groups consolidated and
the failing one duplicated. The insert-before-delete order means a failure never
loses data, only leaves duplicates to re-consolidate.
""".
-spec consolidate(context(), map()) -> {ok, map()} | {error, term()}.
consolidate(Ctx, Opts) ->
    Threshold = maps:get(threshold, Opts, 0.9),
    case bunko_store:all(store(Ctx), namespace(Ctx)) of
        {ok, Memories} ->
            Groups = [G || G <- cluster(Memories, Threshold), length(G) > 1],
            merge_groups(Ctx, Groups, 0, 0);
        {error, _} = Err ->
            Err
    end.

-doc """
Forget (delete) memories in the namespace that have expired. `Expiry` is a map:

- `max_age_seconds` - delete memories older than this (by `inserted_at`).
- `max_idle_seconds` - delete memories not accessed within this window (by
  `last_accessed_at`, falling back to `inserted_at` when never touched; see the
  `touch` option of `recall/3`).

- `filter` - only delete memories whose metadata contains this map, so one kind
  of memory can expire while others in the namespace are kept. It narrows the
  two windows above and deletes nothing on its own. A `filter` that is not a
  non-empty map is `{error, bad_filter}`, and nothing is deleted.

Either, both, or neither window may be set (neither deletes nothing). Returns the count
removed. Besides bounding unbounded growth, age-based expiry is a safety control:
it caps how long a poisoned or stale memory can survive.

A filtered sweep is a retention policy, not that cap. Metadata is written with
the memory, so a poisoned memory can carry whatever `kind` a filtered sweep skips.
Keep an unfiltered sweep alongside any filtered one, so every memory has a
ceiling:

```erlang
{ok, _} = bunko:forget(Ctx, #{max_age_seconds => 14 * 86400, filter => #{~"kind" => ~"scan"}}),
{ok, _} = bunko:forget(Ctx, #{max_age_seconds => 365 * 86400}).
```
""".
-spec forget(context(), map()) -> {ok, non_neg_integer()} | {error, term()}.
forget(Ctx, Expiry) ->
    bunko_store:expire(store(Ctx), namespace(Ctx), Expiry).

%% --- consolidation ---

merge_groups(_Ctx, [], Merged, Removed) ->
    {ok, #{groups_merged => Merged, memories_removed => Removed}};
merge_groups(Ctx, [Group | Rest], Merged, Removed) ->
    Contents = [maps:get(content, M) || M <- Group],
    Ids = [maps:get(id, M) || M <- Group],
    case bunko_summarizer:summarize(summarizer(Ctx), Contents) of
        {ok, Summary} ->
            case remember(Ctx, Summary, #{consolidated_from => length(Ids)}) of
                {ok, _NewId} ->
                    case bunko_store:delete(store(Ctx), Ids) of
                        ok -> merge_groups(Ctx, Rest, Merged + 1, Removed + length(Ids));
                        {error, _} = Err -> Err
                    end;
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

%% Greedy clustering by cosine similarity over the stored embeddings.
cluster(Memories, Threshold) ->
    cluster(Memories, Threshold, []).

cluster([], _Threshold, Acc) ->
    lists:reverse(Acc);
cluster([M | Rest], Threshold, Acc) ->
    {Similar, Others} = lists:partition(
        fun(X) -> cosine(embedding(M), embedding(X)) >= Threshold end, Rest
    ),
    cluster(Others, Threshold, [[M | Similar] | Acc]).

cosine(A, B) ->
    dot(A, B) / (norm(A) * norm(B) + 1.0e-12).

dot(A, B) ->
    lists:sum([X * Y || {X, Y} <- lists:zip(A, B)]).

norm(A) ->
    math:sqrt(dot(A, A)).

%% --- context accessors ---

store(#{store := S}) -> S.
embedder(#{embedder := E}) -> E.
namespace(#{namespace := N}) -> N.
summarizer(#{summarizer := S}) -> S.
embedding(#{embedding := E}) -> E.

new_id() ->
    binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).
