# Changelog

All notable changes to the Red Arch Knowledge Management Platform are documented in
this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security — The Go API services no longer trust client-supplied IP headers

`api-go` and `brain-api-go` used chi's `RealIP` middleware, which chi v5.3.0
deprecated as spoofable (GHSA-3fxj-6jh8-hvhx, GHSA-rjr7-jggh-pgcp,
GHSA-9g5q-2w5x-hmxf): it overwrote `r.RemoteAddr` with `True-Client-IP`, `X-Real-IP`
or the leftmost `X-Forwarded-For` entry from any caller, so a client could put any IP
it liked in the access log. Both services now resolve the client IP with chi's
`ClientIPFromXFF` (read it with `middleware.GetClientIP`; the request logger does),
which believes `X-Forwarded-For` only when the TCP peer is a listed proxy and never
reads `True-Client-IP` or `X-Real-IP`. `r.RemoteAddr` is no longer modified.

- New `API_TRUSTED_PROXY_CIDRS` / `BRAIN_API_TRUSTED_PROXY_CIDRS` (comma-separated
  CIDRs). Empty, the default, trusts no proxy and logs the TCP peer. An invalid CIDR
  stops the service at startup.
- chi is upgraded to v5.5.0 in every Go module; the trusted-peer check in
  `ClientIPFromXFF` is missing from v5.3.0.
- The access log's `from` field is now the bare client IP (`203.0.113.7`), not
  `host:port`. When no client IP resolves (a trusted proxy sent no usable
  `X-Forwarded-For`), it falls back to the proxy's `host:port`.

### Added — Agents can search documents for exact words and read whole documents

Retrieval was dense-only: an agent got the few passages that ranked closest to a
question. A specific name, code or phrase could rank too low to come back at all, and
an answer that continued past the matching passage (a list, a table, a procedure) was
out of reach. Two read tools close that gap, for the chat's Agentic mode (FactAgent),
Agent Office agents, and the chat Assistant:

- `grep_documents` — every document containing the words (`all`, the default), any of
  them (`any`), or an exact `phrase`; whole-word, any case. Results are ranked (title
  hit, distinct terms, occurrences) with a snippet per hit labelled by chunk number.
- `read_document` — one document in reading order, paged by characters
  (`start_chunk` / `next_chunk`), stitched back together from its chunks with ingest's
  sentence overlap removed and section headings restored.

Both read the chunk store, so they cover every format (an uploaded PDF has no text
anywhere else), and apply the same access masks and folder tags as ranked search: an
explicit empty scope reads nothing, and a missing document and an unreadable one give
the same answer. Agent Office tools resolve their reach through the same function as
`search_knowledge` (actor, API key, or the `knowledge_scope` grant); a scoped key's run
may use both. brain-api exposes them as `POST /api/text-search` and
`POST /api/document-read`. Chunk collections get a full-text index on `text` — created
on first use for existing collections (no re-ingest), in the background for large
ones, and never allowed to fail an ingest. FactAgent passage results now carry the
`document_key` and chunk that `read_document` needs.

### Security — The chat Assistant's knowledge search reads with the caller's permissions

`search_knowledge_base` in the chat Assistant called brain-api without access masks,
which brain-api treats as unrestricted, so since the Assistant was opened to every
member a member could get answers drawn from documents they cannot open. It now
passes the caller's masks, resolved exactly as the member chat resolves them (an org
admin stays unrestricted).

### Fixed — A duplicate unique field on a record write is a 409, not a 500

Creating or updating a custom-entity record with a value another record already holds
in a unique field (or a one-to-one relationship) raised an unhandled `IntegrityError`:
a `500` for the caller, and an aborted transaction for anything sharing the session.

- `DynamicEntityRepository` runs each record `INSERT`/`UPDATE` in a savepoint and turns
  a unique violation into `RecordConflictError`, naming the field slug but never the
  conflicting value. The savepoint keeps the surrounding transaction usable, so a
  workflow step, an import loop or an agent tool that reports the error and carries on
  no longer fails on its next statement. Other integrity errors are re-raised unchanged.
- `POST`/`PATCH` on `/api/entities/{slug}/records` and `/api/v1/entities/{slug}/records`
  return `409` with that message. `RecordConflictError` subclasses `EntityRecordError`,
  so agent tools, migration import and forms report it as they already report a bad
  payload, and an app-wide handler maps any that escapes elsewhere to `409`.

### Fixed — Deleting an org drops its custom-entity tables

`DELETE /api/orgs/{org_id}` cascaded the org's catalog rows and records away but left its
generated `ce_*` (entity) and `cej_*` (many-to-many join) tables behind, empty. They are
now dropped in the same transaction, before the org row (`EntityService.drop_all_tables`,
one `DROP TABLE` for the set so entities that reference each other drop together; only
that org's tables). The drop is best-effort inside a savepoint: if a table can't be
dropped (another role owns it, a lock timeout) the org is still deleted and the failure
is logged, as the brain-api cleanup already is.

### Security — Reserved metadata keys are refused on the internal document routes and dropped on import

Ingest-time stripping of index-owned metadata keys (`access_keys`, `tenant_id`, `tags`,
`document_key`, `type`, …) already shipped in #78 (`RESERVED_INGEST_METADATA_KEYS`;
`withUserMetadata` in Go), as did the 422 on the public API and the agent
`create_document` check. This closes the remaining entry points:

- **`POST /api/documents` and `PATCH /api/documents/{id}` return 422** naming any
  reserved key in `metadata`, instead of storing a key that ingest then ignores. They
  share the public API's set and check (`RESERVED_METADATA_KEYS`,
  `reject_reserved_metadata_keys`) but keep their looser shape rules, so nested metadata
  such as upload `attributes` is still accepted. A unit test keeps that set equal to
  brain-api's `RESERVED_INGEST_METADATA_KEYS`.
- **Migration bundle import drops reserved keys** from imported document metadata rather
  than rejecting the bundle, so an export taken from an org that stored them earlier still
  re-imports.
- New tests: the ingest pipeline against a real Qdrant (metadata cannot make restricted
  chunks public or redirect them to another `document_key`), and Go `IngestDocument` end
  to end over both chunk and document payloads.

### Security — An agent's `attach_document` is held to the API key's write rules

In a run started through an API key, `create_document` needed `knowledge:write` on the
key and counted against the key's daily write cap (`API_KEY_DOCUMENT_WRITES_PER_DAY`), but
`attach_document` — which writes the same kind of knowledge-base document, as a work-order
deliverable — did neither, so an org key without `knowledge:write` could still add
documents through an agent, uncapped. Both tools now go through one gate
(`key_run_write_refusal` / `count_key_run_write` in `services/agents/tools/documents.py`):
the key still valid and holding `knowledge:write`; for a scoped key, a folder in its set
that its masks may add to (scoped runs are still not offered `attach_document`); the shared
daily cap, counted after the commit. A key-started run's attached documents have no
uploader, as with `create_document`.

### Security — Folder permissions are inherited by `parent_id`, never by name path

Two top-level folders may share a name (the `(org_id, name, parent_id)` unique constraint
does not bind `NULL` parents), and so may their children — giving identical `dot_path`s.
Inheritance and propagation still resolved the tree by `dot_path`, so such a pair could
pick up each other's permissions: a folder under the public twin inherited the restricted
twin's masks (or the reverse — a restricted subtree read as public in folder lists), a
permission change on one root re-scoped the other root's documents in the index, renaming
one root rewrote the other's paths, and moving a root under its twin's child was refused as
a cycle. `FolderRepository` now walks `parent_id` for `ancestors` /
`nearest_configured_ancestor` / `nearest_contributor_configured_ancestor` (and so
`effective_view_masks` / `effective_contributor_masks`), `descendants` (a recursive CTE,
generalised from the key path's `visible_subtrees`), `list_visible_to_masks`, the
propagation boundary check, the move cycle check, and the `dot_path` rebuild after a rename
or move (rebuilt from names down the `parent_id` tree, which also repairs a drifted path).
`dot_path` is now a display string only. The Go API's folder descendant, child-count and
path-rewrite queries walk `parent_id` too. No unique index on root names is added.

**After deploy:** documents in a folder with a same-named root twin may carry the wrong
masks or folder tags in the index from an earlier propagation. Re-saving the permissions of
each such root (or of the affected folders) re-propagates the correct values.

### Fixed — Folder path rewrites: timestamps, org scoping and a swallowed failure

- The Python API's subtree `dot_path` rewrite (raw SQL, so outside the ORM's `onupdate`)
  now bumps `updated_at` on every folder it rewrites.
- The Go API's recursive folder queries (`GetFolderDescendants`, `CountFolderDescendants`,
  `UpdateFolderDotPath`) carry an explicit `org_id` predicate at every step, as defence in
  depth alongside RLS; a corrupt cross-org `parent_id` link is no longer walked.
- `PATCH /api/folders/{id}` in the Go API logged a failed descendant path rewrite and still
  returned 200. It now rolls back the request's transaction (folder update included) and
  returns 500 (`TenantConn.Rollback`).

### Changed — Docker images install the versions pinned in `uv.lock`

The api, worker and brain-api images copied `uv.lock` but ran `uv pip install -e ...`, which
re-resolved every dependency to the newest version the `pyproject.toml` ranges allow — so
images drifted from what CI tested (SQLAlchemy 2.1.3 was running against a lock of 2.0.48).
They now install `uv export --frozen --no-dev --no-emit-workspace --package <service>` with
`--require-hashes`, then the workspace packages editable with `--no-deps`; entrypoints,
paths and the non-root user are unchanged. CI's lint job runs `uv lock --check`.

