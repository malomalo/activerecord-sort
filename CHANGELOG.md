# Changelog

## [Unreleased]

### Changed

- A relation sort orders by a correlated subquery instead of joining the
  association, grouping by the primary key and ordering by an aggregate:

  ```sql
  SELECT properties.* FROM properties
  ORDER BY (SELECT MIN(addresses.name) FROM addresses
            WHERE addresses.property_id = properties.id) ASC
  ```

  Records are ranked as before, by `MIN` ascending or `MAX` descending
  over all of their associated rows, with `NULL` for a record with none.
  The subquery joins the association the way `joins` does, so its scope,
  the target's default scope and STI type, a polymorphic type column and
  each step of a `:through` chain still apply. The query has no `GROUP
  BY`, and the sort adds nothing to the relation's `joins_values` or
  `left_outer_joins_values`, so code inspecting a relation's joins, such
  as activerecord-filter deciding whether to reuse a join the caller
  wrote, sees only the joins the caller asked for.
- When the caller also joins the association a relation is sorted by, the
  sort no longer uses that join: it ranks each record by all of its
  associated rows. The caller's join still decides which records are
  returned, but no longer which rows rank them, so
  `Property.joins(:addresses).where(addresses: {name: [5, 9]}).sort(addresses: :name)`
  returns the same records as before, ordered by each one's smallest
  address overall rather than its smallest address named 5 or 9.
- Without the `GROUP BY`, a record that a caller's join matches more than
  once is returned more than once, as with any `joins`.
  `Property.joins(:addresses).sort(addresses: :name)` returns a property
  once per address. Filter with a subquery
  (`where(id: Address.where(...).select(:property_id))`) to get each
  record once.
- The sort's tables are no longer joined into the query, so conditions on
  them, such as `Property.sort(tags: :name).where.not(tags: {id: nil})`,
  raise unless the caller joins the association.
- Aggregates on a relation sort are Rails' own; the gem no longer
  overrides them. `count` is unchanged, including with `limit` and
  `offset`. `sum`, `average`, `minimum` and `maximum` now ignore `limit`
  and `offset`, as Rails' do on a relation ordered by a column:
  `Property.sort(addresses: :id).limit(2).sum(:views)` sums every
  record's views, not the two the relation loads.
- A grouped calculation (`Property.sort(tags: :name).group(:name).count`)
  drops the relation sort from its query, keyed by the group alone. It
  used to be grouped by the primary key as well.
- A relation sort's order no longer depends on joins added when the query
  is built, so its `order_values` can be copied onto another relation of
  the same model.
- `.distinct` on a relation sort still raises, as it did in 8.1.0. With
  the `GROUP BY` (#24, unreleased), a `DISTINCT` over a select list
  carrying the primary key was redundant, so it was dropped and
  `Property.sort(addresses: {name: :desc}).distinct` loaded each record
  once. Without the `GROUP BY` the `DISTINCT` stays, and PostgreSQL
  rejects the subquery in the `ORDER BY` of a `SELECT DISTINCT`
  (`ORDER BY expressions must appear in select list`) when the records,
  `ids` or `pluck` are loaded. `count` drops the order and still works.
  Filter a collection with a subquery instead of a join to get each
  record once without `DISTINCT`.

### Fixed

- Calculations on a `DISTINCT` relation sort keep the `DISTINCT` on the
  calculated column, so `distinct.count(:col)`, `sum` and `average` count
  each value once. They are Rails' own calculations now.

- Aggregates on a relation merged with a relation sort
  (`Property.where(...).merge(Property.sort(addresses: :id)).count`) are
  computed over the records. Rails merged the sort's `GROUP BY` but not
  the tag the aggregate override keyed on, so `count` returned a
  per-record Hash. There is no `GROUP BY` to merge any more.
- Async calculations on a relation sort now return a promise. The
  aggregate override computed the value over the sorted records and
  returned it directly, so `Property.sort(addresses: :id).async_count.value`
  raised `NoMethodError: undefined method 'value' for an instance of
  Integer`, as did `async_sum`, `async_average`, `async_minimum` and
  `async_maximum`. With the override gone, Rails runs them as it does on
  any relation.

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
