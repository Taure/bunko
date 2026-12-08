# 8. Bind every query value as a parameter

Date: 2026-12-08

## Status

Accepted. Supersedes the inlined vector literal in
[ADR 0001](0001-memory-model.md), [ADR 0002](0002-query-time-retrieval-options.md)
and [ADR 0004](0004-hybrid-search-rrf.md).

## Context

`bunko_store_pgvector` inlined every vector into the SQL text as
`'[...]'::vector`, because pgo could not bind a `vector` parameter. The
`max_distance` threshold, the hybrid pool size and `rrf_k`, and the expiry
intervals were also written into the SQL text. kura now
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
`embedding` column or the `<=>` operand.

Every other value is bound too: the metadata filter (`$N::jsonb`),
`max_distance` (`<= $N::float8`), the row limit, the hybrid pool size
(`LIMIT $N`) and `rrf_k` (`1.0 / ($N::bigint + rank)`), and the expiry ages
(`make_interval(secs => $N::float8)`). Placeholders are numbered in the order
the values are appended. The SQL text therefore depends only on the query shape:
hybrid or not, filtered or not, with or without `max_distance`, and which expiry
limits are set. Nothing from the caller is written into it.

`K` and `rrf_pool` are capped at 1000 rows, so a caller cannot ask one query to
rank or return an unbounded number of rows.

## Consequences

**Positive.**

- One parsed statement per query shape instead of one per call.
- No values in the SQL text.

**Negative.**

- Needs a backend that binds a `vector` parameter: kura_postgres 2.x on minato,
  which bunko is tested against. pgo cannot bind a `vector` parameter, so a
  repo on a pgo-based kura_postgres (0.x) can no longer run bunko's queries.
- A `limit` or `rrf_pool` above 1000 returns at most 1000 rows.
