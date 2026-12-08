-module(bunko_capture_repo).
-moduledoc false.

-export([query/2]).

query(SQL, Params) ->
    self() ! {query, SQL, Params},
    {ok, []}.
