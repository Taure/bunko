# 9. Filtered listing and kind-scoped expiry

Date: 2026-12-17

## Status

Accepted. Extends [ADR 0006](0006-forgetting-decay-ttl.md).

## Context

`bunko_store:all/2` returns every memory in a namespace, each with its embedding.
A consumer that wants "memories of one kind from the last two weeks" has to read
the whole namespace and filter in Erlang, so every read grows with the table and
parses one vector per row it then throws away. The first consumer (agent_lab)
does exactly this on every scheduled run.

`expire/3` deletes by age or idle time across the whole namespace. A namespace
that mixes short-lived memories with ones kept for good (a post history, say)
cannot expire one without the other.

## Decision

- **`all/3`**, an optional `bunko_store` callback, takes a `list_query()`:
  `filter` (the same metadata containment filter as `search/5`), `max_age_seconds`
  (by `inserted_at`), and `embedding` (default `true`; `false` returns `[]` and
  never reads the vector). Results are newest first. `all/2` is unchanged.
- **`expire/3` honours `filter`.** It narrows the age and idle windows; on its own
  it deletes nothing, so a filter can never widen a delete.
- Every value is bound as a parameter ([ADR 0008](0008-bound-query-vector.md)).

## Consequences

- A consumer reads only the rows it needs, in the database, without vectors.
- One kind can expire while another in the same namespace is kept.
- Stores that do not implement `all/3` are still valid; calling it on them fails.
