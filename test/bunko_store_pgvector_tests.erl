-module(bunko_store_pgvector_tests).
-include_lib("eunit/include/eunit.hrl").

parse_vector_roundtrip_test() ->
    Text = bunko_store_pgvector:vec_text([0.5, -1.25, 2.0]),
    ?assertEqual(~"[0.50000000,-1.25000000,2.00000000]", Text),
    ?assertEqual([0.5, -1.25, 2.0], bunko_store_pgvector:parse_vector(Text)).

parse_vector_empty_test() ->
    ?assertEqual([], bunko_store_pgvector:parse_vector(~"[]")).

parse_vector_null_test() ->
    ?assertEqual([], bunko_store_pgvector:parse_vector(null)),
    ?assertEqual([], bunko_store_pgvector:parse_vector(undefined)),
    ?assertEqual([], bunko_store_pgvector:parse_vector(<<>>)).

%% pgvector emits scientific notation for small float4 values; parsing must
%% not crash on tokens like ~"-2e-06" or ~"1.5E+3".
parse_vector_scientific_notation_test() ->
    [V1, V2, V3] = bunko_store_pgvector:parse_vector(~"[-2e-06,1.5e-3,3E+2]"),
    ?assert(abs(V1 - -2.0e-6) < 1.0e-12),
    ?assert(abs(V2 - 1.5e-3) < 1.0e-12),
    ?assert(abs(V3 - 300.0) < 1.0e-9).

