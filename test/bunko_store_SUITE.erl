-module(bunko_store_SUITE).

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    install_is_idempotent/1,
    remember_and_recall/1,
    recall_respects_limit/1,
    recall_clamps_bad_limit/1,
    recall_filters_by_metadata/1,
    recall_drops_past_max_distance/1,
    recall_reranks_by_recency/1,
    recall_hybrid_finds_keyword_match/1,
    recall_hybrid_filters_by_metadata/1,
    recall_applies_reranker/1,
    forget_expires_by_age/1,
    forget_respects_idle_and_touch/1,
    forget_filters_by_metadata/1,
    forget_refuses_bad_filter/1,
    list_refuses_bad_filter/1,
    list_filters_by_kind_and_age/1,
    list_skips_embeddings/1,
    remember_many_batches/1,
    consolidate_merges_similar/1
]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [
        install_is_idempotent,
        remember_and_recall,
        recall_respects_limit,
        recall_clamps_bad_limit,
        recall_filters_by_metadata,
        recall_drops_past_max_distance,
        recall_reranks_by_recency,
        recall_hybrid_finds_keyword_match,
        recall_hybrid_filters_by_metadata,
        recall_applies_reranker,
        forget_expires_by_age,
        forget_respects_idle_and_touch,
        forget_filters_by_metadata,
        forget_refuses_bad_filter,
        list_refuses_bad_filter,
        list_filters_by_kind_and_age,
        list_skips_embeddings,
        remember_many_batches,
        consolidate_merges_similar
    ].

