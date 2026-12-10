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

It can also sort on relations. A relation sort orders by a correlated subquery
that aggregates the requested column over each record's associated rows: `MIN`
ascending or `MAX` descending, keying each record by the member you'd expect to
see first in that direction. It joins nothing into the query, so each record
still appears once and records with no associated rows are still included. A
record with no associated rows has a `NULL` sort key; where `NULL`s land is
database-dependent, so pass `nulls_first`/`nulls_last` to place those records
explicitly:

```ruby
Property.sort(addresses: :id).to_sql
# => "SELECT properties.* FROM properties
# => "   ORDER BY (SELECT MIN(addresses.id) FROM addresses
# => "     WHERE addresses.property_id = properties.id) ASC"

Property.sort(addresses: {id: :desc}).to_sql
# => "...ORDER BY (SELECT MAX(addresses.id) FROM addresses WHERE ...) DESC"

Property.sort(addresses: {id: {asc: :nulls_first}}).to_sql
# => "...ORDER BY (SELECT MIN(addresses.id) FROM addresses WHERE ...) ASC NULLS FIRST"

Property.sort(tags: :name).to_sql # has_and_belongs_to_many
# => "SELECT properties.* FROM properties
# => "   ORDER BY (SELECT MIN(tags.name) FROM properties_tags
# => "     INNER JOIN tags ON tags.id = properties_tags.tag_id
# => "     WHERE properties_tags.property_id = properties.id) ASC"
```

The subquery joins the association the way `joins` would, so the
association's scope, the target's default scope and STI type, a polymorphic
type column and each step of a `:through` chain all apply.

Because the sort adds no joins, the relation's `joins_values` and
`left_outer_joins_values` keep only the joins you asked for. If you join or
filter the same association yourself, the sort still ranks each record by all
of its associated rows; your join only decides which records are returned:

```ruby
Property.joins(:addresses).where(addresses: {name: 'x'}).sort(addresses: :id).to_sql
# => "SELECT properties.* FROM properties
# => "   INNER JOIN addresses ON addresses.property_id = properties.id
# => "   WHERE addresses.name = 'x'
# => "   ORDER BY (SELECT MIN(addresses.id) FROM addresses
# => "     WHERE addresses.property_id = properties.id) ASC"
```

As with any `joins`, a record your join matches more than once is returned
more than once; filter with a subquery (`where(id: Address.where(...).select(:property_id))`)
to get each record once. `distinct` can't be used with a relation sort, since
PostgreSQL requires the `ORDER BY` expressions of a `SELECT DISTINCT` to be in
its select list.

The subquery runs once for each record the database has to rank, so an index
on the association's foreign key and the sorted column, such as
`addresses(property_id, id)`, lets each one be answered from the index.

Aggregates on a sorted relation (`count`, `sum`, `average`, `minimum`,
`maximum`) are Rails' own: the sort doesn't change which rows they see.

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