**On the next deploy** every image's third-party packages move to the locked versions —
notably SQLAlchemy 2.1.3 → 2.0.48, which also clears the OpenTelemetry SQLAlchemy
instrumentation error logged under 2.1.

### Changed — Reserved metadata keys have a single definition

The reserved-key set and its checks now live in one module,
`api.schemas.reserved_metadata` (`RESERVED_METADATA_KEYS`, `reject_reserved_metadata_keys`,
`strip_reserved_metadata_keys`), used by the `/api/v1` write schema, the first-party
document schemas, the agent `create_document` tool and migration import — no other copy
remains in the API. `test_reserved_metadata_parity.py` keeps it equal to brain-api's Python
`RESERVED_INGEST_METADATA_KEYS` and the Go `reservedIngestMetadataKeys` map (parsed from
source), replacing the Python-only equality test. Import now logs a warning naming the
reserved keys it dropped from a document.

`PATCH /api/documents/{id}` now checks reserved keys against the document's **stored**
metadata instead of in the request schema: it refuses (422) only a reserved key the PATCH
adds or whose value it changes. A document stored before the rule with such a key — some
carry their own `document_key` in metadata — stays editable even by a client that re-sends
the metadata it loaded; the unchanged key stays stored and brain-api still drops it at
ingest. `POST` stays strict.

### Fixed — The Go worker dropped a change to public (`new_access_keys: []`)

`worker-go`'s update-metadata task and brain client (and `api-go`'s queue payload) used
`[]int` / `[]string` with `omitempty`, so `new_access_keys: []` (document made public —
brain-api stores `[0]`) and `new_tags: []` (tags cleared) were silently dropped and the
document stayed restricted or kept a stale folder tag. They are now pointer-to-slice
fields: absent/`null` = no change, `[]` = sent as `[]`, matching the Python worker, which
forwards the API's payload unchanged.

### Changed — Folders that name only some dimensions are now visible to the members they name

**This changes what existing members can see.** A folder's viewer config leaves any
dimension it does not name as a wildcard: `{"department": "Finance"}` means "Finance, in
any region, role or group". But member masks were exact, and every place that filters on
masks — folder visibility, Qdrant, the fact graph — compares integers for equality, so a
wildcard never equalled anything a member held. Such folders were visible to **no
member at all**: only org admins, who bypass masks, could see them, in folder and
document lists, search, chat and agent answers alike. It failed closed, but it made
partially-scoped folders useless.

- A member's masks now include wildcard variants, built per dimension (each dimension's
  assigned values plus its wildcard; the org is never wildcarded) by one shared helper,
  `access_mask.member_masks`, used by `calculate_user_masks_from_membership` — the single
  resolution point for members, agent actors and dimension-bound API keys. Equality against
  that set is exactly `access_mask.matches`, tested exhaustively. The Go `accessmask`
  package gains the same `MemberMasks` / `ExpandWildcards` / `ExpandMemberMasks`.
- **On deploy, members gain access to partially-scoped folders that match them**, and to
  those folders' documents, chunks and facts. No data or re-ingest is involved. Before
  deploying, org admins should check for folder configs written on the assumption that
  they were effectively admin-only. Folders that name every dimension, and unrestricted
  folders, behave as before.
- A member sends `(regions+1)(departments+1)(roles+1)(groups+1)` masks. The API and
  every brain-api request that takes masks now share one cap, 8192 (the RAG request's was
  256; search, chat and agent requests had none). A membership over it fails closed with
  a `422` that says why, never a truncated filter.
- Creating a region, role, group or department now stops before its wildcard number
  (31 / 31 / 127 / 15) with a `409`: a dimension numbered at the wildcard would read as
  "any". Existing data is not changed — `docs/RBAC.md` has a read-only query to find any
  such rows.

### Added — API keys limited to dimension assignments and folders, and documents sent in over the public API

An org API key saw the whole organisation's knowledge. Its *operations* were gated by
scopes, but `service_key_access_keys()` returned "unrestricted", so v1 search and chat
ignored folder permissions entirely: an external agent platform holding one key could
read HR's documents and facts as easily as its own. And `/api/v1/knowledge` could only
read, so the same platform had nowhere to put the reports and project documents its
agents produce.

- **A key can be minted with its own regions, roles, groups and departments** (any
  subset; Admin Area → API & Keys → *Knowledge access*; migration `053`:
  `api_keys.access_mode` plus `api_key_regions` / `_roles` / `_groups` / `_departments`).
  It then searches, chats, lists folders and reads documents, chunks and summaries with
  **exactly the masks a member holding those assignments would have** (one builder,
  `calculate_masks_from_assignments`, serves both). No member profile is involved.
  Folders and documents it cannot see are `404`, and for chunks and summaries brain-api
  is never asked. Keys minted with no assignments (and every existing key) are
  `access_mode = 'org'` and behave exactly as before.
- **Folders only narrow** (`api_key_folders`). A key may also list folders; it then reads
  only those folders and their subfolders, intersected with what its masks may see — a
  folder never grants anything the assignments lack, and a key with folders but no
  dimensions reads like a member with no assignments, never org-wide. A folder outside the
  list is a `404 folder not found`; `folder_tags` is always sent to brain-api for search
  **and** chat (graph facts included); a key whose folders are all hidden gets an empty
  answer without brain-api being called. More than 1024 folders is a `422`, at mint as
  well as per request. Subfolders are found by walking `parent_id` from the listed
  folders (index `ix_folders_parent_id`), never by the name-built path — two top-level
  folders may share a name, and a path match would let a new root "Finance" join a key
  that lists the other one. **Moving a folder under a listed folder widens the key's
  folder set** to include it (its masks still cap what it reads).
- **Graph facts honour the folder limit.** A folder-limited chat only gets a fact when one
  document that states it is both inside the folders and readable by the masks (checked on
  the same document, so a public document elsewhere cannot carry a fact in). Document nodes
  in the graph now carry their folder tags, kept current when a document's metadata or
  masks change. **Run `python -m brain_api.backfill_document_tags --tenant-id <org>` once
  per org** for documents ingested before this change; until then folder-limited callers
  get no graph facts from them (passages are unaffected).
- **Assignments are resolved on every request and fail closed.** A scoped key with no
  assignment rows, or one that no longer resolves inside its org, is a `403`; one whose
  assignments exceed the mask cap is a `422`. Minting checks that every id belongs to the
  key's org, that the masks stay under the cap and that every listed folder is visible to
  them (a `422`; hidden folders are named by path), and commits the key before the
  response carries its plaintext. Assignments cannot be edited (revoke and re-issue).
  Deleting a region, role, group, department or folder that an active key holds is a
  `409` naming the keys; rows of revoked or expired keys are released first (the admin
  list then says so instead of calling the key broken). The database refuses it too
  (`NO ACTION`, deferred to commit so deleting the whole org still cascades); a mint and a
  delete of the same item lock it (`FOR SHARE` / `FOR UPDATE`) and check that constraint
  in the handler, so a race is a `409`, never a `500` or a `204` that later rolls back.
- **A scoped key holds only scope-aware scopes** (search, knowledge, agents, work
  orders) and no wildcard; minting refuses anything else, and the other routes refuse a
  scoped key even if it somehow holds their scope. Assignments cannot narrow records,
  reports, entities, workflows or config, so such a key must not be allowed to reach them.
- **The create form** (Admin Area → API & Keys) loads every region, role, group,
  department and folder (all pages; it says so if a list is cut short), keeps the admin's
  scope selection when assignments are toggled and names the scopes a scoped key will
  leave out, and shows folder paths instead of ids in mint errors.
- **Runs started through the API stay inside the key's limits.** Runs and work orders
  created via `/api/v1` have no actor and no filing profile (a key is not a person); they
  are marked `via_api_key` with the key's id (inherited by delegations, consults,
  escalations, reviews, work-order dispatch and continuations). Their knowledge search
  never reaches another org and reads with the **key's** reach even when a person started
  the key-filed work order (an org key's run then follows the unattended rule). **Every
  tool call** re-checks the key (one primary-key read); once it is revoked, expired,
  deleted or invalid every tool is refused — allowlisted ones too — and the run ends with
  status `error`. `create_document` needs `knowledge:write` on the key (org keys too) and
  counts against the key's daily write cap. A scoped key's run searches with the key's
  masks and folders — checked before the agent's `knowledge_scope: "org"` grant, so it can
  never become unrestricted. It may use only mask-aware tools (knowledge search,
  `create_document` into the key's folders that its masks may add to, its own work order,
  delegation, a person, the public web); records, workflows, work-order artifacts, other
  runs, batch generation, local execution and MCP tools are refused. A scoped key sees
  only the runs and work orders it created, and lists agents as summaries (no persona,
  params, grants or MCP servers).
- **Developers who applied an earlier draft of migration `053`** (with
  `api_keys.profile_id`) must run `alembic downgrade 052` before upgrading again.
- **`POST /api/v1/knowledge/documents`** (new `knowledge:write` scope) takes text (JSON) or
  a file (multipart) into a folder and runs the same ingest the UI does; the response is
  the document id and its status, polled via `GET /knowledge/documents/{id}`. A caller's
  `external_ref` (unique per folder) makes it idempotent: the same ref with new content
  replaces that document and re-ingests it under a row lock, identical content is not
  re-ingested (a new title or metadata is still applied), and a failed or stuck ingest is
  re-run. A broker or brain-api outage is a `503` the caller can retry, never a document
  silently stuck in `PENDING`. A scoped key may only write where its assignments may add,
  inside its folders when it lists any — visible folder, and a contributor mask when the
  folder sets contributor permissions — which makes this the first write path that
  enforces contributor masks; a ref used by a document the key cannot see is reported as
  an ordinary conflict, and a document with its own contributor config needs a matching
  contributor mask. Documents written by a key have no uploader. Org keys may write
  anywhere in their org, like an org admin.
- **`knowledge:write` is a sensitive scope**: like `config:write`, it is never granted by a
  `*` or `knowledge:*` wildcard, so no existing key gains it. Each key may also write at
  most `API_KEY_DOCUMENT_WRITES_PER_DAY` documents (default 500) — agent-run
  `create_document` calls included — because every write is an LLM-billed ingest; refused and unchanged requests do not count, and an exhausted key
  is refused before its upload is read.
- Uploads are bounded before they are spooled (declared length checked, body counted as
  it streams), filenames are sanitised and capped, NUL characters and deeply nested
  metadata are a `422`, and objects left by a failed write are deleted.

### Security — The `folder:` tag prefix is reserved

Folder-limited retrieval matches `folder:<folder-id>` in a document's index tags (Qdrant
`tags`, Neo4j `d.tags`) — the same list that carries the document's own user tags. A
member who could tag a document `folder:<another folder's id>` could therefore make it
appear inside a folder-limited key's (or a folder-scoped chat's) search. Tag names
starting with `folder:` (any case, after trimming) are now refused (`422`) on create and
rename, skipped by config import, refused by the tag repository, and dropped wherever the
API builds a document's index tags, so only the server-appended folder tag carries the
prefix. Existing data is not changed; find such tags (read-only) with
`SELECT org_id, id, name FROM tags WHERE lower(btrim(name)) LIKE 'folder:%';` and rename
or delete them, then re-save the documents that carry them.

