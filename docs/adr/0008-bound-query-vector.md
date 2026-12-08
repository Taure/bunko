# 8. Bind the query vector as a parameter

Date: 2026-12-08

## Status

Accepted. Supersedes the inlined vector literal in
[ADR 0001](0001-memory-model.md), [ADR 0002](0002-query-time-retrieval-options.md)
and [ADR 0004](0004-hybrid-search-rrf.md).

## Context

`bunko_store_pgvector` inlined every vector into the SQL text as
`'[...]'::vector`, because pgo could not bind a `vector` parameter. kura now
runs on minato through kura_postgres 2.x, which binds it: a parameter whose type
the server infers as `vector` is sent in pgvector's text form, as kura's own
`kura_query:distance/3` does.

With the literal inlined, every `put` and `search` is a SQL text the connection
has not seen before. minato keeps up to `prepared_statements` (64 by default)
parsed statements per connection and runs anything past that unnamed, so
one-off bunko statements fill the slots that the application's repeated queries
would otherwise use.

## Decision

`put`, `search` and the hybrid search bind the vector as a parameter in
pgvector's text form (`[f1,f2,...]`), with no cast: the server types it from the
`embedding` column or the `<=>` operand. The SQL text of each query no longer
depends on the vector.

## Consequences

**Positive.**

- One parsed statement per query shape instead of one per call.
- No values in the SQL text apart from the code-generated `max_distance` and
  expiry intervals.

**Negative.**

- Needs a backend that binds a `vector` parameter: kura_postgres 2.x on minato,
  which bunko is tested against. A repo on a pgo-based kura_postgres (0.x) can
  no longer run bunko's queries.
