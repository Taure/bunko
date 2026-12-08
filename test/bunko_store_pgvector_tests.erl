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
    ?assertEqual([], bunko_store_pgvector:expire_clauses(#{})),
    ?assertEqual([], bunko_store_pgvector:expire_clauses(#{max_age_seconds => -1})).

expire_clauses_age_test() ->
    [Clause] = bunko_store_pgvector:expire_clauses(#{max_age_seconds => 3600}),
    ?assertMatch({_, _}, binary:match(Clause, ~"inserted_at <")),
    ?assertMatch({_, _}, binary:match(Clause, ~"3600.000")).

expire_clauses_both_test() ->
    Clauses = bunko_store_pgvector:expire_clauses(#{
        max_age_seconds => 10, max_idle_seconds => 20
    }),
    ?assertEqual(2, length(Clauses)),
    [_, Idle] = Clauses,
    ?assertMatch({_, _}, binary:match(Idle, ~"coalesce(last_accessed_at, inserted_at)")).

search_binds_vector_test() ->
    Opts = #{repo => bunko_capture_repo},
    {ok, []} = bunko_store_pgvector:search(~"ns", [0.5, 1.0], 3, #{}, Opts),
    {ok, []} = bunko_store_pgvector:search(~"ns", [0.25, -1.0], 3, #{}, Opts),
    {SQL, [~"ns", 3, ~"[0.50000000,1.00000000]"]} = captured(),
    {SQL, [~"ns", 3, ~"[0.25000000,-1.00000000]"]} = captured().

hybrid_search_binds_vector_test() ->
    Query = #{hybrid => true, text => ~"cats", filter => #{~"k" => ~"v"}},
    {ok, []} = bunko_store_pgvector:search(~"ns", [1.0], 2, Query, #{repo => bunko_capture_repo}),
    {SQL, [~"ns", 2, ~"cats", ~"[1.00000000]", ~"{\"k\":\"v\"}"]} = captured(),
    ?assertEqual(nomatch, binary:match(SQL, ~"::vector")).

put_binds_vector_test() ->
    Mem = #{id => ~"m1", namespace => ~"ns", content => ~"c", embedding => [2.0]},
    {ok, ~"m1"} = bunko_store_pgvector:put(Mem, #{repo => bunko_capture_repo}),
    {_SQL, [~"m1", ~"ns", ~"c", ~"[2.00000000]", ~"null"]} = captured().

captured() ->
    receive
        {query, SQL, Params} -> {SQL, Params}
    after 0 -> error(no_query)
    end.
