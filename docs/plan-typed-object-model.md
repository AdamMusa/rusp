# Plan: a typed object model (records and views at C speed)

Status: **Phase 0 done (2026-12-23); the plan below is revised by it.**
Read "Phase 0 results" first: the original estimates further down were
wrong, and they are kept only for reference.

## Phase 0 results (measured)

The test: the experiment app was rebuilt on the current framework, and its
generated `attributes.rb` was hand-typed the way Phase 1 would generate it.
The app's page output stayed byte-identical. An independent review agent
checked the design against fresh Spinel output.

**1. Typed column slots work, but gain almost nothing on their own.** Spinel
gave `sp_int` / `sp_String *` fields (with a nil bitmap). The interleaved A/B
on one worker:

| Route | Before | Typed slots |
|---|--:|--:|
| `/x/noinc` | 24.1 µs | 23.9 µs (−1%) |
| `/x/msgs` | 40.3 µs | 40.3 µs (0%) |
| `/rooms/1` | 70.7 µs | 69.3 µs (−2%) |

Boxing an integer allocates nothing, and the typed readers make the same FFI
calls, so boxing was never the cost.

**2. Per-model relation subclasses do not work in Spinel.** The review agent
tested them (`scratchpad/review/exp/t2.rb`, `t3.rb`). A narrower return type
on an overridden `to_a`/`limit` is dropped: "overridden in a related class".
What does work, and was tested on the real page view, is having the generator
narrow the loop variable. It wraps the loop body in `if m.is_a?(Message)`,
with the generic body as the `else`. Every `m.*` call then becomes a direct
`sp_Message_*` call. It needs no annotations, and the fallback is always
correct.

**3. Where the time goes.** This is a profile of the page with typed slots
(1 worker, 65 µs/req; C on the same machine today: **28.3 µs**, Facet
baseline 67.4 µs):

| Cost | Share | ≈ µs | Does C pay it? |
|---|--:|--:|---|
| SQLite (`sqlite3_step`) | 22% | 14 | yes, the same |
| Record fill: one String per TEXT cell, record allocation, JoinSeg | ~25% | 16 | no: C streams `column_text` into the page |
| HTML escaping (`facet_html_append`, already NEON) | 10% | 6 | yes, similar |
| Socket send | 7% | 5 | yes |
| GC collections (triggered by the allocations above) | 5% | 3.4 | no |
| Building the relation (`order`, `where`, `includes`, `join_includes`) | ~5% | 3.4 | no |
| `m.user` (`singular_reader`: name compare, Hash lookup, boxed compare) | 4.4% | 2.9 | no |
| `Room.find` | 4% | 2.7 | partly |
| SQLite WAL read lock (`fcntl`) per query | 3% | 2 | yes, once |
| Dynamic dispatch in the view (`sp_pd_*`) | ~3.5% | 2.3 | no |

**The gap is allocation, not typing.** One String per text cell (6 per
message plus its user, 240 per page) and a ~300-byte record per row cost
~16 µs, plus GC. Typing and dispatch together are ~5 µs. So Phases 1–3 as
written below (typed slots, typed views, typed associations) would recover
about 6 µs of the 39 µs gap. That is not the large win the original plan
claimed.

## Revised plan

Every step keeps Active Record semantics, needs green suites and parity on
SQLite/PostgreSQL/MySQL, and needs an A/B result.

| Step | Change | Expected | Size |
|---|---|--:|---|
| A | **Record diet:** move change-tracking state (`original`, `previous_changes`, `extra`, `snap_*`) into the lazily made `RecordMore`; make `@persisted`/`@destroyed` plain booleans | −2 to −4 µs | S |
| B | **Fast `belongs_to` reader:** the generated reader passes the fk slot index and compares ints | −2 µs | S |
| C | **Relation SQL cache:** cache the built SQL, keyed by the relation's shape at each call site | −2 to −3 µs | M |
| D | **Typed slots** (Phase 1 below) with `spinel --warn-widen` as a CI gate, after the cast rules are decided ("Risks") | −1 µs; enables E | M |
| E | **Narrowed view loops** (`is_a?`) and typed output writers | −2 µs | M |

Steps A–E reach an estimated **~52–56 µs, about 1.9× C**, with full Active
Record semantics.

**Getting near C needs one more decision.** The remaining ~16 µs is building
records and Strings that a display-only loop never needs. C writes each cell
straight from SQLite into the page. Facet could do the same, keeping the Rails
DSL, by having the generator compile `@messages.each` in a view into a
streamed loop when it can prove all of the following:

- the collection comes from a relation assigned in the action;
- the view only reads columns and `belongs_to` columns;
- the model has no `after_find`/`after_initialize`;
- nothing else uses the records.

