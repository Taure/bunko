-module(bunko_store).
-moduledoc """
Behaviour for memory stores: persist a memory and run namespaced similarity
search. The shipped implementation is `bunko_store_pgvector`; the behaviour is
the seam for others.

`search/5` takes a `t:query/0` map of query-time options (a metadata containment
filter, a distance threshold) on top of the store's static config `Opts`. This
keeps store configuration (the repo) separate from per-call retrieval tuning.

`all/3` lists a namespace with a `t:list_query/0`: a metadata containment filter,
a maximum age, and whether to load embeddings. The filtering happens in the
store, so a caller that wants one kind of memory from the last week does not
read the whole namespace.
""".

-export([put/2, search/5, delete/2, all/2, all/3, expire/3, touch/2, resolve/1]).

-export_type([ref/0, memory/0, hit/0, query/0, list_query/0]).

-type ref() :: module() | {module(), map()}.
-type memory() :: #{
    id := binary(),
    namespace := binary(),
    content := binary(),
    embedding := [float()],
    metadata => map() | undefined
}.
-type hit() :: #{
    id := binary(),
    content := binary(),
    metadata := map(),
    distance := float(),
    age_seconds => float(),
    score => float()
}.
-type query() :: #{
    filter => map(),
    max_distance => number(),
    hybrid => boolean(),
    text => binary(),
    rrf_k => pos_integer(),
    rrf_pool => pos_integer()
}.
-type list_query() :: #{
    filter => map(),
    max_age_seconds => number(),
    embedding => boolean()
}.

-callback put(memory(), Opts :: map()) -> {ok, binary()} | {error, term()}.
-callback search(binary(), [float()], pos_integer(), query(), Opts :: map()) ->
    {ok, [hit()]} | {error, term()}.
-callback delete([binary()], Opts :: map()) -> ok | {error, term()}.
-callback all(binary(), Opts :: map()) -> {ok, [memory()]} | {error, term()}.
-callback all(binary(), list_query(), Opts :: map()) -> {ok, [memory()]} | {error, term()}.
-callback expire(binary(), Expiry :: map(), Opts :: map()) ->
    {ok, non_neg_integer()} | {error, term()}.
-callback touch([binary()], Opts :: map()) -> ok | {error, term()}.

-optional_callbacks([all/3, expire/3, touch/2]).

-doc """
Store a memory map and return its id. The memory carries `id`, `namespace`,
`content`, `embedding`, and optional `metadata`; the store may generate its own
id instead of keeping the one given.
""".
-spec put(ref(), memory()) -> {ok, binary()} | {error, term()}.
put(Ref, Memory) ->
    {Mod, Opts} = resolve(Ref),
    Mod:put(Memory, Opts).

-doc """
Return up to `K` memories in `Namespace` closest to `Vector`, ordered by cosine
distance. `Query` holds the per-call options: a metadata containment `filter`, a
`max_distance` threshold, and the hybrid keyword options (`hybrid`, `text`,
`rrf_k`, `rrf_pool`). Stores may cap `K`; the pgvector store caps it at 1000.
""".
-spec search(ref(), binary(), [float()], pos_integer(), query()) ->
    {ok, [hit()]} | {error, term()}.
search(Ref, Namespace, Vector, K, Query) ->
    {Mod, Opts} = resolve(Ref),
    Mod:search(Namespace, Vector, K, Query, Opts).

-doc """
Delete the memories with the given ids. Ids that do not exist are ignored, and an
empty list is a no-op.
""".
-spec delete(ref(), [binary()]) -> ok | {error, term()}.
delete(Ref, Ids) ->
    {Mod, Opts} = resolve(Ref),
    Mod:delete(Ids, Opts).

-doc """
List every memory in `Namespace`, newest first, including its embedding. To
narrow or skip embeddings, use `all/3`.
""".
-spec all(ref(), binary()) -> {ok, [memory()]} | {error, term()}.
all(Ref, Namespace) ->
    {Mod, Opts} = resolve(Ref),
    Mod:all(Namespace, Opts).

-doc """
List memories in `Namespace` that match `Query`, newest first:

- `filter` - keep memories whose metadata contains this map (JSON containment).
- `max_age_seconds` - keep memories inserted within this many seconds.
- `embedding` - load each memory's embedding (default `true`). With `false`,
  `embedding` is `[]`, which saves reading and parsing every vector.

An empty query, or an empty `filter`, lists the whole namespace, like `all/2`.
A `filter` that is not a map is `{error, bad_filter}`.
""".
-spec all(ref(), binary(), map()) -> {ok, [memory()]} | {error, term()}.
all(_Ref, _Namespace, #{filter := Filter}) when not is_map(Filter) ->
    {error, bad_filter};
all(Ref, Namespace, Query) ->
    {Mod, Opts} = resolve(Ref),
    Mod:all(Namespace, Query, Opts).

-doc """
Delete expired memories in `Namespace`; see `bunko:forget/2` for `Expiry`. A
`filter` that is present must be a non-empty map, or the call is
`{error, bad_filter}` and nothing is deleted: a filter that was meant to narrow a
delete must never be dropped and widen it to the whole namespace.
""".
-spec expire(ref(), binary(), map()) -> {ok, non_neg_integer()} | {error, term()}.
expire(_Ref, _Namespace, #{filter := Filter}) when not is_map(Filter); map_size(Filter) =:= 0 ->
    {error, bad_filter};
expire(Ref, Namespace, Expiry) ->
    {Mod, Opts} = resolve(Ref),
    Mod:expire(Namespace, Expiry, Opts).

-spec touch(ref(), [binary()]) -> ok | {error, term()}.
touch(_Ref, []) ->
    ok;
touch(Ref, Ids) ->
    {Mod, Opts} = resolve(Ref),
    Mod:touch(Ids, Opts).

-doc "Normalise a store reference to `{Module, Opts}`.".
-spec resolve(ref()) -> {module(), map()}.
resolve({Mod, Opts}) when is_atom(Mod), is_map(Opts) -> {Mod, Opts};
resolve(Mod) when is_atom(Mod) -> {Mod, #{}}.