filter_params_empty_test() ->
    ?assertEqual([], bunko_store_pgvector:filter_params(#{})),
    ?assertEqual([], bunko_store_pgvector:filter_params(#{filter => #{}})).

filter_params_encodes_json_test() ->
    [Json] = bunko_store_pgvector:filter_params(#{filter => #{<<"kind">> => <<"keep">>}}),
    ?assertEqual(#{<<"kind">> => <<"keep">>}, json:decode(Json)).

expire_clauses_empty_test() ->
    ?assertEqual({[], [~"ns"]}, bunko_store_pgvector:expire_clauses(#{}, [~"ns"])),
    ?assertEqual(
        {[], [~"ns"]}, bunko_store_pgvector:expire_clauses(#{max_age_seconds => -1}, [~"ns"])
    ).

expire_clauses_age_test() ->
    {[Clause], [~"ns", 3600.0]} =
        bunko_store_pgvector:expire_clauses(#{max_age_seconds => 3600}, [~"ns"]),
    ?assertMatch({_, _}, binary:match(Clause, ~"inserted_at < now() - make_interval(secs => $2")),
    ?assertEqual(nomatch, binary:match(Clause, ~"3600")).

expire_clauses_both_test() ->
    {[_, Idle], [~"ns", 10.0, 20.0]} = bunko_store_pgvector:expire_clauses(
        #{max_age_seconds => 10, max_idle_seconds => 20}, [~"ns"]
    ),
    ?assertMatch({_, _}, binary:match(Idle, ~"coalesce(last_accessed_at, inserted_at)")),
    ?assertMatch({_, _}, binary:match(Idle, ~"$3")).

expire_binds_seconds_test() ->
    {ok, 0} = bunko_store_pgvector:expire(
        ~"ns", #{max_age_seconds => 5}, #{repo => bunko_capture_repo}
    ),
    {SQL, [~"ns", 5.0]} = captured(),
    ?assertMatch({_, _}, binary:match(SQL, ~"make_interval(secs => $2::float8)")).

search_binds_vector_test() ->
    Opts = #{repo => bunko_capture_repo},
    {ok, []} = bunko_store_pgvector:search(~"ns", [0.5, 1.0], 3, #{}, Opts),
    {ok, []} = bunko_store_pgvector:search(~"ns", [0.25, -1.0], 3, #{}, Opts),
    {SQL, [~"ns", 3, ~"[0.50000000,1.00000000]"]} = captured(),
    {SQL, [~"ns", 3, ~"[0.25000000,-1.00000000]"]} = captured().

hybrid_search_binds_vector_test() ->
    Query = #{hybrid => true, text => ~"cats", filter => #{~"k" => ~"v"}},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 2, Query, #{repo => bunko_capture_repo}),
    {SQL, [~"ns", 2, ~"cats", ~"[1.00000000]", ~"{\"k\":\"v\"}", 8, 60]} = captured(),
    ?assertEqual(nomatch, binary:match(SQL, ~"::vector")),
    ?assertMatch({_, _}, binary:match(SQL, ~"LIMIT $6")),
    ?assertMatch({_, _}, binary:match(SQL, ~"1.0 / ($7::bigint + vec.rnk)")),
    ?assertMatch({_, _}, binary:match(SQL, ~"(embedding <=> $4)")),
    ?assertMatch({_, _}, binary:match(SQL, ~"metadata @> $5::jsonb")),
    ?assertEqual(nomatch, binary:match(SQL, ~"metadata @> $4")).

search_filter_follows_vector_test() ->
    Query = #{filter => #{~"k" => ~"v"}},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 2, Query, #{repo => bunko_capture_repo}),
    {SQL, [~"ns", 2, ~"[1.00000000]", ~"{\"k\":\"v\"}"]} = captured(),
    ?assertMatch({_, _}, binary:match(SQL, ~"metadata @> $4::jsonb")).

hybrid_search_shape_test() ->
    Opts = #{repo => bunko_capture_repo},
    Query = #{hybrid => true, text => ~"cats", rrf_k => 10, rrf_pool => 3},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 2, Query, Opts),
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 4, Query#{rrf_k => 20}, Opts),
    {SQL, [~"ns", 2, ~"cats", ~"[1.00000000]", 3, 10]} = captured(),
    {SQL, [~"ns", 4, ~"cats", ~"[1.00000000]", 3, 20]} = captured().

search_binds_max_distance_test() ->
    Query = #{filter => #{~"k" => ~"v"}, max_distance => 0.5},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 2, Query, #{repo => bunko_capture_repo}),
    {SQL, [~"ns", 2, ~"[1.00000000]", ~"{\"k\":\"v\"}", 0.5]} = captured(),
    ?assertMatch({_, _}, binary:match(SQL, ~"(embedding <=> $3) <= $5::float8")).

search_caps_rows_test() ->
    Opts = #{repo => bunko_capture_repo},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 5000, #{}, Opts),
    {_, [~"ns", 1000, _]} = captured(),
    Hybrid = #{hybrid => true, text => ~"t", rrf_pool => 5000},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 5000, Hybrid, Opts),
    {_, [~"ns", 1000, ~"t", _, 1000, 60]} = captured().

put_binds_vector_test() ->
    Mem = #{id => ~"m1", namespace => ~"ns", content => ~"c", embedding => [2.0]},
    {ok, ~"m1"} = bunko_store_pgvector:put(Mem, #{repo => bunko_capture_repo}),
    {_SQL, [~"m1", ~"ns", ~"c", ~"[2.00000000]", ~"null"]} = captured().

captured() ->
    receive
        {query, SQL, Params} -> {SQL, Params}
    after 0 -> error(no_query)
    end.

list_sql_plain_test() ->
    {SQL, Params} = bunko_store_pgvector:list_sql(#{}, [~"ns"]),
    ?assertEqual([~"ns"], Params),
    ?assertMatch({_, _}, binary:match(SQL, ~"embedding::text AS embedding")),
    ?assertEqual(nomatch, binary:match(SQL, ~"metadata @>")),
    ?assertEqual(nomatch, binary:match(SQL, ~"make_interval")).

list_sql_filter_and_age_test() ->
    {SQL, [~"ns", Json, 60.0]} = bunko_store_pgvector:list_sql(
        #{filter => #{~"kind" => ~"post"}, max_age_seconds => 60, embedding => false},
        [~"ns"]
    ),
    ?assertEqual(#{~"kind" => ~"post"}, json:decode(Json)),
    ?assertMatch({_, _}, binary:match(SQL, ~"metadata @> $2::jsonb")),
    ?assertMatch({_, _}, binary:match(SQL, ~"make_interval(secs => $3::float8)")),
    ?assertMatch({_, _}, binary:match(SQL, ~"NULL::text AS embedding")).

list_sql_ignores_bad_age_test() ->
    {SQL, [~"ns"]} = bunko_store_pgvector:list_sql(#{max_age_seconds => -5}, [~"ns"]),
    ?assertEqual(nomatch, binary:match(SQL, ~"make_interval")).
