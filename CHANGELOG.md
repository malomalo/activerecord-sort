# Changelog

## [Unreleased]

### Breaking changes

- **A sort's joins are private to the sort.** The tables a relation sort
  joins are now always aliased `sort_<table>` (`sort_<table>_2`, ... if the
  query already uses the name), where before they kept the table's own name
  unless the caller had joined the same table:
  `Property.sort(tags: :name)` is `... LEFT OUTER JOIN properties_tags
  sort_properties_tags ON sort_properties_tags.property_id = properties.id
  LEFT OUTER JOIN tags sort_tags ON sort_tags.id =
  sort_properties_tags.tag_id GROUP BY properties.id ORDER BY
  MIN(sort_tags.name) ASC`. A sort only orders: a condition, `order`,
  `select`, `group` or `having` that refers to the sorted association's
  table now has to come from a join of the caller's (`joins`, `left_joins`,
  or activerecord-filter's `filter`). Without one,
  `Property.sort(tags: :name).where.not(tags: {id: nil})` raises
  `ActiveRecord::StatementInvalid` (`missing FROM-clause entry for table
  "tags"`) the same way for `to_a`, `count` and grouped calculations, where
  before it loaded through the sort's join. This is what lets `count` and
  grouped calculations drop the sort's joins (below) without changing which
  records they see.

  **Migrating:** if you filter, order, select or group on a sorted
  association's table, join it yourself:
  `Property.left_joins(:tags).sort(tags: :name).where.not(tags: {id: nil})`.
  Your join decides which records are returned, and the sort's own join
  still ranks each by all of its associated rows. An unqualified column only
  the sort's table has (`where('tag_id IS NOT NULL')`) isn't caught by the
  alias: loading resolves it against the sort's join, while `count` raises.
  Qualify it with a table you join. An `includes` whose table you reference
  (`includes(:addresses).references(:addresses)`, or
  `includes(:addresses).where(addresses: ...)`) alongside a sort by the same
  association used to be preloaded, the sort's join standing in for the
  reference; it's now eager loaded, which a collection sort's `GROUP BY`
  rejects as it does `eager_load`. The sort itself no longer adds its
  association's table to `references_values`, so a plain `includes` is
  still preloaded.
- A calculation the caller groups (`group(...)` with
  `count`, `count(:column)`, `sum`, `average`, `minimum` or `maximum`, and
  their `async_` forms) on a relation sorted by a collection is now computed
  without the sort, as Rails computes it on the relation without the sort.
  It used to be grouped by the sort's primary key as well as the caller's
  columns, per joined row: `Property.sort(tags: :name).group(:name).count`
  was `SELECT COUNT(*) AS count_all, properties.id AS properties_id,
  properties.name AS properties_name FROM properties LEFT OUTER JOIN
  properties_tags ... LEFT OUTER JOIN tags ... GROUP BY properties.id,
  properties.name ORDER BY MIN(tags.name) ASC`, keyed by `[id, name]` and
  counting each record once per tag, and is now `SELECT COUNT(*) AS
  count_all, properties.name AS properties_name FROM properties GROUP BY
  properties.name`, keyed by `name`, the same as
  `Property.group(:name).count`. The caller's joins, conditions, `having`,
  `order` and `limit` are kept. A caller's order the caller's group doesn't
  cover (`reorder(:id)` with `group(:name)`) now raises, as it does on the
  relation without the sort.
  A caller's group by the primary key counts as the caller's group too:
  `Property.group(:id).sort(tags: :name).count` is now
  `Property.group(:id).count`, a Hash, not the record count.

### Added