### Changed — An empty retrieval scope now means "nothing", not "everything"

brain-api folded an empty `access_keys` or `folder_tags` list into "no filter", and
`BrainAPIClient` sent `[]` for unrestricted callers, so any caller that computed an empty
scope and forgot to short-circuit read the whole tenant. Now absent/`null` is "no filter"
and an explicit `[]` is "nothing readable" — search, chat, ask and agent ask answer empty
without querying anything — and the client sends `null` for unrestricted callers (org
admins, org-wide keys, trusted workflows). brain-api and the API must be deployed
together: an older API would send `[]` for org admins and get empty answers.

### Fixed — Public documents vanished from restricted search after a move or permission change

Ingest stores a public document's chunks with the `[0]` sentinel that every mask-filtered
search includes, but a metadata update (moving the document, changing its folder's
permissions, a metadata-only API write) stored `[]`, which matches nothing — so the
document disappeared for everyone but org admins. The Python and Go vector stores now
store `[0]` for `[]`. **Repair existing chunks** (idempotent) with
`python -m brain_api.backfill_document_tags --tenant-id <org> --repair-empty-masks`. The
backfill now also counts and logs documents it had to skip (no first chunk) and prints
totals; it exits non-zero only when a tenant failed.

### Security — Document metadata could rewrite a document's own access masks

Caller-supplied document metadata was spread into every chunk and document payload
*after* the fields retrieval filters on, so a document created with
`metadata: {"access_keys": [0]}` was indexed as public whatever its folder said — and
`tags`, `document_key`, `tenant_id` and `type` could be overridden the same way. Any
member who could create a document (`POST /api/documents`) or edit its metadata
(`PATCH /api/documents/{id}`) could do this; the flaw has been present since 2026-04-13
(`1be75759`). It applied to the first-party routes, the agent `create_document` tool and
migration import, and to the Go brain-api. Ingest now drops those fields from metadata
and always sets them itself (`RESERVED_INGEST_METADATA_KEYS`; `withUserMetadata` in Go),
the public `/api/v1` write rejects them with a `422` (v1 metadata is limited to flat
scalar values), and the agent `create_document` tool rejects them and any non-object
metadata. The first-party routes and import are closed by the entry above.

**After deploying, check documents indexed before the fix.** Stripping applies to new
ingests only; chunks already written with overridden fields stay as they are until the
document is re-ingested. Run, read-only, as a role that can see every org:

```sql
SELECT d.org_id, d.id, d.document_key, d.title,
       ARRAY(SELECT k FROM jsonb_object_keys(d.metadata) k
             WHERE k = ANY (ARRAY['tenant_id','document_key','document_id','document_title','tags',
                                  'access_keys','type','text','summary','summary_tree',
                                  'chunk_order','section'])) AS reserved_keys
FROM documents d
WHERE jsonb_typeof(d.metadata) = 'object'
  AND d.metadata ?| ARRAY['tenant_id','document_key','document_id','document_title','tags',
                          'access_keys','type','text','summary','summary_tree',
                          'chunk_order','section'];
```

For each row: remove the reserved keys from the document's metadata and reprocess it, so
ingest purges its chunks by the real `document_key` and rewrites them with the folder's
masks. Chunks written under a forged `document_key` or `tenant_id` are not found by that
purge; delete them from the `{org_id}-chunks` / `{org_id}-documents` collections by their
forged key. No rows means nothing to clean up.

### Fixed — Reading a restricted document by id, and facts that kept old permissions

- `GET /api/documents/{id}` and its `/content`, `/chunks`, `/summary`, `/logs` and
  `/by-key` siblings resolved a document by id alone, so a member who learned a restricted
  document's id could read it in full. They now apply the same visibility rule as the
  public API (admins unaffected; a member can still open an unfiled document they
  uploaded). The member list now also honours each document's own viewer override.
- A fact's visibility followed whichever document stated it first, and never changed: a
  document moved from a public folder to a restricted one kept public facts, and a fact
  first stated publicly stayed public after that document was deleted even if only an HR
  document still stated it. A fact is now visible to whoever can see at least one of its
  source documents — its masks are the union of its sources', recomputed when a source is
  added, removed, moved or re-masked. Facts from documents ingested before this release
  get their masks recorded on the next reprocess or move.

Still open, documented in `docs/RBAC.md`: first-party document *writes* do not check
folder permissions, and the legacy triplet graph search (data ingested before the fact
engine) can surface a relationship when either end is visible.

### Added — An acceptance auditor: does the delivered work answer what was asked?

The gap the other completion checks cannot close. Evidence proves *something* was
produced; the deliverable rule proves *something* was attached. Neither can tell whether
the something is what the person wanted.

The case: a person filed **"Check out SEO on redarchlabs.com and tell me what you
think."** Four levels of delegation each restated it slightly more abstractly — audit
the site → run a crawl → design a crawler → write up the crawler design — until the work
underway was crawler architecture. An adversarial review board of three agents then read
that design and argued about render-completeness heuristics and threat models for four
rounds. Every reviewer judged the design on its own terms. None asked whether anybody
wanted a crawler. Nine steps closed green and the website was never opened. No single
hop was unreasonable, which is exactly why no reviewer inside the chain could catch it:
each agent evaluates against the brief it was handed, and the brief is what drifted.

- **`services/agents/acceptance.py`** runs once, on the step that closes an order, and
  is built to be uncontaminated: it reads the **original title and body as the person
  typed them** — the one artifact in the system that never changed — plus the attached
  artifacts and the closing report. Never the task list (re-planned four times), never
  the delegation briefs, never the reasoning transcript. A reviewer that reads the
  author's reasoning adopts it, which is the documented failure mode of the existing
  review board. Platform notices (⛔/✅/⚠️/🏛️) are filtered out of what it sees, since a
  diary of bookkeeping reads as activity.
- **On FAIL the order does not close**: the transition is refused with the gap named, a
  diary line is written, and the org admins are told. Nothing is lost — the order stays
  open, so a person can redirect it or overrule the auditor.
- **It fails open.** No key, a model error, or a reply with no verdict all let the
  transition through and record that no check happened — a skip must never read as a
  pass. `AGENT_ACCEPTANCE_ENFORCE=false` records verdicts without blocking, which is how
  to try it on a live org first. Model is `AGENT_ACCEPTANCE_MODEL` (default
  `gpt-5-mini`): one short call per closing order.

Verified against the real order: `FAIL — asked for an SEO review of redarchlabs.com and
received an engineering buildability/rendering-completion report unrelated to SEO.`

### Fixed — An opinion order is not made to produce paperwork

The "last step needs something attached" rule shipped moments earlier applied to every
order, including *"tell me what you think"* — which is answered by an answer. It now
applies only when the brief promises a file, or when the agent's own plan said it would
attach one. Demanding an attachment otherwise makes an agent produce a document nobody
asked for purely to satisfy a check, which is the same drift-into-paperwork the
surrounding work exists to stop.

### Added — An agent cannot declare its own work done

An SEO work order finished with nine steps marked `done`, an adversarial review board
passed, and the thing actually asked for — open this website and audit it — never
attempted. What was delivered was a well-argued document about how one would build a
crawler. Nothing in the system could tell the difference: `done` was a string an agent
wrote about itself, and no code path anywhere could disagree. An agent's output is prose
about work, so prose about work is indistinguishable from work unless something refuses
it. These rules are taken from a definition-of-done that already works in practice
(`redarchlabs-agents/docs/agent-org/definition-of-done.md`) — *you never self-declare
done*, enforced at the transition rather than asked for in a prompt.

- **`done` requires evidence.** `update_work_order_task` takes a required sentence
  naming what was produced and where it is, which is recorded in the diary under the
  agent's own name. "done", "ok" and "completed the task" fall below the floor. Only
  `done` is gated — demanding evidence to say "I have started" is the bureaucracy that
  gets a rule routed around.