That is the original Phase 5, and it changes when the query runs: at render
time, as Rails' lazy relations allow, not at `to_a`. Estimated page cost:
**~32–38 µs (1.1–1.3× C)**.

---

*Original plan (estimates superseded by the results above):*

## Goal

Make database pages run close to hand-written C without changing the Rails
DSL. Today the SQLite page costs **81.5 µs** of CPU per request on one core;
the C version costs **35 µs**. This plan targets **45–55 µs** (1.3–1.6× C).
It also targets the same relative gain on CRUD index/show and on
PostgreSQL/MySQL.

The plan does not promise "within a few percent of C". The last part of the
gap is records existing at all, which Active Record semantics require (see
"What stays slower").

## Where the time goes (measured, single worker)

| Route (experiment app) | µs/req | Increment | What the increment is |
|---|--:|--:|---|
| `/x/room` (HTTP + `Room.find`) | 8.7 | — | base |
| `/x/sql` (C's query through Facet's statement) | 26.6 | +17.9 | reading 40 rows × 6 cells (SQLite itself: ~9) |
| `/x/noinc` (40 `Message` records) | 34.7 | +8.1 | records |
| `/x/msgs` (+ `includes(:user)`) | 55.4 | +20.7 | users query, preload, association cache (SQLite itself: ~5) |
| full page (render) | 81.4 | +26.0 | the view (C: ~7) |

SQLite is not the gap. The C micro-benchmarks show that Facet's vendored
SQLite runs the same queries in the same time.

## Why: what the compiled C shows

These are read from `spinel -S` output of the page app.

1. **Every column slot is boxed.** `struct sp_Message` holds `sp_RbVal
   iv_facet_v0 … v5`. This is because `slot_set(s, v)` and `facet_fill_cols`
   assign untyped values. Every cell goes through `Statement#value`'s type
   switch, is boxed, and is unboxed again by every reader.
2. **Every view ivar is shared and boxed.** All templates compile to methods
   on the single `Facet::Controller` class (`sp_Controller___v_rooms_show`).
   So `@messages` is one `sp_RbVal` slot used by every controller in the app.
3. **The view loop is fully dynamic.** `@messages.each do |m|` allocates a
   Proc and a capture cell, then walks a polymorphic iterator.
4. **Every attribute read is a dispatch.** `m.id` is a switch over class ids
   (`sp_pd_…`). It returns a boxed value, and `Facet.out_into` then type-tests
   that value again.
5. **`m.user` looks the association up by name.** It calls
   `facet_singular_at(1, "user")`, which compares strings in a generic cache.

What Spinel can already do: a 30-line spike gave it typed fields
(`Integer?` → `sp_oint`, `String?` → `sp_String *`) and an `Array[Rec]`. It
compiled `list.each { |m| … }` to a plain C `for` loop with direct calls: no
Proc, no boxing, no dispatch. **The compiler is fine. Facet's generated code
hides the types from it.** The plan is to stop hiding them.

## Principles

- **The DSL does not change.** `has_many`, `belongs_to`, `includes`,
  `m.user.name` and ERB all stay as they are. The generator (`facet build`)
  emits the typed code from facts it already has: migrations give column
  types and nullability, and model files give associations.
- **The generic path stays as the fallback.** Anything the generator cannot
  type keeps working exactly as today. Examples: `select("count(*) AS n")`,
  columns not in migrations, a view ivar it cannot infer. Being slower is
  allowed in that case; being wrong never is.
- **No runtime metaprogramming.** Everything is decided at build time.
- **Every phase ships on its own.** Each phase needs a green full suite,
  parity on SQLite/PostgreSQL/MySQL, the fuzzer, and an interleaved A/B with
  no benchmark worse by more than 1%. If a phase does not pay, it is
  reverted, not kept.

## Phases

### Phase 0: spikes (small)

These answer the questions the design depends on before any framework change:

- Can a typed `Integer?` / `String?` ivar sit next to the generic
  `read_slot` / `slot_set`, with conversion only at that boundary, without
  Spinel widening the ivar back to a box?
- Does a per-model relation subclass (`Message::Relation`) keep its type
  through `includes(...).order(...).limit(...)`, so that `to_a` is
  `Array[Message]`?
- Does a template compiled as a method of `RoomsController`, instead of
  `Controller`, get its own typed ivar slots?
- How much do these add to build time? Dev-mode reload speed must not
  regress noticeably.

### Phase 1: typed column slots (medium) — expected −6 to −9 µs

- The generator types each `@facet_vN` from the migration schema:
  - `integer`/`bigint`/`references` → `Integer` (`Integer?` if nullable);
  - `string`/`text`/`datetime`/`date` → `String?`;
  - `float`/`decimal` → `Float?`;
  - `boolean` → `bool` slot.
- `facet_fill_cols` reads with typed readers that already exist
  (`st.int_or_nil(i)`, `st.text_or_nil(i)`), so there is no type switch and
  no boxing.