- Sorting through more than one association (#15). A key under an
  association that names an association of that association's model,
  rather than a column, sorts through it, to any depth, and columns and
  associations can sit side by side at any level:
  `Account.sort(property: {name: :asc, landlord: {id: :desc}})` joins
  `properties`, then the property's `landlord`, and orders by
  `properties.name` and the landlord's `id`. Each step gets the sort's own
  `LEFT OUTER JOIN`, aliased `sort_<table>` like a single association's
  (numbered when the query joins the table again, by another path or
  another sort: `sort_landlords_2`), and the path is recorded in
  `sort_joins_values` as a nested Hash (`{property: :landlord}`). The whole
  path decides the grouping: a path of `belongs_to` steps orders by the
  column itself, without a `GROUP BY`; a `has_many`, `has_and_belongs_to_many`
  or `has_one` anywhere in it groups by the primary key and orders by
  `MIN`/`MAX` over every row the path reaches, and counts as a collection
  sort for calculations and `DISTINCT`: `count` drops its joins,
  `GROUP BY` and order, a calculation grouped by the caller is computed
  without it, and `resort` clears it. A key that is neither a column nor
  an association raises `ActiveRecord::Sort::InvalidSort` naming the model
  and the key (`Unknown column or association nope on Landlord`), at any
  depth, including one level deep, where it used to be
  `Unknown column nope`.

### Changed

- A collection sort's `GROUP BY` the primary key is no longer added to
  `group_values`. Like the sort's joins, it's recorded apart
  (`sort_group_value`) and added when the query is built, after the
  caller's own group and not again if the caller already groups by the
  primary key: `Property.sort(tags: :name).group(:name)` is
  `... GROUP BY properties.name, properties.id` (was
  `GROUP BY properties.id, properties.name`), and
  `Property.group(:id).sort(tags: :name)` is `... GROUP BY properties.id`
  (was `GROUP BY properties.id, properties.id`).
- `count`, `count(:all)` and `async_count` on a relation sorted by a
  collection (a `has_many`, `has_and_belongs_to_many`, `has_many :through`
  or `has_one`) no longer go through the sort. The order doesn't change
  how many records there are, so the count is Rails' own on the relation
  without the sort's joins, `GROUP BY` and `ORDER BY`:
  `Account.sort(tags: :name).count` is `SELECT COUNT(*) FROM accounts`
  instead of `SELECT COUNT(*) FROM accounts WHERE accounts.id IN (SELECT
  accounts.id ... LEFT OUTER JOIN tags ... GROUP BY accounts.id ORDER BY
  MIN(tags.name) ASC)` (100k accounts, 500k `accounts_tags` rows: 375.394 ms
  before, 5.716 ms after, median `EXPLAIN ANALYZE` execution time).
  The results are the same:
  - The sorted relation loads each record once, so with a join of the
    caller's (`joins`, `left_outer_joins`, an eager load, or a `from`) it
    counts `DISTINCT` primary keys:
    `Account.joins(:photos).sort(tags: :name).count` is
    `SELECT COUNT(DISTINCT accounts.id) FROM accounts INNER JOIN photos ...`.
  - A page (`limit`, `offset`) is counted over the window without the
    order, of distinct records when there's a join of the caller's:
    `SELECT COUNT(*) FROM (SELECT 1 FROM accounts LIMIT 25 OFFSET 50)`.
  - The sort's joins are always dropped: nothing else in the query can
    refer to them (see Breaking changes).
  - A relation with a `having`, a `lock` or a `distinct_on` is counted as
    before (one with the caller's own `group`: see above). So are `count(:column)`, `sum`,
    `average`, `minimum` and `maximum`, which depend on which records a
    page holds.
- A sort by a `belongs_to` association (or a `has_one :through` a chain of
  them) orders by the column itself and no longer adds a `GROUP BY`. Its
  join gives at most one row per record, so the `MIN`/`MAX` aggregate and
  the grouping it needed did nothing but cost:
  `Property.sort(landlord: :name)` is now
  `... LEFT OUTER JOIN landlords ON ... ORDER BY landlords.name ASC`.
  When the query is grouped anyway, by a collection sort or the caller's
  own `group`, the column is still aggregated, since PostgreSQL requires
  it. `has_one` sorts are unchanged: nothing limits a `has_one`'s join to
  one row (one with an `order` scope matches every candidate), so they
  still group and aggregate. Without the `GROUP BY`:
  - A join of the caller's that multiplies rows is no longer collapsed.
    `Property.joins(:addresses).sort(landlord: :name)` returns a property
    once per address, as `Property.joins(:addresses).order(:name)` does,
    and `count` counts those rows. Add `group(:id)` to collapse them (the
    sort then aggregates its column).
  - `count` uses Rails' own calculation, which no longer goes through the
    sort's grouped subquery (`Photo.sort(account: :name).count` on 1M rows:
    about 5.2s before, 23ms after). It still counts a page (`limit`,
    `offset`) and a `DISTINCT` relation correctly. The other calculations
    (`sum`, `average`, `minimum`, `maximum`, `count(:col)`) also use Rails'
    own unless the relation is `DISTINCT` or paged; then they still go
    through the sort's override, so a page's `sum` is that page's records'
    and a `DISTINCT` relation's is over its distinct records, as before.
    (Rails' own would put the `LIMIT`/`OFFSET` on the one-row aggregate:
    the whole table's total, or `0`/`nil` with an offset.)
  - `group(...).count` and other grouped calculations are grouped by the
    caller's columns alone, rather than by those and the primary key.
  - A `DISTINCT` relation sorted by `belongs_to` associations only still
    groups by the primary key and aggregates the sort column, as before,
    so the `DISTINCT` fix below applies to it too:
    `Address.sort(property: {id: :desc}).distinct` is
    `SELECT addresses.* ... GROUP BY addresses.id ORDER BY MAX(properties.id) DESC`.
    PostgreSQL rejects the bare sort column under `SELECT DISTINCT`, and
    the `DISTINCT` can't simply be dropped, since a join of the caller's
    may repeat rows; grouping keeps one row per record, as the `DISTINCT`
    would.
- A relation sort adds its own `LEFT OUTER JOIN` of the association when
  the query is built instead of calling `left_outer_joins`, so the
  association no longer appears in the relation's `joins_values` or
  `left_outer_joins_values`. Code inspecting a relation's joins, such as
  activerecord-filter deciding whether to reuse a join the caller wrote,
  now sees only the joins the caller asked for. The sort's associations
  are listed in `sort_joins_values`, which chaining and `merge` (from a
  relation on the same model) carry, and which `unscope(:left_outer_joins)`
  no longer removes.
- When the caller also joins the association a relation is sorted by, the
  sort no longer shares that join: it gets its own, aliased, join and
  aggregates over every associated row. The caller's join still decides
  which records are returned, but no longer which rows rank them, so
  `Property.joins(:addresses).where(addresses: {name: [5, 9]}).sort(addresses: :name)`
  returns the same records as before, ordered by each one's smallest
  address overall rather than its smallest address named 5 or 9. The
  query has one more join, and the `GROUP BY` collapses the rows the two
  joins multiply.
- The sort's joins come after the relation's other joins, including
  string joins, rather than before them.

### Fixed

- `#resort` clears out any earlier sort completely, not only its order:
  the sort's own joins and the `GROUP BY` a collection sort added are
  removed too, then the new sort, if any, is applied.
  `Property.sort(tags: :name).resort(:name)` was
  `SELECT properties.* FROM properties LEFT OUTER JOIN properties_tags ...
  LEFT OUTER JOIN tags ... GROUP BY properties.id ORDER BY properties.name ASC`,
  and is now `SELECT properties.* FROM properties ORDER BY properties.name ASC`;
  calculations on it are Rails' own on the unsorted relation again. The
  caller's own `joins`, `left_outer_joins` and `group` stay, including a
  group by the primary key.
- A relation sort now works on a `DISTINCT` relation. It groups by the
  primary key and orders by an aggregate, which PostgreSQL rejects under
  `SELECT DISTINCT` (`ORDER BY expressions must appear in select list`),
  so `Property.joins(:addresses).where(addresses: { name: [1, 2] }).sort(addresses: { name: :desc }).distinct`
  raised. The grouping already makes each record one row, so the
  `DISTINCT` is dropped from the query when the select list includes the
  primary key (the default). A select list without it, such as
  `pluck(:name)`, still raises rather than return duplicates. Only simple
  select lists are recognised (`select(:id)`, an Arel attribute, `*`,
  `"properties".*`); others, such as `select('properties.id, properties.name')`
  or `select('id AS id')`, keep the `DISTINCT` and still raise.
  Calculations keep the `DISTINCT` on the calculated column, so
  `distinct.count(:col)`, `sum` and `average` count each value once.

- Aggregates on a relation merged with a relation sort
  (`Property.where(...).merge(Property.sort(addresses: :id)).count`) are
  computed over the records, as they are on the sorted relation itself.
  Rails merged the sort's `GROUP BY` but not the tag the aggregate
  override keyed on, so `count` returned a per-record Hash.

- Async calculations on a relation sort now return a promise. The
  aggregate override computed the value over the sorted records and
  returned it directly, so `Property.sort(addresses: :id).async_count.value`
  raised `NoMethodError: undefined method 'value' for an instance of
  Integer`, as did `async_sum`, `async_average`, `async_minimum` and
  `async_maximum`. The query restricting the aggregate to the sorted
  records now runs asynchronously, as Rails runs its own, and its promise
  is returned.

## [8.1.0] - 2026-10-21

### Added

- `#resort`, which sorts like `#sort` but replaces any order the relation
  already has, as `reorder` does for `order`, including the order of an
  association's or default scope. `Property.order(:name).resort(:id)` orders
  by `id` alone, and `resort(nil)` removes the order as `reorder(nil)` does
  (a Rails 8.2 `default_order` still applies, as it does after
  `reorder(nil)`).

### Fixed

- Aggregates on a relation sort now honor `limit` and `offset`. The
  subquery that restricts them to the sorted records dropped the sort's
  `GROUP BY` and `ORDER BY` but kept the `LIMIT`, so the limit applied to
  the join's fanned-out, unordered rows: `Property.sort(addresses:
  :id).limit(2).count` returned 1 where two records load, and `sum` added
  up whichever records those rows happened to belong to. The subquery now
  keeps the group and order, so it selects the same records loading would.
- Aggregates on a relation sort no longer put back a default scope the
  relation removed. The outer query restricting them to the sorted records
  started from the model, re-applying its `default_scope`, so with
  `default_scope { where(active: true) }`,
  `Property.unscoped.sort(addresses: :id).count` counted only the active
  records while loading returned them all. A relation that keeps its
  default scope still counts within it.
- Relation sorts now order by the association's own join when its table is
  joined more than once. Rails aliases the later joins of a table — a
  second `belongs_to` to the same model, a scoped `has_many`, a
  self-referential association, or a table the caller already joined —
  but the sort always named the plain table, so it silently ordered by
  another join: `Property.joins(:landlord).sort(manager: :name)` ordered
  by the landlord, `Property.sort(children: :name)` by each record's own
  name, and `Property.sort(manager: :name).sort(landlord: :name)` dropped
  the second sort as a duplicate of the first. The sort now finds the
  alias Rails gave its join when the query is built, so it follows joins
  added after it too. If that join has been removed (e.g.
  `unscope(:left_outer_joins)`), building the query raises
  `ActiveRecord::Sort::InvalidSort` instead of ordering by whichever join
  has the table's name.

## [8.0.1] - 2026-09-04

### Changed

- Enabled `# frozen_string_literal: true`, so the gem no longer allocates a
  new String for each literal it evaluates.
- An unrecognized value in the nulls position now raises
  `ActiveRecord::Sort::InvalidSort` instead of being silently dropped.
  `sort(:name => {:asc => :nulls_frist})` previously ordered by a plain
  `ASC`, quietly returning results in the wrong null order; it now raises,
  like any other unknown sort value. A blank nulls value still means "no
  `NULLS` clause" rather than an invalid one — `""` (what query params
  send) and `nil` (what JSON sends) are both absent, not wrong.