- **The last step cannot close an order with nothing attached.** When every other step
  is done or carried and the order has no output artifact, the final transition is
  refused and the agent is told to attach the deliverable or leave the step open and say
  what stopped it. Not a per-task artifact rule: plenty of real steps produce no file,
  and that rule would be satisfied by attaching junk.
- **A plan that owes an output gets a step for handing it over.** When the brief promises
  something a person opens — report, audit, CSV, design, summary — `set_work_order_tasks`
  appends a delivery step unless the agent already planned one. A plan that produces a
  report and never says "attach it" ends with the report inside the agent's own
  transcript, which is the same as never having written it. Orders that only want an
  opinion are left alone.
- The work-order prompt now states the rule up front, including the sentence that names
  the actual failure: *writing about the work is not the work.*

### Added — The Agents page shows who is working and who needs you

The roster rendered identically during a live run and at 3am — name, kind, provider,
model, all true whether or not anything was happening. The only way to learn an agent
was mid-task, or had been sitting on a question for an hour, was to open the work order
it happened to be attached to.

- **Two badges, `GET /api/agents/activity`** (`services/agents/roster_activity.py`):
  **Working** (green, spinner) when a run of theirs is queued or running, **Needs you**
  (amber, matching the header bell) when a person is the blocker — a pending approval or
  a question asked of a human. `needs_you` wins when both are true, since a second run
  can be underway while the first sits parked, and only one of those is something you
  can act on. Counts are shown when there is more than one.
- **A run parked on a peer consult is not "needs you"** — nobody is asking a person
  anything, and a badge that calls for help when none is wanted stops being read.
- Idle agents get no badge at all: a row of "idle" chips makes the two that matter
  harder to find. The endpoint returns only agents with something going on, polled every
  8s and gated on tab visibility.
- **The busy ones sort to the top** — needs-you, then working, then the rest in name
  order. An alphabetical roster buries the one agent that is stuck behind fourteen that
  are asleep. The sort is stable, so agents inside a band hold their position instead of
  reshuffling under the cursor on every poll.
- **"Needs you" is clickable and answerable in place.** It opens the agent's own pending
  approvals and questions with the same approve / deny / answer / let-it-decide actions
  the inbox has — the badge already said which agent was stuck, and making someone leave
  for a shared inbox to find that row again among everyone else's is where "I'll deal
  with it later" comes from. `ApprovalRead` gained `agent_id`/`agent_name` and
  `QuestionRead` gained `asked_by_agent_id` so a card can claim its own items.
- **A stale badge corrects itself instead of opening an empty box.** The badge is up to
  one poll behind, so it can still say "needs you" about something settled seconds ago
  in another tab. Clicking through to an empty dialog is a worse answer than closing it,
  refreshing the badge, and saying so in one line.

### Fixed — The inbox stops asking you to tick off work already done

Every approval and question notification stayed `unread` after its item was settled, and
the inbox's escalation section listed notifications of *every* kind — so the same
approval appeared twice, once as a real decision and once as a "Resolve" chore that did
nothing but clear the row. Observed live: eleven open rows, eight of them for items
decided hours earlier.

- **A notice settles with its item** (`notify.settle_notifications`). Deciding an
  approval or answering, declining, or voiding a question resolves that run's matching
  notification — guarded on nothing else of that kind being left pending, since a run may
  raise a second ask while the first is being decided. Escalations are untouched: they
  mean work stopped, and only a person decides those are done.
- **The escalation section lists escalations and reviews only.** Approvals and questions
  already have their own sections, with buttons that do something.
- **Unblocking a step retracts its alert** (`WorkOrderService.clear_blocked_alert`). The
  "needs a person before it can continue" alert stopped being true the moment the agent
  freed the step itself, but it stayed open — seen live, a step was blocked and marked
  done sixteen seconds later and the alert outlived both. Fires only when the *last*
  blocked step clears (four blocked and one freed still needs the same person), and on
  re-planning, which is how an order most often stops being blocked. Blocking again
  afterwards still alerts: the retraction is not a permanent silence.

### Fixed — `run_claude_code` tells the model how to succeed with it

An agent asked the CLI to build a Playwright crawler, hit the 300s ceiling, and
concluded from the bare timeout that it "cannot access the public web from this
environment" — then wrote a design document about crawling instead of fetching the page.
The tool could have opened that URL in fourteen seconds.

- **The description says what it is for**: one bounded job of a few minutes, and
  explicitly that it can fetch pages from the live web — which makes it the way to
  inspect a public URL when no web-research key is configured. `working_dir` now says it
  must already exist and is not created for you.
- **The timeout says what to do next** instead of only what failed: split the work, ask
  for the smallest next step, ask for the finding rather than the tooling that would
  produce it.
- **A missing `working_dir` lists the directories that do exist.** Naming only what is
  absent leaves the model with another guess; it invented `seo-crawler-playwright`, was
  told just that it was missing, and abandoned the tool rather than trying a real one.

### Fixed — An agent can see who its colleagues are

Nothing told an agent who its direct reports were. The roster existed in exactly one
place: the error you get back for naming a colleague that is not yours — which an agent
has to guess a name to see. Caught on the SEO work order: a chief-of-staff told to
"route the crawl through the engineering chain" reasoned its way to wanting the
technical-project-manager, could name nobody to send it to, escalated to a human twice,
and marked every remaining step blocked. Its own direct report owned that branch.

- **The system prompt names the direct reports and their kind** — coordinator, operator
  or advisory — because the kind is the routing fact: a coordinator passes work on, an
  advisory agent is a leaf. Consultable advisors are listed separately (`consult_peer`
  reaches any of them org-wide). Both lists cap at 20 names so a large org cannot push
  the actual work out of the context window; disabled reports are dropped, since
  delegating to one queues a run that never executes.
- **And it says that a skill further down is still reachable**: delegate to the
  coordinator whose branch owns it and let them pass it on. Without that sentence an
  agent reads a direct-reports-only list literally, concludes two levels down cannot be
  reached, and escalates instead of delegating.

### Fixed — `escalate` now wakes the supervisor it escalates to

An agent that escalated wrote a notification and nothing else. With a supervisor set,
that row was addressed to no role — so no person saw it — and no run was ever queued,
so the supervisor never woke up either. The report got back `{"status": "notified"}` and
believed it had handed the problem over. Caught live: a research-analyst offered its
human "escalate to chief-of-staff for platform access", the human picked it, the
escalation went nowhere, and the analyst then marked every remaining step `blocked`.

