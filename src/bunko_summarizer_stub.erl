-module(bunko_summarizer_stub).
-moduledoc "Deterministic summarizer for tests: joins the contents with ` | `.".
-behaviour(bunko_summarizer).

-export([summarize/2]).

-doc """
Join the memory contents with ` | ` in order, ignoring `Opts`. Deterministic so
tests can assert on the consolidated text without an LLM.
""".
-spec summarize([binary()], map()) -> {ok, binary()}.
summarize(Contents, _Opts) ->
    {ok, iolist_to_binary(lists:join(~" | ", Contents))}.