### Fixed

- Directions and nulls values are now matched case-insensitively wherever
  they appear. `sort(:name => 'DESC')` already downcased, but the hash forms
  did not, so `sort(:name => {'DESC' => 'NULLS_LAST'})` raised on the same
  input the bare form accepted.
- `sort(:name => {})` now sorts ascending instead of raising. An empty hash
  states no direction, which is what `""` (from a query string) and `nil`
  (from JSON) already meant; the blank check simply sat after the hash
  check and so never saw it.
- Sort parameters holding `nil` or a non-string key no longer raise
  `NoMethodError`. `{"name" => {"asc" => nil}}`, `{"name" => {nil =>
  "asc"}}` and a non-string column such as `{123 =>
  "asc"}` — all reachable from a JSON request body, where a query string
  would send `""` — now raise `ActiveRecord::Sort::InvalidSort`, or sort
  normally where the value is merely absent, honoring the documented
  contract that unfiltered params are rescuable as
  `ActiveRecord::StatementInvalid`.

## [8.0.0] - 2026-08-27

### Breaking changes

- Relation sorts are unified across association types. Sorting by any
  relation (`has_many`, `has_and_belongs_to_many`, `has_one`,
  `belongs_to`) now `LEFT OUTER JOIN`s the association, groups by the
  sorted table's primary key, and orders by an aggregate of the requested
  column. For `has_many` sorts this changes behavior:
  - each record is returned once, instead of once per associated row
    (the join no longer fans out into duplicates)
  - records with no associated rows are included (previously dropped by
    the `INNER JOIN`)