init_per_suite(Config) ->
    application:set_env(bunko, embedding_dim, 8),
    {ok, _} = application:ensure_all_started(kura_postgres),
    ok = bunko_test_repo:start(),
    %% Provision the schema through the public install/1 helper (dogfooding it).
    %% The container's tmpfs survives between local runs, so drop first for a
    %% clean slate, then install (which is itself idempotent).
    try
        ok = bunko_store_pgvector:uninstall(#{repo => bunko_test_repo}),
        ok = bunko_store_pgvector:install(#{repo => bunko_test_repo}),
        Config
    catch
        Class:Reason -> {skip, {bunko_db_setup, Class, Reason}}
    end.

end_per_suite(_Config) ->
    %% Symmetric teardown: drop the schema we provisioned in init_per_suite so
    %% the container's tmpfs is left clean between local runs. Guarded so a
    %% teardown hiccup never masks a genuine test result.
    try
        bunko_store_pgvector:uninstall(#{repo => bunko_test_repo})
    catch
        _:_ -> ok
    end,
    ok.

install_is_idempotent(_Config) ->
    %% init_per_suite already installed; a second call must not error.
    ?assertEqual(ok, bunko_store_pgvector:install(#{repo => bunko_test_repo})).

remember_and_recall(_Config) ->
    Ctx = ctx(~"ns-recall"),
    {ok, _} = bunko:remember(Ctx, ~"the sky is blue", #{}),
    {ok, _} = bunko:remember(Ctx, ~"cats are mammals", #{}),
    {ok, _} = bunko:remember(Ctx, ~"erlang has lightweight processes", #{}),
    {ok, Hits} = bunko:recall(Ctx, ~"cats are mammals", #{limit => 3}),
    [Top | _] = Hits,
    ?assertEqual(~"cats are mammals", maps:get(content, Top)).

recall_respects_limit(_Config) ->
    Ctx = ctx(~"ns-limit"),
    _ = [bunko:remember(Ctx, integer_to_binary(N), #{}) || N <- lists:seq(1, 5)],
    {ok, Hits} = bunko:recall(Ctx, ~"3", #{limit => 2}),
    ?assertEqual(2, length(Hits)).

recall_clamps_bad_limit(_Config) ->
    Ctx = ctx(~"ns-badlimit"),
    _ = [bunko:remember(Ctx, integer_to_binary(N), #{}) || N <- lists:seq(1, 7)],
    {ok, Zero} = bunko:recall(Ctx, ~"3", #{limit => 0}),
    {ok, Bad} = bunko:recall(Ctx, ~"3", #{limit => not_an_int}),
    ?assertEqual(5, length(Zero)),
    ?assertEqual(5, length(Bad)).

recall_filters_by_metadata(_Config) ->
    Ctx = ctx(~"ns-filter"),
    {ok, _} = bunko:remember(Ctx, ~"kept fact", #{<<"kind">> => <<"keep">>}),
    {ok, _} = bunko:remember(Ctx, ~"other fact", #{<<"kind">> => <<"skip">>}),
    {ok, Hits} = bunko:recall(Ctx, ~"fact", #{filter => #{<<"kind">> => <<"keep">>}}),
    ?assertEqual(1, length(Hits)),
    [Hit] = Hits,
    ?assertEqual(~"kept fact", maps:get(content, Hit)).

recall_drops_past_max_distance(_Config) ->
    Ctx = ctx(~"ns-maxdist"),
    {ok, _} = bunko:remember(Ctx, ~"the only memory here", #{}),
    {ok, Exact} = bunko:recall(Ctx, ~"the only memory here", #{max_distance => 0.0001}),
    {ok, NoneNear} = bunko:recall(Ctx, ~"totally unrelated query string", #{max_distance => 0.0001}),
    ?assertEqual(1, length(Exact)),
    ?assertEqual(0, length(NoneNear)).

recall_reranks_by_recency(_Config) ->
    Ctx = ctx(~"ns-rerank"),
    {ok, _} = bunko:remember(Ctx, ~"low priority note", #{~"importance" => 0.0}),
    {ok, _} = bunko:remember(Ctx, ~"high priority note", #{~"importance" => 1.0}),
    Weights = #{alpha => 0.0, beta => 1.0, gamma => 0.0},
    {ok, Hits} = bunko:recall(Ctx, ~"note", #{rerank => recency, rerank_weights => Weights}),
    [Top | _] = Hits,
    ?assertEqual(~"high priority note", maps:get(content, Top)),
    ?assert(maps:is_key(score, Top)).

recall_hybrid_finds_keyword_match(_Config) ->
    Ctx = ctx(~"ns-hybrid"),
    {ok, _} = bunko:remember(Ctx, ~"the quick brown fox jumps", #{}),
    {ok, _} = bunko:remember(Ctx, ~"lorem ipsum dolor sit amet", #{}),
    {ok, _} = bunko:remember(Ctx, ~"completely different content here", #{}),
    {ok, Hits} = bunko:recall(Ctx, ~"brown fox", #{hybrid => true, limit => 3}),
    Contents = [maps:get(content, H) || H <- Hits],
    ?assert(lists:member(~"the quick brown fox jumps", Contents)),
    [Top | _] = Hits,
    ?assertEqual(~"the quick brown fox jumps", maps:get(content, Top)).

recall_hybrid_filters_by_metadata(_Config) ->
    Ctx = ctx(~"ns-hybrid-filter"),
    {ok, _} = bunko:remember(Ctx, ~"the quick brown fox jumps", #{~"kind" => ~"keep"}),
    {ok, _} = bunko:remember(Ctx, ~"a brown fox sleeps", #{~"kind" => ~"skip"}),
    {ok, _} = bunko:remember(Ctx, ~"lorem ipsum dolor", #{~"kind" => ~"keep"}),
    Opts = #{hybrid => true, limit => 5, filter => #{~"kind" => ~"keep"}},
    {ok, Hits} = bunko:recall(Ctx, ~"brown fox", Opts),
    Contents = [maps:get(content, H) || H <- Hits],
    ?assertEqual(~"the quick brown fox jumps", hd(Contents)),
    ?assertNot(lists:member(~"a brown fox sleeps", Contents)),
    ?assertEqual(2, length(Contents)).

recall_applies_reranker(_Config) ->
    Ctx = ctx(~"ns-reranker"),
    {ok, _} = bunko:remember(Ctx, ~"alpha beta gamma", #{}),
    {ok, _} = bunko:remember(Ctx, ~"unrelated text", #{}),
    {ok, _} = bunko:remember(Ctx, ~"delta epsilon", #{}),
    {ok, Hits} = bunko:recall(Ctx, ~"alpha beta", #{limit => 3, rerank => bunko_reranker_stub}),
    [Top | _] = Hits,
    ?assertEqual(~"alpha beta gamma", maps:get(content, Top)).

forget_expires_by_age(_Config) ->
    Ctx = ctx(~"ns-forget-age"),
    {ok, _} = bunko:remember(Ctx, ~"ephemeral one", #{}),
    {ok, _} = bunko:remember(Ctx, ~"ephemeral two", #{}),
    {ok, KeptNone} = bunko:forget(Ctx, #{max_age_seconds => 86400}),
    ?assertEqual(0, KeptNone),
    {ok, Removed} = bunko:forget(Ctx, #{max_age_seconds => 0}),
    ?assertEqual(2, Removed),
    {ok, All} = bunko_store:all(store(), ~"ns-forget-age"),
    ?assertEqual(0, length(All)).

forget_respects_idle_and_touch(_Config) ->
    Ctx = ctx(~"ns-forget-idle"),
    {ok, _} = bunko:remember(Ctx, ~"stale memory text", #{}),
    {ok, _} = bunko:remember(Ctx, ~"fresh memory text", #{}),
    timer:sleep(1100),
    {ok, _} = bunko:recall(Ctx, ~"fresh memory text", #{limit => 1, touch => true}),
    {ok, Removed} = bunko:forget(Ctx, #{max_idle_seconds => 1}),
    ?assertEqual(1, Removed),
    {ok, All} = bunko_store:all(store(), ~"ns-forget-idle"),
    ?assertEqual(1, length(All)),
    [Survivor] = All,
    ?assertEqual(~"fresh memory text", maps:get(content, Survivor)).

forget_filters_by_metadata(_Config) ->
    Ctx = ctx(~"ns-forget-filter"),
    {ok, _} = bunko:remember(Ctx, ~"old scan item", #{~"kind" => ~"scan"}),
    {ok, _} = bunko:remember(Ctx, ~"old post", #{~"kind" => ~"post"}),
    {ok, Removed} = bunko:forget(Ctx, #{max_age_seconds => 0, filter => #{~"kind" => ~"scan"}}),
    ?assertEqual(1, Removed),
    {ok, [Kept]} = bunko_store:all(store(), ~"ns-forget-filter"),
    ?assertEqual(~"old post", maps:get(content, Kept)),
    {ok, None} = bunko:forget(Ctx, #{filter => #{~"kind" => ~"post"}}),
    ?assertEqual(0, None).

forget_refuses_bad_filter(_Config) ->
    Ctx = ctx(~"ns-forget-bad"),
    {ok, _} = bunko:remember(Ctx, ~"a post to keep", #{~"kind" => ~"post"}),
    Bad = [[{~"kind", ~"scan"}], ~"{\"kind\":\"scan\"}", #{}],
    [
        ?assertEqual(
            {error, bad_filter}, bunko:forget(Ctx, #{max_age_seconds => 0, filter => Filter})
        )
     || Filter <- Bad
    ],
    {ok, [Kept]} = bunko_store:all(store(), ~"ns-forget-bad"),
    ?assertEqual(~"a post to keep", maps:get(content, Kept)).

list_refuses_bad_filter(_Config) ->
    Ctx = ctx(~"ns-list-bad"),
    {ok, _} = bunko:remember(Ctx, ~"a scan", #{~"kind" => ~"scan"}),
    ?assertEqual(
        {error, bad_filter},
        bunko_store:all(store(), ~"ns-list-bad", #{filter => [{~"kind", ~"post"}]})
    ),
    {ok, [_]} = bunko_store:all(store(), ~"ns-list-bad", #{filter => #{}}).

list_filters_by_kind_and_age(_Config) ->
    Ctx = ctx(~"ns-list"),
    {ok, _} = bunko:remember(Ctx, ~"first scan", #{~"kind" => ~"scan"}),
    {ok, _} = bunko:remember(Ctx, ~"a post", #{~"kind" => ~"post"}),
    {ok, _} = bunko:remember(Ctx, ~"second scan", #{~"kind" => ~"scan"}),
    {ok, Scans} = bunko_store:all(store(), ~"ns-list", #{filter => #{~"kind" => ~"scan"}}),
    ?assertEqual([~"second scan", ~"first scan"], [maps:get(content, M) || M <- Scans]),
    {ok, Everything} = bunko_store:all(store(), ~"ns-list", #{}),
    ?assertEqual(3, length(Everything)),
    {ok, Recent} = bunko_store:all(store(), ~"ns-list", #{max_age_seconds => 3600}),
    ?assertEqual(3, length(Recent)),
    timer:sleep(1100),
    {ok, Fresh} = bunko_store:all(store(), ~"ns-list", #{max_age_seconds => 1}),
    ?assertEqual([], Fresh),
    {ok, Other} = bunko_store:all(store(), ~"ns-other", #{}),
    ?assertEqual([], Other).

list_skips_embeddings(_Config) ->
    Ctx = ctx(~"ns-list-embedding"),
    {ok, _} = bunko:remember(Ctx, ~"some fact", #{}),
    {ok, [WithVector]} = bunko_store:all(store(), ~"ns-list-embedding", #{}),
    ?assertEqual(8, length(maps:get(embedding, WithVector))),
    {ok, [Without]} = bunko_store:all(store(), ~"ns-list-embedding", #{embedding => false}),
    ?assertEqual([], maps:get(embedding, Without)),
    ?assertEqual(~"some fact", maps:get(content, Without)).

remember_many_batches(_Config) ->
    Ctx = ctx(~"ns-batch"),
    Items = [{~"first fact", #{}}, {~"second fact", #{}}, {~"third fact", #{}}],
    {ok, Ids} = bunko:remember_many(Ctx, Items),
    ?assertEqual(3, length(Ids)),
    {ok, All} = bunko_store:all(store(), ~"ns-batch"),
    ?assertEqual(3, length(All)),
    {ok, Hits} = bunko:recall(Ctx, ~"second fact", #{limit => 1}),
    [Top | _] = Hits,
    ?assertEqual(~"second fact", maps:get(content, Top)).

consolidate_merges_similar(_Config) ->
    Ctx = ctx(~"ns-consolidate"),
    {ok, _} = bunko:remember(Ctx, ~"duplicate fact", #{}),
    {ok, _} = bunko:remember(Ctx, ~"duplicate fact", #{}),
    {ok, _} = bunko:remember(Ctx, ~"unique fact", #{}),
    {ok, Stats} = bunko:consolidate(Ctx, #{threshold => 0.99}),
    ?assertEqual(1, maps:get(groups_merged, Stats)),
    ?assertEqual(2, maps:get(memories_removed, Stats)),
    {ok, All} = bunko_store:all(store(), ~"ns-consolidate"),
    ?assertEqual(2, length(All)).

%% --- helpers ---

ctx(Namespace) ->
    #{
        store => store(),
        embedder => bunko_embedder_stub,
        namespace => Namespace,
        summarizer => bunko_summarizer_stub
    }.

store() ->
    {bunko_store_pgvector, #{repo => bunko_test_repo}}.
