# ActiveRecord::Sort

`ActiveRecord::Sort` provides an easy, safe way to accept user input and order a
query by it. Only recognized columns and associations produce SQL — anything
else raises `ActiveRecord::StatementInvalid`, so unfiltered request parameters
can't inject SQL.

Recognized is not the same as permitted, though. Every column on the model and
on its associations is sortable, including ones you never expose — see
[Restricting what can be sorted](#restricting-what-can-be-sorted).

Requirements
------------

- Rails / ActiveRecord >= 8.0

Installation
------------

Add `activerecord-sort` to your Gemfile and run `bundle`:

```ruby
gem 'activerecord-sort', require: 'active_record/sort'
```

Or install the gem and require it:

```sh
gem install activerecord-sort
```

```ruby
require 'active_record/sort'
```

Examples
--------
`ActiveRecord::Sort` supports the following cases:

```ruby
Property.sort(:id).to_sql
# => "...ORDER BY properties.id ASC"

Property.sort(:id, :name).to_sql
# => "...ORDER BY properties.id ASC, properties.name ASC"

Property.sort(id: :desc).to_sql
# => "...ORDER BY properties.id DESC"

Property.sort(id: {asc: :nulls_first}).to_sql
# => "...ORDER BY properties.id ASC NULLS FIRST"

Property.sort(id: {asc: :nulls_last}).to_sql
# => "...ORDER BY properties.id ASC NULLS LAST"
```

It can also sort on relations. A sort on a `belongs_to` (or a `has_one
:through` a chain of them) LEFT JOINs it and orders by the column, since the
join gives each record at most one row:

```ruby
Property.sort(landlord: :name).to_sql
# => "SELECT properties.* FROM properties
# => "   LEFT OUTER JOIN landlords sort_landlords ON sort_landlords.id = properties.landlord_id
# => "   ORDER BY sort_landlords.name ASC"
```

Any other association (`has_many`, `has_and_belongs_to_many`, `has_one`, or a
`belongs_to` on a column other than the target's primary key) can join several
rows per record. Its sort groups by the sorted table's primary key — so each
record appears once and records with no associated rows are still included —
and orders by an aggregate of the requested column: `MIN` ascending or `MAX`
descending, keying each record by the member you'd expect to see first in that
direction. A `belongs_to` column sorted alongside one of these is aggregated
the same way, since the query is grouped. A record with no associated rows has
a `NULL` sort key; where `NULL`s land is database-dependent, so pass
`nulls_first`/`nulls_last` to place those records explicitly:

```ruby
Property.sort(addresses: :id).to_sql
# => "SELECT properties.* FROM properties
# => "   LEFT OUTER JOIN addresses sort_addresses ON sort_addresses.property_id = properties.id
# => "   GROUP BY properties.id
# => "   ORDER BY MIN(sort_addresses.id) ASC"

Property.sort(addresses: {id: :desc}).to_sql
# => "...ORDER BY MAX(sort_addresses.id) DESC"

Property.sort(addresses: {id: {asc: :nulls_first}}).to_sql
# => "...ORDER BY MIN(sort_addresses.id) ASC NULLS FIRST"

Property.sort(tags: :name).to_sql # has_and_belongs_to_many
# => "SELECT properties.* FROM properties
# => "   LEFT OUTER JOIN properties_tags sort_properties_tags ON sort_properties_tags.property_id = properties.id
# => "   LEFT OUTER JOIN tags sort_tags ON sort_tags.id = sort_properties_tags.tag_id
# => "   GROUP BY properties.id
# => "   ORDER BY MIN(sort_tags.name) ASC"
```

A key under an association that is an association of that association's model,
rather than a column, sorts through it, joining each step, to any depth. Every
table on the path is the sort's own, aliased `sort_<table>` (see below). Columns
and associations can be mixed at any level:

```ruby
Account.sort(property: {name: :asc, landlord: {id: :desc}}).to_sql
# => "SELECT accounts.* FROM accounts
# => "   LEFT OUTER JOIN properties sort_properties ON sort_properties.id = accounts.property_id
# => "   LEFT OUTER JOIN landlords sort_landlords ON sort_landlords.id = sort_properties.landlord_id
# => "   ORDER BY sort_properties.name ASC, sort_landlords.id DESC"
```

The whole path decides the grouping. If every step is a `belongs_to` (as
above), the path gives each record at most one row and is ordered by the column
itself. If any step can join several rows (a `has_many`,
`has_and_belongs_to_many` or `has_one`, wherever it is in the path), the sort
groups by the primary key and orders by `MIN`/`MAX` over every row the path
reaches, as for a single collection:

```ruby
Account.sort(property: {addresses: :name}).to_sql
# => "SELECT accounts.* FROM accounts
# => "   LEFT OUTER JOIN properties sort_properties ON sort_properties.id = accounts.property_id
# => "   LEFT OUTER JOIN addresses sort_addresses ON sort_addresses.property_id = sort_properties.id
# => "   GROUP BY accounts.id
# => "   ORDER BY MIN(sort_addresses.name) ASC"
```

### The sort's joins are its own

A sort only orders. The tables it joins are aliased `sort_<table>` (numbered,
`sort_<table>_2`, if the query already uses the name), so nothing else in the
query can refer to them: a condition, `order`, `select`, `group` or `having` on
the sorted association's table has to come from a join of your own (`joins`,
`left_joins`, or activerecord-filter's `filter`). Without one it raises, the
same way for loading the records, `count` and grouped calculations:

```ruby
Property.sort(tags: :name).where.not(tags: {id: nil}).to_a
# => raises ActiveRecord::StatementInvalid (missing FROM-clause entry for table "tags")

Property.left_joins(:tags).sort(tags: :name).where.not(tags: {id: nil}).to_sql
# => "SELECT properties.* FROM properties
# => "   LEFT OUTER JOIN properties_tags ON properties_tags.property_id = properties.id
# => "   LEFT OUTER JOIN tags ON tags.id = properties_tags.tag_id
# => "   LEFT OUTER JOIN properties_tags sort_properties_tags ON sort_properties_tags.property_id = properties.id
# => "   LEFT OUTER JOIN tags sort_tags ON sort_tags.id = sort_properties_tags.tag_id
# => "   WHERE tags.id IS NOT NULL
# => "   GROUP BY properties.id
# => "   ORDER BY MIN(sort_tags.name) ASC"
```

Your join decides which records are returned; the sort's own join ranks each
record by all of its associated rows, not only the ones your conditions match.

An unqualified column name that only a sort's table has (`where('tag_id IS NOT
NULL')`) isn't caught by the alias: PostgreSQL resolves it against the sort's
join when the records are loaded, but `count` and grouped calculations, which
drop the sort's joins, raise. Qualify it with a table you join yourself.

The sort adds its join itself when the query is built, so it isn't listed in
the relation's `joins_values` or `left_outer_joins_values`, which keep only the
joins you asked for. The same goes for its `GROUP BY`, which isn't listed in
`group_values` (`sort_group_value` says whether the sort adds it); if you group
by the primary key yourself, the query groups by it once.

A relation sort is order-only — it never adds or removes records — so
aggregates on a sorted relation (`count`, `sum`, `average`, `minimum`,
`maximum`) are computed over the records themselves, not the sort's
grouped and joined rows.

`count` (and `count(:all)`, `async_count`) doesn't need the sort at all, so
it's counted without the sort's joins, `GROUP BY` and `ORDER BY`. The sorted
relation loads each record once, so if you join something that can repeat a
record, the count is of distinct records:

```ruby
Property.sort(tags: :name).count
# => "SELECT COUNT(*) FROM properties"

Property.joins(:addresses).sort(tags: :name).count
# => "SELECT COUNT(DISTINCT properties.id) FROM properties
# => "   INNER JOIN addresses ON addresses.property_id = properties.id"
```

A calculation you group yourself (`group(:name).count`, `group(:name).sum(:views)`)
is computed without a collection sort at all, as Rails computes it on the
relation without the sort: grouped by your columns only, each record counted
once:

```ruby
Property.sort(tags: :name).group(:name).count
# => "SELECT COUNT(*) AS count_all, properties.name AS properties_name
# => "   FROM properties GROUP BY properties.name"
```

A `belongs_to` sort doesn't group, so it doesn't collapse rows a join of your
own multiplies: `Property.joins(:addresses).sort(landlord: :name)` returns a
property once per address, as `Property.joins(:addresses).order(:name)` would.
Add `group(:id)` or `.distinct` to return each once; the sort then groups by
the primary key and aggregates its column.

Order randomly:

```ruby
Property.sort(:random).to_sql
# => "...ORDER BY RANDOM()"
```

Unrecognized columns raise, so unfiltered params can't inject SQL:

```ruby
Property.sort(:name_or_something_unexpected)
# => raises ActiveRecord::Sort::InvalidSort
```

`ActiveRecord::Sort::InvalidSort` subclasses `ActiveRecord::StatementInvalid`,
so existing `rescue ActiveRecord::StatementInvalid` handlers keep catching bad
sort parameters, while callers that want to can rescue the narrower class.

Called with no arguments, `#sort` behaves like Ruby's `Enumerable#sort` —
it loads the records and sorts them by `<=>` — rather than building a query:

```ruby
Property.all.sort            # => Array of Property, sorted by <=>
Property.sort(nil)           # => relation (unchanged), for chaining
```

Performance of sorting by a collection
--------------------------------------

Sorting by a `has_many` or `has_and_belongs_to_many` association orders by an
aggregate (`MIN`/`MAX`) over each record's associated rows. The database has to
compute that aggregate for every matching record before it can return even the
first page, so the cost grows with the number of records and associated rows,
however small the `limit`. A `belongs_to` sort doesn't have this cost: it orders
by the joined column itself.

On large tables, keep the value on the record itself for the sorts that matter:
a column such as `accounts.photos_min_taken_at`, kept up to date by your app
(callbacks or a database trigger) and indexed. Sort by that column
(`Account.sort(:photos_min_taken_at)`) and the database reads the first page
straight from the index. In one test with 100,000 accounts and 1,000,000
photos, a page of `Account.sort(photos: :taken_at)` took about 121 ms and a page
sorted by an indexed cached column about 0.14 ms. You need one column per
direction you sort in (`MIN` for ascending, `MAX` for descending).

Replacing an existing order
---------------------------

`#sort` adds to any order the relation already has, as `order` does.
`#resort` replaces it, as `reorder` does, including the order of an
association's or default scope:

```ruby
Property.order(:name).sort(:id).to_sql
# => "...ORDER BY properties.name ASC, properties.id ASC"

Property.order(:name).resort(:id).to_sql
# => "...ORDER BY properties.id ASC"

property.addresses.resort(:id)   # has_many :addresses, -> { order(:name) }
# => "...ORDER BY addresses.id ASC"

Property.order(:name).resort(nil) # => relation, with no ORDER BY
```

`#resort` clears out an earlier sort completely: its joins and the `GROUP BY`
a collection sort adds go with its order. The relation's own joins and group
stay:

```ruby
Property.sort(tags: :name).resort(:name).to_sql
# => "SELECT properties.* FROM properties ORDER BY properties.name ASC"
```

With no ordering, `#resort` removes the order the way `reorder(nil)` does, so a
`default_order` (Rails 8.2+), which applies when a relation has no other order,
still applies:

```ruby
has_many :addresses, default_order: :likes

property.addresses.resort(nil)    # ORDER BY likes, as with reorder(nil)
property.addresses.resort(:name)  # ORDER BY name
```

Restricting what can be sorted
------------------------------

`#sort` checks that a name is a real column or association — not that the
requester is allowed to know about it. Every column is sortable, including the
ones you don't select:

```ruby
User.sort(:password_digest)               # valid, and it sorts
Post.sort(author: :reset_password_token)  # so is this
```

A sort reveals something about a column even though its values are never
returned, because the resulting order is a comparison. Someone with a row they
control can set their own value, see which side of it a target row lands on,
and narrow the value down over a series of ordinary-looking requests. Equal
values also sort together, which is enough to tell that two accounts share a
password hash.

So passing parameters straight through is safe as far as SQL injection goes,
but *which* columns may be sorted is an authorization question, and only your
application can answer it. Filter the parameters before they reach `#sort`:

```ruby
SORTABLE = %w[name created_at].freeze

Property.sort(sort_params.slice(*SORTABLE))
```

[StandardAPI](https://github.com/malomalo/standardapi) does this with an ACL,
resolving per request which attributes a user may read and sort by.