- Descending relation sorts key each record by its largest member
  (`MAX`), ascending by its smallest (`MIN`) — the member you'd expect
  to see first in that direction. For records with multiple associated
  rows, descending is therefore not the reverse of ascending: a record
  holding both extremes sorts first in both directions.
- Sort columns are no longer added to the `SELECT`:
  - loaded records keep their own attributes — a joined sort column can
    no longer overwrite a same-named attribute on the base record
    (previously even `id` could be clobbered)
  - `pluck` and `ids` keep the sort (previously raised on
    `has_and_belongs_to_many` sorts)
  - a caller's `select` is left untouched
  - chaining `.distinct` after a relation sort now raises: PostgreSQL
    requires `ORDER BY` expressions to appear in the select list for
    `SELECT DISTINCT`. It previously appeared to work while silently
    deduplicating over the wrong tuple.
- A bare `belongs_to`/`has_one` sort with no direction (e.g.
  `Address.sort(property: :name)`) now defaults to ascending, matching
  every other sort form (previously descending).
- An unknown sort direction on a relation sort (e.g. `:dsc`) now raises
  `ActiveRecord::Sort::InvalidSort` (previously sorted ascending
  silently), matching column sorts.

### Added

- Sorting by `has_and_belongs_to_many` relations.
- Unrecognized sort columns, associations, and directions raise
  `ActiveRecord::Sort::InvalidSort`, a subclass of
  `ActiveRecord::StatementInvalid` — so existing
  `rescue ActiveRecord::StatementInvalid` handlers still catch bad sort
  parameters, while callers can rescue the narrower class. Relation sort
  columns are now validated up front (against the associated model's
  columns) instead of only failing once the query reaches the database.
