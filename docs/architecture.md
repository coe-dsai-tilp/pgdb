# Architecture

How the databases of the services are kept apart, and what they get from Core.
The pattern is the one of the forum draft in
[commons](https://github.com/coe-dsai-tilp/commons/tree/develop/docs/forum).
Items marked _(assumed)_ need confirmation.

```mermaid
flowchart LR
    subgraph core ["Core, in this repository"]
        capi[Core API]
        cdb[(Core database)]
        capi --> cdb
    end
    subgraph search ["Search, in this repository"]
        sapi[Search service]
        swork[Indexing worker]
        sdb[(Search database)]
        sapi --> sdb
        swork --> sdb
    end
    subgraph forum ["Forum, its database in this repository"]
        fapi[Forum service]
        fdb[(Forum database)]
        fapi --> fdb
    end
    sapi -- "what may this caller do?" --> capi
    swork -- "settings of each Run" --> capi
    fapi -- "what may this caller do?" --> capi
```

Core's database came here from `commons` on 2026-12-23, see
[core/](core/README.md). It is still a database of its own.

The databases exist, and the Core API is being built in
[api](https://github.com/coe-dsai-tilp/api). The search service and the indexing
worker are in [search](https://github.com/coe-dsai-tilp/search). The forum service is
not built.

## Rules

These follow the forum draft, which is itself not decided. That search has its own
database is in `commons` (`docs/services-split.md`, section 11). How search learns
what a caller may see is still open there, so rules 3 and 5 are _(assumed)_.

1. **One database per service.** No table is shared, and no service reads the
   database of another.
2. **Core's ids are plain `uuid` columns,** with no foreign key to Core.
3. **Permissions stay in Core.** The service asks Core on each request, passes
   the answer to its database for one transaction, and never stores it.
4. **Each service has its own roles,** `<service>_app` and `<service>_worker`.
   Core's are `commons_app` and `commons_worker`.
   Nobody else is given rights on its tables, so no service can read the tables of
   another, even on one server.
5. **When Core is down, nobody's permissions can be checked.** So a service shows
   nothing that needs a permission. Search shows nothing at all.

## Search and the forum

| | Forum (draft) | Search |
|---|---|---|
| Permissions | From Core on each request, set as `forum.grants` | From Core on each request, set as `search.grants` |
| Copied from Core | Display names, and the ids of the Run, Course and Org of a thread | The same ids, and Run settings: status, access, start and current revision |
| Someone signed out | Sees nothing | Finds public content |
| While Core is down | Cannot check permissions. What still works is open (scenario F7) | Finds nothing. The service returns an error |
| How the database enforces it | Row-level security | The API may only call two search functions, and can read no table |

The Run settings that search copies hold no permissions. But a Run's status and
access help decide who finds what, and the forum copies no such setting.
`docs/api-internal.md` in `commons` says that nothing from Core is cached beyond
one request, in the rule against copying permissions. So the copy still needs to be
confirmed there.

## Hosting

Not decided. See
[issue 4](https://github.com/coe-dsai-tilp/pgdb/issues/4). There are three
levels:

1. One PostgreSQL server for all, with one database per service.
2. A PostgreSQL server per service, on one machine.
3. A machine per service.

A mix is possible too, for example search on a server of its own, and Core and the
forum on another. The plan in `commons` today is one RDS server for Core and the
forum (`infra/docs/decisions.md`, D2). Search is not in it. Whether sharing is
acceptable has been asked there (infra audit, Q8 and Q9) and is not answered.

The work here does not depend on the answer. A service needs only its own
database, and finds it through `DATABASE_URL`. The migrations are the same for
all three.

What changes is what a crash can reach. Separate databases keep the data apart,
but whatever is shared can still take down every service that uses it: the
server at level 1, and the machine at levels 1 and 2. Core's API stays shared at
every level, because it answers for permissions.

Decide before real data goes in. Moving a database later means copying the data,
creating the roles, logins and extensions on the new server, and changing
`DATABASE_URL`.

## Adding a service

1. Make `src/<service>/migrations/`, with a first migration that sets the time
   zone and creates the two roles and the shared trigger functions.
2. Copy `tests/run.sh` from another service, and write its checks.
3. Describe it in `docs/<service>/`, and add it to the table in the
   [README](../README.md).