- **Escalating queues a run for the supervisor** (`trigger: "escalation"`, linked by
  `parent_run_id`, carrying the reporter's reason and context), the same mechanism
  delegation already used. The brief says the blocker is theirs to resolve and names the
  only three moves that change anything — a different report, a different route, or a
  person — because a supervisor handed a bare problem statement restates it and stops.
- **A human is paged only when no agent picks it up**: at the apex, when the supervisor
  is disabled (queueing a run for a disabled agent is the original bug in a new hat), or
  after `MAX_ESCALATION_HOPS`. The hop count rides in the run's input, so a
  `supervisor_id` cycle drawn by hand cannot queue runs forever, and five agents passing
  the same blocker along end at a person instead of at each other.
- **The capability warning names the keyless web route.** When an order is about the
  live web and `web_research` has no key (or nobody in reach holds it), the warning now
  also names the reachable agents that could open a page through `run_claude_code`,
  which reaches the web on the owner's Claude subscription and needs no API key. Only
  operators are listed — it is `EXECUTE`, so the kind-gate denies it to the advisory
  researcher that is the obvious agent to hand web work to. "Buy a key" was the wrong
  advice when the fix was picking a different agent.
- **Blocked means one step, not the whole list.** A run that could not finish was
  sweeping every step it had not reached to `blocked`, which hides which one actually
  needs help and reads as total failure. The work-order prompt now says to block only
  the stuck step, say what would unstick it, and escalate when a supervisor could clear
  it.

### Fixed — A blocked work order reaches a person

Seen live: "Check out SEO on redarchlabs.com" ran for five hours, asked four rounds of
questions, and ended with eight of nine steps `blocked`. Nothing said so. The stall
sweeper did write an escalation — into a list with no badge on it, on a page nobody was
on. The work order's own "Waiting on you" panel said nothing was waiting.

- **Escalations now surface where the work is.** The work order's approval queue lists
  unresolved escalations for that order, and the header bell counts them. It still does
  not count notifications generally — most are a record of something that happened and
  need nothing from you — but an escalation means work has already stopped.
- **Blocking a step raises an alert.** `update_work_order_task` moving a step to
  `blocked` writes a diary line and notifies, throttled to one alert per order until
  somebody clears it (an agent that hits a missing capability usually blocks every
  remaining step in the same turn). Blocking again after it is cleared alerts again.
- **A work order says at dispatch what its agents cannot do**
  (`services/agents/capability.py`). Reachability follows what the runtime actually
  enforces — `delegate_task` is direct-reports-only and barred to advisory agents, so an
  advisory agent is a leaf and anyone under it is unreachable. An order about the live
  web with no `web_research` in reach, a coordinator with no reports, or a request to
  change something with no operator in the chain each write one diary line and one
  notification, once. Advisory only: a wrong refusal would block real work.
- **`web_research` is `READ`, not `EXECUTE`.** The kind-gate reads `EXECUTE` as
  operator-only, so *no advisory agent could ever browse the web* whatever its grants —
  which is what left a research-analyst unable to open a single page. It is still
  grant-gated and still `side_effecting=False`.
- **Notifications from these paths can leave the app.** `WorkOrderService` now takes
  `Settings`, so a blocked step or capability gap goes out by email / the org's notify
  workflow when they are configured, instead of in-app only.
- **A message typed after the run ended is no longer thrown away.** The live panel's
  box steers a *run*; once every run had finished, the steer was refused ("that run is
  already done") and the text dropped on the floor — exactly when a person has
  something to add. It now becomes a reply on the work order: recorded in the diary,
  with a fresh run started from that history. The same fix passes through pasted
  attachments, which were parsed off the steer frame and then discarded.

### Added — `web_research` works on an Anthropic key, not just a Gemini one

- **Two backends, chosen by whichever key resolves.** Anthropic is preferred: the
  Messages API's server-side `web_search` **and** `web_fetch` mean it can open a
  *specific URL the question names*, which search-grounding cannot — and "audit this
  page" is most of what anyone asks a researcher for. Gemini's Google Search grounding
  (free tier, 1,500/day) stays as the fallback. Both return the same
  `{answer, sources, grounded}`, so nothing downstream knows which answered.
- Model is `AGENT_WEB_SEARCH_MODEL` (default `claude-opus-5`); paused server-tool turns
  are resumed, bounded; a tool-result error object is read as an error rather than
  iterated as results; a classifier refusal is reported instead of returning empty.
- With neither key configured the error **names both**, instead of sending whoever
  reads it to sign up for a vendor they may already have.

### Added — Agents can ask a question and actually get an answer

- **`ask_human` — an agent blocks for a person's typed answer.** Distinct from an approval,
  which is a yes/no on an action the agent already chose: this is the agent saying it is
  missing a fact, a preference, or a judgement only a person can supply. The run parks, the
  question lands in the agents inbox, and the answer comes back **as the result of the tool
  call that blocked**, so the same turn continues rather than restarting.
- **`consult_peer` now blocks for the peer's answer, and `reply_to_peer` delivers it.**
  Previously a consult filed a notification and returned `{"status": "sent"}` — which read as
  success while the answer went nowhere. A consult now queues a real run for the advisory
  agent (`trigger: "consult"`), and its `reply_to_peer` call resumes the agent that asked.
  Routing is unchanged (advisory targets only), plus a depth cap: a consult may not itself
  consult, so two advisors cannot ping-pong runs forever.
- **New `agent_questions` table (migration 047)** with the same hardened RLS + admin-bypass
  policy template as its siblings. `tool_call_id` is the load-bearing column — it names the
  parked call so the answer is injected into the right place in the run's resume state.
- **A question can no longer hang a run.** Every terminal transition settles both sides: a
  consult run that finishes *without* replying resumes its asker with an explicit "no answer",
  an asking run that ends voids its open questions (so a late answer cannot re-queue a dead
  run) and cancels the consult runs nobody is waiting on. Answering a run that already
  stopped records the answer and reports `resumed: false` rather than implying an agent acted
  on it.
- **Inbox UI**: `/agents/approvals` gains a "Questions for you" section with an answer box and
  a "Can't answer" action that unblocks the agent without answering. Peer consults are
  deliberately excluded — another agent owes that answer.

### Added — `SITE_ADMIN_EMAILS` pre-authorizes an admin who has never signed in

- **Listed addresses become site admins on their first sign-in.** A `user_profiles` row only
  exists after a successful login, so before this the only ways in were the one-shot first-run
  setup token or promotion by an existing admin. Inserting a placeholder row is not a
  workaround: provisioning matches on `auth_subject` alone, so the real login would insert a
  second row and collide on the UNIQUE email — turning that person's first sign-in into a 500.
- **Fails closed and never revokes.** Only an email the IdP actually asserted counts (the
  sub-derived `…@placeholder.invalid` fallback can never satisfy the list), and removing an
  address does not demote anyone — an env change is not an audited action. Demotion stays in
  the site-admin console, which records who did it.

### Fixed — View render links can use the view's slug

- **`GET /views/{ref}/render` now accepts the view's org-unique slug as well as its UUID**
  (`ViewService.get_view_by_ref`). A `row_link_template` authored as
  `/views/course_play/view?record_id={id}` — the form the LMS docs showed — previously died
  with a 422 because the path param was typed strictly as a UUID. An unknown slug is a 404;
  a malformed `record_id` still fails with 422, and the `me`/`latest` sentinels are
  unchanged. Admin CRUD endpoints remain UUID-only.

### Added — Live answer streaming for workflow-driven chat

- **An LLM step's tokens now reach the browser while the run is still executing.** A chat
  built on a workflow previously showed nothing until the run finished and its reply record
  was written. A run may now carry a caller-minted `stream_token`; the step publishes deltas
  to a Redis channel **namespaced by org** (`wf:stream:{org}:{token}`), and
  `GET /workflows/runs/live/{token}` relays it as SSE. A subscriber derives the channel from
  its own request context, so a token known to another org resolves to a channel it can never
  read.
- **Opt-in per node** (`"stream": true` in the node config). A chat answer workflow runs
  several small-LLM steps — condensing a follow-up into a search query, a not-found line, the
  answer — and streaming all of them painted an internal step's output into the chat: asking
  "tell me more about space" showed the condense step's restatement of the question as if it
  were the reply.
- **Structured actions stream only their spoken field.** `llm_respond`/`llm_decide` return
  strict JSON, so raw deltas would show `{"reply":"Hel` and leak the fields that are not
  speech (the out-of-character coach tip, the robot's internal reason). Tokens are assembled
  and one named field's value-so-far is re-read from the partial document
  (`api/services/llm_stream.py`); the raw content is still returned intact for parsing.
- The stream is strictly a **preview** — the run still writes its reply record, which remains
  the source of truth. No Redis, an older API, or a dropped connection degrades to the
  previous poll-and-wait behaviour.

### Changed — Self-hosted chat latency: prompt cache, not generation

- **The chat server now runs with `--cache-reuse` (`run-local-llm-stack.sh`, override with
  `CHAT_CACHE_REUSE`).** A chat turn's prompt is append-only, so without a cache the server
  re-evaluated the entire conversation every turn — at ~190 tok/s that put ~16s in front of
  the first generated token, while the retrieval step it blocked took 4ms. With reuse:
  `prompt eval time = 35.96 ms / 1 tokens` at `n_past = 1233` (1232 reused). Turn cost is now
  **flat as a conversation grows** — ~3–5s at both 0 and 10 messages of history, against 28s.
- **The chat element bounds the history it sends** (`MAX_HISTORY_TURNS`). With the cache in
  place this is a *context-window* budget, not a latency control — the prompt must still fit
  the server's per-slot window (`-c 16384 -np 2` = 8k per slot).
- **The saved reply is fetched the moment the run finishes** instead of waiting out the
  chat element's poll interval, which could leave a finished answer unclaimed for ~1.5s.
- Documented in [DEPLOYMENT.md](docs/DEPLOYMENT.md#prompt-cache-the-single-biggest-chat-latency-setting),
  [DEVELOPMENT.md](docs/DEVELOPMENT.md), and [ARCHITECTURE.md §9](docs/ARCHITECTURE.md).

### Added — Self-hosted inference: chat and embeddings on your own hardware

- **`OPENAI_BASE_URL` / `EMBEDDING_BASE_URL` / `EMBEDDING_DIMENSION`** — point KM2 at any
  OpenAI-compatible server (llama.cpp, vLLM, Ollama). Empty defaults preserve hosted-OpenAI
  behaviour exactly. Chat and embeddings are **separate** settings because one llama.cpp process
  cannot serve both: a chat server answers `/v1/embeddings` with
  `501 This server does not support embeddings`.
- **`base_url` is now passed explicitly at every client construction**
  (`api/services/openai_client.py`, `brain_api/openai_client.py`,
  `brain_sdk/embedding/openai_provider.py`, `ChunkSummarizer`, `TripletExtractor`). The OpenAI SDK
  falls back to the `OPENAI_BASE_URL` *environment variable* when the argument is omitted, so a
  variable intended to redirect chat silently captured embeddings and broke every document ingest.
  Regression test: `services/brain_api/tests/unit/test_embedding_endpoint.py`.
- **`OpenAIEmbeddingProvider` refuses to guess a dimension** for a self-hosted model. Guessing builds
  the vector store at the wrong width, which corrupts retrieval instead of raising.
- **`./run-local.sh`** — one command for a fully local stack, with `verify` reporting where every
  service currently sends its calls and flagging vector collections whose stored width no longer
  matches the active embedding model. **`./run-local-llm-stack.sh`** manages the two model servers.
  `run-stack.sh` gains one optional variable (`KM2_COMPOSE_OVERRIDE`); its default behaviour is
  unchanged and it remains the way back to hosted OpenAI.
- **Docs** — [ARCHITECTURE.md §9](docs/ARCHITECTURE.md), [DEPLOYMENT.md](docs/DEPLOYMENT.md)
  (Self-hosted models), [DEVELOPMENT.md](docs/DEVELOPMENT.md) (Running with local models),
  [KNOWLEDGE_ENGINE.md](docs/KNOWLEDGE_ENGINE.md).

> **Changing the embedding model is a migration, not a config flip.** Qdrant collections and the
> Neo4j `entity_embedding` index are created at a fixed width and are per-org; switching means
> dropping both and re-ingesting. The Neo4j index uses `CREATE VECTOR INDEX … IF NOT EXISTS`, so it
> is not re-dimensioned by a config change — drop it explicitly and confirm with `SHOW INDEXES`.
> Clerk and OpenAI vision OCR remain external.

### Added — Agent LLM layer: prompt caching, web grounding, batch generation

- **Anthropic prompt caching** (`services/agents/llm/caching.py`) — applied automatically inside the
  provider for Anthropic models: `cache_control` breakpoints on the stable tools+system prefix and the
  growing conversation, so repeat turns/runs read that prefix at 10% of input price. No-op below the
  model minimum (4,096 tokens for Haiku 4.5 / Opus 4.5+); cache read/write tokens surfaced in `Usage`.
- **`web_research` tool** — live-web research with citations via **Gemini + Google Search grounding** on
  the AI Studio **free 1,500/day** quota (`GEMINI_API_KEY`). A dedicated tool-less call (Gemini can't mix
  search with function tools) returning `{answer, sources}`; `EXECUTE` + `side_effecting=False` (read-only,
  runs free under high-touch), grant-gated to the research operators.
- **`batch_generate` / `check_batch` tools** — single-shot generation at the **50%-off async Batch tier**
  via the Anthropic Message Batches API (`anthropic` SDK; LiteLLM doesn't wrap it). Submits + bounded-polls,
  returning `{status:"done", text}` or `{status:"processing", batch_id}`; internal, grant-gated.
- **Config**: `AGENT_WEB_RESEARCH_MODEL` (default `gemini/gemini-2.5-flash`),
  `AGENT_BATCH_POLL_INTERVAL_SECONDS`, `AGENT_BATCH_MAX_WAIT_SECONDS`. Provisioner grants `web_research` +
  `batch_generate` to the research/content operators. Docs: [AGENT_ORG.md](docs/AGENT_ORG.md) updated.

### Added — Agent org: autonomous company, cost tiers & Claude Code CLI assistant

- **Autonomous-company provisioner** (`scripts/provision_company.py`): an idempotent, declarative
  blueprint that stands up a full traditional org (Executive, Marketing, Sales, Product, Engineering,
  Customer Support, Finance, HR, Operations, Legal, IT) of AI agents reporting to one human under
  high-touch governance. Full reference: [AGENT_ORG.md](docs/AGENT_ORG.md).
- **Native agent tools** — `list_records`/`get_record` (read) and `create_record`/`update_record`/
  `create_document` (internal writes, auto-ingested into RAG), reusing the first-party validation +
  inline-workflow + ingest paths.
- **Agent scheduler** — cron `agent_schedules` sweep (`run_due_schedules`) → internal
  `POST /api/internal/agents/run-schedules` + celery-beat `agents-run-schedules`; the existing
  `advance-runs` sweep drives the enqueued runs.
- **Centralized high-touch autonomy** — `orgs.agent_autonomy` (migration 033); the authority engine
  forces `ASK` on any side-effecting tool under high-touch while internal record/document writes run free.
- **Role-based model tiering** — Opus (apex Chief of Staff) / Sonnet (department heads + advisory
  analysts) / Haiku (operators) to cut fleet cost; the fleet runs on an Anthropic **API key**.
- **Claude Code CLI dev/ops assistant** — opt-in `run_claude_code` tool (`CLAUDE_CLI_TOOL_ENABLED`, off by
  default) that offloads dev/ops work to the local Claude Code CLI on the owner's subscription. Guardrails:
  allow-listed working dir (`CLAUDE_CLI_WORKING_DIR`, traversal refused), read-only default `--allowedTools`,
  kill-on-timeout, explicit binary path, and child-env `ANTHROPIC_API_KEY` stripping so the CLI uses the
  subscription. Console-only, granted to a single operator (`dev-ops-assistant`).
- **Docs** — new [AGENT_ORG.md](docs/AGENT_ORG.md); ARCHITECTURE.md §2.5 + README docs index updated.

### Added — Enterprise API (Phase 1: REST + API keys)

- **Org API keys**: `api_keys` table (migration 028, RLS + `FORCE ROW LEVEL SECURITY`) storing only the
  **SHA-256 hash** of a `km2_…` key — the plaintext is shown to the creating admin exactly once and never
  logged or returned on reads. Keys carry a scope set + optional expiry and are attributed to the creating
  admin. Managed under **Admin → API & Keys** (org-admin only): `GET/POST/DELETE /api/api-keys` +
  `GET /api/api-keys/scopes`.
- **Versioned public surface** `GET /api/v1/**` — a stable, API-key-authenticated contract that reuses the
  same services as the first-party UI: entities (read), records (CRUD + aggregate, with inline-workflow
  dispatch), reports (list/get/run/ad-hoc), workflows (list/get/run/runs/steps), search + RAG chat, and the
  knowledge base (folders/documents/chunks/summary). Present the key as `Authorization: Bearer km2_…` or
  `X-API-Key`.
- **Scopes**: `entities:read`, `records:read`, `records:write`, `reports:read`, `reports:run`,
  `workflows:read`, `workflows:run` (high-privilege — runs any workflow in the org), `search:read`,
  `knowledge:read`. `domain:*` / `*` wildcards supported. Org service keys act with **org-wide data
  visibility** (operations gated by scope; surfaced to admins at creation time).
- **Rate limiting**: per-key Redis fixed-window quota (`API_KEY_RATE_LIMIT_PER_MINUTE`, default 600) with
  `X-RateLimit-*` + `Retry-After` headers, plus a coarse pre-auth per-IP guard (`API_IP_RATE_LIMIT_PER_MINUTE`,
  default 1200) so an invalid-key flood can't hammer the auth lookup. Both fail open on a Redis outage.
- **Always-on docs**: Swagger UI at `/api/v1/docs` (+ `/api/v1/openapi.json`) covering only the public
  surface, gated by `API_DOCS_ENABLED`; the internal `/docs` stays debug-only.
- **Reuse refactor**: extracted shared helpers so `/api/v1` and the internal routers share one implementation
  — `services/entity_records_helpers.py`, `services/search_access.py`, `services/workflow/factory.py`
  (`build_dispatch_service`), and `services/workflow/manual_run.py` (`execute_workflow_run` +
  `resolve_published_version`); shared `SecretField` UI component for one-time secret reveal.
- New env: `API_KEY_RATE_LIMIT_PER_MINUTE`, `API_IP_RATE_LIMIT_PER_MINUTE`, `API_DOCS_ENABLED`.

### Added — Reporting engine & server-side record filtering

- **Aggregation engine**: `POST /api/entities/{slug}/aggregate` runs GROUP BY / metric queries over a custom
  entity — group by fields/relationships/base columns with optional date bucketing (`hour/day/week/month/
  quarter/year`), metrics `count/count_distinct/sum/avg/min/max`, `filters`, `having`, `order_by`, `limit`.
  Every field is whitelisted to a physical column and every op/bucket comes from a closed set, so no user
  string reaches SQL as an identifier; runs under the tenant's RLS session (`DynamicEntityRepository.
  build_aggregate` / `aggregate`).
- **Saved reports**: `reports` table (migration 026) + `GET/POST/PATCH/DELETE /api/reports`, `POST /api/reports/
  {id}/run` (with optional filter/limit overrides for dashboard drill-down) and `POST /api/reports/run`
  (ad-hoc preview). A report couples an aggregate query with a `Visualization` spec (bar/stacked/line/area/
  pie/donut/scatter/table/metric). Query + viz are validated at save. Admin-gated writes, member-gated run.
- **Server-side record filtering**: `GET /api/entities/{slug}/records` now accepts repeatable
  `filter=<field>:<op>[:<value>]` params — operators `eq/ne/gt/gte/lt/lte/in` (comma-separated), `contains`
  (text), `isnull`. Keyset pagination now works under **any** `order_by` (composite cursor), not just the
  default `created_at` sort.
- **Filterable indexes** (migration 025): a `(org_id, col DESC, id DESC)` btree per filterable scalar field
  (integer/bigint/numeric/date/timestamptz/uuid/picklist), created `CONCURRENTLY` so the backfill takes no
  table-wide write lock.
- **`report` view element**: embed a saved report on any dashboard view; renders its chart/KPI/table per the
  report's viz. Reports travel in the org **import/export** bundle (id-remapped).
- **Frontend**: a Reports page + live-preview report builder, a record-list filter bar, and a dependency-free
  SVG chart renderer (`ReportChart`) with a signed value axis for negative aggregates.

### Added — Record-state platform (workflow read/write, live status boards, inline triggers)

- **`get_record` / `update_record` workflow actions** — read a record's live fields
  into run variables (`by_id` / `latest` / `first`, optional filters) and write
  multiple fields of a targeted record. Values/filters render both `{"$ref": ...}`
  envelopes and `{{ }}` templates.
- **`record_list` view element** — a read-only, optionally-polling table of an
  entity's records (a live "status board"), with an optional per-row workflow button.
  Polling pauses on hidden tabs and backs off on error.
- **Records list `order_by` / `order_dir`** query params; view viewer honours
  `?record_id=` (entity-bound prefill + run-workflow-against-record).
- **`run_inline_on_change`** per-workflow flag — fire an entity-change workflow
  synchronously in the mutating request (no beat-sweep delay), bounded by a hard
  time budget and dedup'd against the later sweep. Settable via `PATCH /workflows`
  and MCP `km2_update_workflow`. Migrations **024** (column) and **027** (partial index).

### Added — Knowledge engine, custom entities, workflow automation, intake forms, and tenant hardening (Slices 1, 5–7)

Marks the completion of **5 major slices** adding enterprise automation and knowledge-extraction capabilities:

#### Knowledge Engine (Slice 1): Neo4j-backed fact store
- **Reified-claim architecture** (`packages/brain_sdk/facts/`): tenant-scoped fact extraction and query via Neo4j
  triplet store (design: [`docs/KNOWLEDGE_ENGINE.md`](docs/KNOWLEDGE_ENGINE.md)).
- Extractors: `pipeline.py` (doc → triplets), `predicates.py` (filtering), `resolution.py` (dedup+merge).
- Tenant labels on all nodes/rels so queries are org-isolated.

#### Custom Entities (Slice 5): Dynamic, schema-driven records
- **Entity definitions + DDL**: org admins define entities (name, fields, relationships) via
  `POST /api/entity-definitions`; the API runs physical Postgres DDL to create `ce_<slug>` tables
  matching the schema on the fly. Catalog: `entity_definitions`, `entity_fields`, `entity_relationships`.
- **Entity records CRUD**: `GET/POST /api/entities/{slug}/records` with **keyset (cursor) pagination** for scalability.
  Cursor is an opaque, URL-safe token encoding `(created_at, id)` position; no OFFSET. Search via `?q=text`.
- **Identifier safety**: `services/identifiers.py` validates slugs for SQL injection & Postgres reserved words.
- **RLS enforcement**: record access scoped by org via RLS + explicit `org_id` filtering; any org member can CRUD.
- **Schema DDL service**: `services/schema_manager.py` safely runs CREATE TABLE with type coercion, FK validation.

#### Workflow Automation (Slices 5–6): Visual workflow engine with polling-based dispatch
- **Workflow authoring**: `POST /api/workflows/{id}` create, `/versions` save drafts, `/versions/{vid}/publish` go live.
  Versions are immutable once published (DB trigger). Workflows are tied to an entity definition.
- **Triggers**: `on_record_change` (create/update/delete events from entity operations); `on_form_submission` (intake-form
  link completed). Conditions evaluated against record snapshots.
- **Actions**: `update_record_field`, `create_record`, `send_email` (HTML template, recipient validated),
  `send_webhook` (allowlisted hosts), `send_form` (mint intake-form link).
- **Execution model**: 
  - **Outbox**: entity record changes written to `workflow_outbox` in the same transaction (at-least-once semantics).
  - **Dispatch**: Celery beat sweeps `workflow_outbox` for pending events (`/api/internal/workflows/dispatch-batch`);
    dispatcher claims with `FOR UPDATE SKIP LOCKED` (exactly-once per event); per-event RLS role downgrade so actions
    write as `app_user` scoped to the event's org.
  - **Timers**: `POST /api/internal/workflows/run-timers` resumes delayed runs and fires due scheduled workflows.
- **Manual run**: `POST /api/workflows/{id}/run` executes the published version against provided inputs, gated by
  `run_permission` (org_admin only by default; widened to any_member or roles/groups).
  - Security: **record ownership validated**; **side-effecting actions rejected on free-form data** (email/webhook
    require a real record).
- **Partitioned tables**: `workflow_runs` + `workflow_run_steps` are RANGE-partitioned by `created_at` with
  month boundaries; `workflow_ensure_partitions(months_ahead)` pre-creates upcoming partitions (idempotent PL/pgSQL fn).
  Default partition catches any off-schedule inserts.
- **Monitoring**: `GET /api/workflows/{id}/runs` + `GET /workflows/runs/{run_id}/steps` list executions and steps.

#### Intake Forms (Slice 6): Public, token-linked forms
- **Form definition**: `POST /api/forms` create, `PATCH` update, `DELETE` remove. Tied to an entity. Config (JSON) defines
  field mappings and behavior.
- **Link generation**: `POST /api/forms/{id}/links` with optional recipient email + expiry. Returns an opaque **SHA-256-hashed
  token** + a public URL (Mailpit for dev, real SMTP in production).
- **Public submission**: `GET /api/public/forms/{token}` render (resolves org from token on privileged session before any RLS),
  `POST /api/public/forms/{token}` submit (single-use, checks expiry + status). On success, **triggers a workflow** (if
  `on_form_submission` rule exists) or updates the target entity record directly.
- **Email delivery**: SMTP configurable; template HTML-escaped for safety.
- **Token security**: hashed for lookup (public path resolves org from hash, then RLS-scoped); single-use (status transitions
  `pending → submitted` or `expired`/`revoked`).

#### In-API Tool-Calling Agent (Slice 7 enhancement)
- `POST /api/agent/chat/stream` — org-admin-gated SSE endpoint running OpenAI function calling in-process.
- Tools: `create_entity`, `update_entity_field`, etc. (mutates entity definitions).
- Org's per-stored OpenAI key decrypted on each request; falls back to central key if not set.
- Short-lived sessions per tool call (no connection pool saturation); tool commits are atomic.

#### Tenant Isolation Hardening
- **RLS + explicit org_id filtering** (defense in depth): repositories filter every query by `org_id` AND RLS policies
  on the tenant role (`app_user`). Privileged (BYPASSRLS) sessions used only for cross-org operations (site-admin,
  setup token, token hash → org resolution).
- **Per-org OpenAI key encryption at rest** (migration 016): `Org.openai_api_key` stored encrypted with Fernet
  (symmetric, `ORG_ENCRYPTION_KEY` config); decrypted only for worker consumption via internal endpoint.
- **Workflow dispatcher exactly-once**: claim via `FOR UPDATE SKIP LOCKED` on resume; pg_advisory_lock on scheduled workflows.

#### Per-Document Permissions (Slice 7 prerequisite)
- **Columns added** (migration 015): `documents.view_permission_masks`, `documents.contributor_permission_masks`,
  `documents.viewer_permissions_config`, `documents.contributor_permissions_config`.
- **Precedence**: per-document config + masks override folder config if set; NULL = inherit from folder (existing behavior).
- Feed access-key resolution in `brain-api` so retrieval filters by document permissions.

#### New Migrations (011–016)
- **011**: `forms` + `form_links` tables (intake-form catalog + token history).
- **012**: `workflows.run_permission` JSONB column (mode + roles/groups allowlist).
- **013**: `workflow_outbox.source` column (trigger source: `record_change` or `form_submission`).
- **014**: `workflow_runs.delay_until` + resumption logic (scheduled/delayed runs).
- **015**: Per-document permission columns (precedence over folder).
- **016**: Encrypt existing `orgs.openai_api_key` rows at rest; add `ORG_ENCRYPTION_KEY` env var.

#### Security: OpenAI Key Encryption + HTTPS Validation
- Per-org OpenAI keys are encrypted at rest (Fernet symmetric); decrypted only when needed (worker consumption).
- Workflow webhooks: allowlist validation (SSRF guard); recipient email + form link expiry validated.
- Internal API key comparison: constant-time (`hmac.compare_digest`).

### Added — File upload + OCR ingestion, folder browsing, document feedback (v1 parity)

Closes a set of gaps between Knowledge Manager v1 and v2 where the ingest,
authoring, and organize surfaces had regressed to text-paste only.

- **Binary file upload + OCR/text extraction.** New `POST /api/documents/upload`
  (multipart) streams the original to MinIO/S3-compatible object storage
  (`Document.document_url` = object key; originals retained), then dispatches a
  new Celery `task_extract_and_ingest`. The worker extracts text via **Tesseract**
  (free) or **OpenAI gpt-4.1-mini vision** (paid), selectable per upload, then
  feeds the existing text ingest pipeline. Per-org OpenAI key (`Org.openai_api_key`)
  resolved via a new internal endpoint with fallback to the central key; the key
  never rides the Celery broker. Accepts PDF/PNG/JPG/TIFF/BMP/GIF/WEBP/TXT/MD with
  a size cap and extension allowlist. `delete_document` now also purges the stored
  original. New `minio` service in `docker-compose.infra.yml`.
- **Folder browsing.** New `folders/[id]` page lists a folder's documents;
  folder-tree names are now clickable. `GET /api/documents` accepts `?folder_id=`
  to scope to one folder (Python + Go handlers).
- **Chat context scoping.** The chat window can now be scoped to a folder; the
  `folder_ids` filter (previously accepted but ignored) is translated to
  `folder:<id>` tags and applied as an OR filter in the vector store
  (new `any_tags` / `MatchAny` support), on both the `/search/chat` and
  `/chat/sessions/{id}/ask` paths.

### Fixed — document visibility, status, and feedback

- **Unfiled documents were invisible to everyone (incl. admins).** A document
  created without a folder (`folder_id IS NULL`) never matched the `folder_id IN
  (...)` list filter, so pasted docs silently vanished. `list_documents` now
  surfaces unfiled docs to org admins (`include_unfiled`); the create modal also
  gained a folder picker so docs get filed. (Python aligned with the existing Go
  `isAdmin` behavior.)
- **Status badge never showed success/failure.** The worker writes
  `SUCCESS`/`FAILED` but the UI checked `COMPLETE`/`ERROR` and the model enum was
  dead code. `ProcessingStatus` reconciled to `PENDING/PROCESSING/SUCCESS/FAILED`
  and wired into the callback validator + UI badges; documents list now
  auto-refreshes while any doc is processing.
- **Create gave no feedback.** Added `sonner` toasts on success/error; a broker
  outage during enqueue no longer 500s an already-committed document.

### Security

- Internal API key comparison is now constant-time (`hmac.compare_digest`).

### Added — First-run setup wizard + global Site Admin console (Slice 7)

Replaces the Django-admin-era global administration workflow that was lost in
the platform rewrite:

- **First-run setup wizard.** On boot with no active site admin, the API
  generates a one-time setup token (SHA-256 hash in Redis, 24h TTL, single
  use, never overwritten while unclaimed) and prints it to its logs. A signed-in Clerk user
  claims global admin at `/setup` by pasting the token, then creates the
  first organization. Endpoints: `GET /api/setup/status` (public),
  `POST /api/setup/claim` (authenticated). Orgless users are auto-redirected
  into the funnel.
- **Site Admin console** at `/site-admin` (site admins only): Organizations
  CRUD (type-to-confirm delete), Users (search, promote/demote site admins,
  deactivate/reactivate), Memberships (org-centric add/remove/org-admin
  toggle across any org), and System status (PostgreSQL, Redis, Brain API,
  worker queue depth, API version) via `GET /api/admin/system`.
- **User deactivation.** New `user_profiles.is_active` column (migration
  004); deactivated accounts are rejected at auth time (403) on both the
  Clerk and E2E auth paths. Guards: self-demotion/self-deactivation → 400,
  removing the last active site admin → 409.
- **API.** New `/api/admin` router (`GET /users`, `PATCH /users/{id}`,
  `GET /users/{id}/memberships`, `GET /system`),
  `DELETE /api/memberships/{id}`, `BrainAPIClient.healthz()`.
- **UI.** Axios client now lets a per-request `X-Org-ID` header win over the
  ambient org from localStorage (required for cross-org administration).
- **Themes.** Selectable Light / Dark / **Red Arch** themes (palette + arch
  logo from the original v1 Knowledge Manager; see `ui/LOGO-LICENSE.md`).
  Theme picker in the header, persisted in localStorage, applied pre-paint
  (no flash), first visit follows the OS preference. Previously the UI was
  locked to the OS `prefers-color-scheme`.

### Fixed

- Org-switcher dropdown was clipped under the sidebar (right-anchored popover
  on a left-edge trigger inside an `overflow-hidden` column) — now anchored
  left and fully visible.
- Fresh sessions fired org-scoped requests without `X-Org-ID` (400s on
  Documents/Folders/Chat until an org was manually picked): the resolved
  initial org is now persisted to localStorage, which is what the API client
  reads.
- Clerk users whose session token carries no username/email claims (no JWT
  template configured) are now provisioned with sub-derived fallbacks instead
  of colliding on the empty-string unique constraint (500s for every user
  after the first).

### Security

- **RED-3 — RLS fail-closed hardening.** Tenant-isolation RLS policies now
  normalise the tenant GUC with `nullif(current_setting('app.current_tenant_id',
  true), '')` before the `::uuid` cast. On a pooled connection a set-then-reverted
  GUC reads back as the empty string `''`; the previous bare `''::uuid` cast raised
  `invalid input syntax for type uuid` on the next RLS query (fail-closed but a 500
  instead of an empty result). The empty string now normalises to NULL, so an
  unset/empty tenant deterministically returns zero rows and blocks all writes —
  fail-closed and error-free. Applied to both the Python (`api`, Alembic migration
  `002_harden_rls_nullif`) and Go (`api-go`, migration `003_harden_rls_nullif`)
  schemas across all 44 `tenant_isolation_*` policies. Added integration regression
  tests for the empty-string GUC and for privileged (BYPASSRLS) cross-tenant access.

### Changed — Authentication migrated from Keycloak to Clerk

End-user authentication moved from self-hosted **Keycloak** (OIDC) to **Clerk**
(cloud identity provider). The migration ran as a dual-verify coexistence window
(backends accepted a Keycloak *or* Clerk token, routed by the token `iss`) during
a soak period; **Slice 6 completes the cutover by removing Keycloak entirely**.
Clerk is now the sole identity provider.

- **RBAC/`access_mask` and multi-tenant RLS are unchanged** — identity is
  orthogonal to authorization; only the token verifier and IdP changed.
- **Service-to-service auth is unchanged** (`BRAIN_API_KEY` / `X-API-Key`,
  `INTERNAL_API_KEY` / `X-Internal-API-Key`).

#### Removed (Slice 6)

- `keycloak-js` dependency from the UI (`ui/package.json`).
- The Keycloak JWT verify path from the Go (`services/api-go`) and Python
  (`services/api`) backends, and the dual-verify (issuer-routing) branch — the
  backends now verify Clerk session tokens only.
- The `KEYCLOAK_URL` environment variable from `docker/docker-compose.go.yml`.
- **Environment variables removed** (delete these from any `.env`):
  `KEYCLOAK_URL`, `KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID`, and the UI's
  `NEXT_PUBLIC_KEYCLOAK_URL` / `NEXT_PUBLIC_KEYCLOAK_REALM` /
  `NEXT_PUBLIC_KEYCLOAK_CLIENT_ID`.

#### Clerk configuration (required)

- Backend: `CLERK_JWT_ISSUER` (Clerk Frontend API URL — the token `iss`),
  `CLERK_ALLOWED_AZP` (comma-separated allowlist of UI origins; **mandatory** —
  Clerk tokens carry no `aud`, so `azp` is the security-critical origin check),
  `CLERK_SECRET_KEY`.
- UI: `NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY`, `NEXT_PUBLIC_CLERK_SIGN_IN_URL=/login`,
  `NEXT_PUBLIC_CLERK_SIGN_UP_URL=/sign-up`, and a Clerk JWT template
  (`NEXT_PUBLIC_CLERK_JWT_TEMPLATE=redarch-km`) emitting `email`,
  `email_verified`, and `username`.

#### Rollback note

Rollback during the soak window was a config flip (point the UI back at Keycloak;
backends still verified the Keycloak `iss`). **After Slice 6, rollback requires
restoring the Keycloak verify path, `keycloak-js`, the `KEYCLOAK_*` env, and the
Keycloak service** — this cutover was performed only after the soak was clean and
the human authorized it.

> Note: the `user_profiles.keycloak_sub` **column** is intentionally retained in
> the Python stack under its original name (it now stores the Clerk subject); the
> rename to `auth_subject` is a separate, deferred database migration.

## [2.0.0] — 2026-06-14

First production release of the rebuilt Knowledge Management Platform. The rebuild
was delivered across eight phases. Each phase below lists its scope and the key
commits that delivered it.

### Phase 1 — Monorepo Scaffold & Foundations

- `uv`-managed Python monorepo with shared packages (`access_mask`, `brain_sdk`,
  `shared_config`) and three services (`api`, `brain_api`, `worker`).
- FastAPI application skeletons, SQLAlchemy async engine, Alembic migrations.
- Observability baseline: OpenTelemetry tracing, Prometheus metrics, structured
  JSON logging.
- Key commits: `7bf9b3f` (initial monorepo scaffold),
  `1be7575` (observability: OTel tracing, Prometheus metrics, JSON logging).

### Phase 2 — Core CRUD & Authentication

- JWT/OIDC authentication via Keycloak with mock-auth fallback for local dev.
- CRUD for Users, Orgs, Documents, Folders, and Tags.
- PostgreSQL Row-Level Security (RLS) for multi-tenant isolation
  (`app.current_tenant_id`).

### Phase 3 — Folder Hierarchy

- Folder tree with parent/child relationships and drag-and-drop reparenting.
- Cycle prevention and depth validation on folder moves.
- Key commit: `a42831e` (folders: hierarchy with drag-and-drop reparenting).

### Phase 4 — Brain API & Ingestion

- Brain API service for vector search, RAG, and graph context.
- `brain_sdk`: chunking, embedding, vector store (Qdrant) and graph store (Neo4j).
- Document ingestion pipeline with hierarchical summaries and triplet extraction.
- Key commit: `d036ab5` (ingest: gpt-5-mini, hierarchical summaries, parallel
  triplets).

### Phase 5 — Chat & RAG Pipeline

- Chat session CRUD with history persisted in `chat_data` JSONB.
- RAG endpoints (`/api/v1/ask`, `/api/v1/ask/stream`) with SSE streaming.
- API search proxy (`/api/search/chat`, `/api/search/chat/stream`) to Brain API.
- Citation generation and permission-scoped retrieval (32-bit `access_mask`).
- Implemented in Python using ideal native modules (FastAPI, SQLAlchemy, Pydantic,
  async `StreamingResponse`).

### Phase 6 — Admin & Membership Management

- Admin surfaces for tags, document attributes, and member/membership management.
- Org-deletion cascade propagated to Brain API resources.
- Key commits: `a173f48` (admin: tags, document attributes, memberships),
  `1dda4b4` (org-deletion cascade to brain-api + admin inline edit).

### Phase 7 — End-to-End & Security Testing

- Brain API integration tests, load tests, and seeded Playwright E2E journeys.
- RLS isolation tests, JWT/injection/RLS-bypass security validation.
- Multi-pass audit hardening (cascades, LIKE escaping, stream cancellation,
  input validation, pagination, async wrappers).
- 80%+ coverage target with CI enforcement.
- Key commits: `193aa0f` (testing: brain-api integration, load tests, E2E),
  `a88c1ba`, `65fa344`, `d14d98b`, `b406a21` (audit passes).

### Phase 8 — Deployment & Documentation

- Documentation suite: `ARCHITECTURE.md`, `DATABASE.md`, `RBAC.md`, `API.md`,
  `DEPLOYMENT.md`, `DEVELOPMENT.md`.
- Release files: `LICENSE` (Apache 2.0), `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`,
  `CHANGELOG.md`.
- Bootstrap fixes: observability wiring, Qdrant/UI healthchecks, membership
  relationship loading.
- Code cleanup via `ruff check --fix` and `ruff format`.
- Key commits: `66281a5` (bootstrap: observability wiring, healthchecks),
  `dd93366` (memberships: load relationships before assigning).

[2.0.0]: https://github.com/redarchlabs/red-arch-km-2/releases/tag/v2.0.0