- Sorts of different types compose: they can be combined in one call
  (`Property.sort(:name, tags: :name, addresses: :id)`) or chained
  (`.sort(...).sort(...)`), sharing a single `GROUP BY`.
- Aggregates on a sorted relation (`count`, `sum`, `average`, `minimum`,
  `maximum`) are computed over the records themselves rather than the
  sort's grouped, joined rows — `count` returns the record count instead
  of a per-group `Hash`, and multi-member records aren't weighted once
  per member. A caller-supplied `group` still gets standard grouped
  results.
- A blank direction (`''`, as query parameters often produce) is
  accepted as ascending on all sort forms.
- `ActionController::Parameters` are accepted for relation sorts, and
  their nulls option (`nulls_first`/`nulls_last`) is honored.

### Fixed

- `has_and_belongs_to_many` sorts crashed with `NoMethodError` on
  ActiveRecord <= 8.0 (`Function#as` mutates and returns the receiver
  there).
- Combining a `has_and_belongs_to_many` sort with another relation sort
  raised `PG::GroupingError`.

## [7.0.0] - 2026-08-27

The gem's version is now independent of the Rails version it targets.

### Breaking Changes

- Removed the public `random_sort` method. Use `sort(:random)` instead.

### Changed

- Require `activerecord >= 8.0.0, < 9.0`; support for Rails 7.1 and 7.2 has
  been dropped.
- Require `arel-extensions >= 9.0.0`.
- `#sort` called with no arguments now falls back to Ruby's `Enumerable#sort`
  (loads the records and sorts them by `<=>`) instead of returning the
  relation. Pass arguments to use the ordering DSL; `sort(nil)` and `sort([])`
  still return the relation for chaining.

### Internal

- The `sort`, `sort_for_column`, and `sort_for_relation` methods are now
  defined in an `ActiveRecord::Sort` module prepended onto
  `ActiveRecord::QueryMethods`, rather than reopening `QueryMethods` directly.
  Relations still respond to them, but they no longer appear in
  `ActiveRecord::QueryMethods.public_instance_methods(false)` — which keeps
  Rails' internal delegation invariants intact.

[8.1.0]: https://github.com/malomalo/activerecord-sort/releases/tag/v8.1.0
[8.0.1]: https://github.com/malomalo/activerecord-sort/releases/tag/v8.0.1
[8.0.0]: https://github.com/malomalo/activerecord-sort/releases/tag/v8.0.0
[7.0.0]: https://github.com/malomalo/activerecord-sort/releases/tag/v7.0.0