- Getters return the typed slot. `id` returns `Integer`.
- `slot_set` / `write_slot` cast at the boundary, so `m.user_id = "5"` stores
  `5`. This is Rails' own type casting, so behaviour gets closer to Rails.
  The raw value stays available for `*_before_type_cast`.
- SQLite's dynamic typing (TEXT in an INTEGER column) is handled the same way
  as today: the reader converts, and `load_full` already falls back to the
  generic path when a table does not match its migrations.
- PostgreSQL and MySQL use the same `Statement` API in remote mode, so they
  benefit too.

### Phase 2: typed views (large) — expected −10 to −14 µs

- Each controller's templates compile into **that controller's class**. So
  `@messages` in `RoomsController` is its own slot, not one shared by the
  whole app.
- **Typed query results.** The generator emits a relation subclass for each
  model (`Message::Relation`, as Rails does with `Message::ActiveRecord_Relation`)
  and typed class finders (`Room.find` → `Room`). Then
  `@room.latest_messages.to_a` is `Array[Message]`, and the view's
  `.each` compiles to a `for` loop with direct field reads.
- **Typed output.** When the type of `<%= … %>` is known, the generator emits
  the direct writer: `Escape.int_into` for `Integer`, and `Escape.html_into`
  plus a nil test for `String?`. It falls back to `out_into` otherwise.
- **Visibility.** `facet build --types` lists every `<%= %>` and ivar that
  stayed untyped, with the reason. A developer can fix one either with a plain
  RBS line in the controller (`# @rbs @messages: Array[Message]`) or by
  rewriting the expression. That is standard Ruby, not a new DSL.

### Phase 3: associations as typed fields (medium) — expected −8 to −12 µs

- Each `belongs_to` / `has_one` gets a generated `@facet_a_user: User?` field
  and a loaded bit. `m.user` becomes a field read with no name comparison.
- The JOIN path (`JoinSeg`) and `Record.preload` fill those fields through a
  generated `facet_set_assoc(i, rec)` with a `case` on the association index,
  instead of the generic `set_assoc_cache` by name.
- The generic name-keyed cache stays for polymorphic and scoped associations.

### Phase 4: allocation diet (small) — expected −2 to −4 µs

- **TEXT cells:** allocate once at the right size from `sqlite3_column_bytes`
  (no `strlen`, no second copy), directly in Spinel's heap (an `SP_RUNTIME_H`
  fragment).
- **Result arrays:** size them up front from `LIMIT` when one is known.
- **Remote mode:** typed cells for PostgreSQL/MySQL, so no String is made
  for integer columns.

### Phase 5 (only if still needed): streamed read-only loops

If a page is still above 1.5× C after phases 1–4, add an opt-in, read-only
form that writes cells straight from the statement into the output buffer,
with no records. It would be used where a view only displays rows. This is
not planned unless the measurements call for it.

## Expected result

| | Now | After 1–4 (estimate) | C |
|---|--:|--:|--:|
| SQLite page, µs CPU/req, 1 core | 81.5 | 45–55 | 35 |
| Page req/s, multi-worker | baseline | +45–75% | — |
| CRUD index / show | 81.7 / 39.3 | −25–35% / −15–20% | — |

These are estimates, based on removing the measured increments that the C
version does not pay for. Each phase's A/B result replaces its estimate in
`docs/performance-data.md`.

## What stays slower than C, and why

- **Records exist.** Active Record semantics need an object per row with
  dirty tracking, callbacks and an identity, and the C version has none.
  That costs one allocation per row plus one per TEXT cell.
- **GC.** Write barriers and frame roots on every store.
- **HTTP base.** The 8.7 µs base request is a separate item (the HTTP plan),
  not part of this one.

## Risks

- **Spinel inference limits.** Chained relation methods may lose the subclass
  type. Mitigation: phase 0 spikes. The fallback is generated typed overrides
  on each relation subclass.
- **Generated code size and build time.** This adds per-model relation
  classes, typed setters and per-controller views. Budget: build time grows
  by at most 10%, and dev-mode reload stays under its current time.
- **Behaviour changes from type casting on assignment.** This brings Facet
  closer to Rails, but it is still a change. It needs parity tests for every
  column type, with strings, nil, blanks and out-of-range values.
- **STI and subclasses.** `Array[Message]` can hold subclasses. Spinel
  dispatch stays correct (a switch over the subclass ids), only less direct.
  STI models keep the generic path in phase 2 at first.

## Order and size

Phase 0 (small) → 1 (medium) → 3 (medium) → 2 (large) → 4 (small).

Phase 3 goes before phase 2 because it is independent of the view compiler,
and the JOIN path already isolates where its fill code goes. Each phase is
its own commit (or a few), measured, and kept only if it pays.
