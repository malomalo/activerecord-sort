require 'test_helper'

# A sort by an association whose join gives at most one row per record — a
# belongs_to, or a has_one :through a chain of them — orders by the column
# itself, without grouping. It's aggregated only when the query is grouped
# anyway, by a collection sort or the caller's own group. A has_one isn't
# one of these: its join can match several rows.
class SingularSortTest < ActiveSupport::TestCase

  schema do
    create_table "companies", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "landlords", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.boolean  "active",               default: true
      t.integer  "company_id"
      t.integer  "parent_id"
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "views"
      t.integer  "landlord_id"
      t.string   "landlord_name",        limit: 255
    end

    create_table "addresses", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "property_id"
    end

    create_table "deeds", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "property_id"
    end
  end

  class Company < ActiveRecord::Base
  end

  class Landlord < ActiveRecord::Base
    belongs_to :company
    belongs_to :parent, class_name: 'Landlord'
  end

  class ActiveLandlord < ActiveRecord::Base
    self.table_name = 'landlords'
    default_scope { where(active: true) }
  end

  class Address < ActiveRecord::Base
  end

  class Deed < ActiveRecord::Base
  end

  class Property < ActiveRecord::Base
    belongs_to :landlord
    belongs_to :active_landlord, foreign_key: :landlord_id
    belongs_to :landlord_by_name, class_name: 'Landlord', foreign_key: :landlord_name, primary_key: :name
    has_one :company, through: :landlord
    has_many :addresses
    has_one :latest_deed, -> { order(id: :desc) }, class_name: 'Deed'
  end

  # By landlord: two (Alice), one (Bob, inactive), three (none). By
  # address: one (a, c), two (b), three (none). one has two deeds.
  fixtures do
    alice = Landlord.create!(name: 'Alice', company: Company.create!(name: 'Zeta'))
    bob = Landlord.create!(name: 'Bob', active: false, parent: alice, company: Company.create!(name: 'Acme'))

    one = Property.create!(name: 'one', views: 10, landlord: bob)
    two = Property.create!(name: 'two', views: 20, landlord: alice)
    Property.create!(name: 'three', views: 30)

    Address.create!(property_id: one.id, name: 'a')
    Address.create!(property_id: one.id, name: 'c')
    Address.create!(property_id: two.id, name: 'b')

    Deed.create!(property_id: one.id, name: 'Old')
    Deed.create!(property_id: one.id, name: 'New')
    Deed.create!(property_id: two.id, name: 'Only')
  end

  test '::sort(:belongs_to_relationship => :column) orders by the column without grouping' do
    query = Property.sort(landlord: {name: {asc: :nulls_last}})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC NULLS LAST
    SQL

    assert_equal [], query.group_values
    assert_equal ['two', 'one', 'three'], query.map(&:name)
    assert_equal ['three', 'one', 'two'], query.reverse_order.map(&:name)
  end

  # The sort no longer groups, so it no longer collapses the rows a join
  # of the caller's multiplies: as with any join and order, a record comes
  # back once per address, and count agrees with what loads.
  test '::joins(:has_many_relationship).sort(:belongs_to_relationship => :column) returns the join\'s rows' do
    query = Property.joins(:addresses).sort(landlord: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC
    SQL

    assert_equal ['two', 'one', 'one'], query.map(&:name)
    assert_equal 3, query.count
    assert_equal Property.joins(:addresses).count, query.count
  end

  # Grouping by the primary key collapses them again; the column is then
  # aggregated, as PostgreSQL requires.
  test '::joins(:has_many_relationship).group(:id).sort(:belongs_to_relationship => :column) aggregates the column' do
    query = Property.joins(:addresses).group(:id).sort(landlord: {name: :desc})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_landlords"."name") DESC
    SQL

    assert_equal ['one', 'two'], query.map(&:name)
  end

  test '::group(:column).sort(:belongs_to_relationship => :column).count is grouped by the caller\'s column' do
    assert_equal({'Alice' => 1, 'Bob' => 1}, Property.joins(:landlord).group('landlords.name').sort(landlord: :name).count)
  end

  # A collection sort groups by the primary key, and PostgreSQL only
  # accepts a joined table's column in that query aggregated, so the
  # singular column is too, whichever sort came first.
  test '::sort(:belongs_to_relationship => :column, :has_many_relationship => :column) aggregates both' do
    query = Property.sort(landlord: {name: :desc}).sort(addresses: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_landlords"."name") DESC, MIN("sort_addresses"."name") ASC
    SQL

    assert_equal ['three', 'one', 'two'], query.map(&:name)
    assert_equal ['two', 'one', 'three'], query.reverse_order.map(&:name)

    query = Property.sort(addresses: {name: :desc}, landlord: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_addresses"."name") DESC, MIN("sort_landlords"."name") ASC
    SQL

    assert_equal ['three', 'one', 'two'], query.map(&:name)
  end

  # The sort doesn't add its association's table to references_values,
  # which the aliased sort join wouldn't satisfy: an includes is still
  # preloaded, not turned into an eager load (which can't be grouped).
  test '::sort(:belongs_to_relationship => :column).includes(...) preloads' do
    [Property.sort(landlord: :name), Property.sort(landlord: {name: :desc}).sort(addresses: :name)].each do |sorted|
      query = sorted.includes(:addresses)

      assert_equal [], query.references_values
      assert_not query.eager_loading?
      assert_equal sorted.map(&:name), query.map(&:name)
      assert_equal [['a', 'c'], ['b'], []], query.sort_by(&:name).values_at(0, 2, 1).map { |p| p.addresses.map(&:name).sort }
    end
  end

  # The aggregate is added when the query is built, so a singular sort's
  # order values are the same whether or not the query ends up grouped.
  test '::sort(:belongs_to_relationship => :column) order values are unaggregated until the query is built' do
    order = Property.sort(landlord: :name).order_values

    assert_equal order, Property.sort(landlord: :name).sort(addresses: :name).order_values.first(1)
    assert_kind_of ActiveRecord::Sort::JoinedAttribute, order.first.expr
  end

  test '::sort(:belongs_to_relationship => :column) calculations match the relation without the sort' do
    query = Property.sort(landlord: :name)

    assert_equal 3, query.count
    assert_equal 60, query.sum(:views)
    assert_equal 20, query.average(:views)
    assert_equal 10, query.minimum(:views)
    assert_equal 30, query.maximum(:views)
    assert_equal({'one' => 1, 'two' => 1, 'three' => 1}, query.group(:name).count)
  end

  # count follows the limited records, through Rails' own count subquery;
  # the other calculations cover the page's records too, through the
  # override, rather than Rails' (which would sum all 60 views, and give
  # 0 for the page at offset 2).
  test '::sort(:belongs_to_relationship => :column).limit(...) calculations cover the page' do
    query = Property.sort(landlord: {name: {asc: :nulls_last}}).limit(2)

    assert_equal ['two', 'one'], query.map(&:name)
    assert_equal 2, query.count
    assert_equal 1, query.offset(2).count
    assert_equal 30, query.sum(:views)
    assert_equal 15, query.average(:views)
    assert_equal 30, query.offset(2).sum(:views)
    assert_equal 30, query.offset(2).maximum(:views)
  end

  test '::sort(:belongs_to_relationship => :column) async calculations return promises' do
    query = Property.sort(landlord: :name)

    assert query.async_count.is_a?(ActiveRecord::Promise)
    assert_equal 3, query.async_count.value
    assert_equal 60, query.async_sum(:views).value
    assert_equal 2, query.limit(2).async_count.value
  end

  # Mixed with a collection sort, the query is grouped again and the
  # aggregates are computed over the records, as for a collection sort.
  test '::sort(:belongs_to_relationship => :column, :has_many_relationship => :column) calculations count each record once' do
    query = Property.sort(landlord: :name, addresses: :name)

    assert_equal 3, query.count
    assert_equal 60, query.sum(:views)
    assert_equal 3, query.async_count.value
    assert_equal 2, query.limit(2).count
    assert_equal 30, query.limit(2).sum(:views)
  end

  test '::sort(:has_one_through_belongs_to_relationship => :column) orders by the column without grouping' do
    query = Property.sort(company: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      LEFT OUTER JOIN "companies" "sort_companies" ON "sort_companies"."id" = "sort_landlords"."company_id"
      ORDER BY "sort_companies"."name" ASC
    SQL

    assert_equal ['one', 'two', 'three'], query.map(&:name)
  end

  test '::sort(:self_referential_belongs_to_relationship => :column) orders by the aliased column' do
    query = Landlord.sort(parent: {name: {asc: :nulls_last}})

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "landlords"."parent_id"
      ORDER BY "sort_landlords"."name" ASC NULLS LAST
    SQL

    assert_equal ['Bob', 'Alice'], query.map(&:name)
  end

  # The target's default scope is part of the join's condition, so it can
  # only remove the one row.
  test '::sort(:belongs_to_relationship_to_a_default_scoped_model => :column)' do
    query = Property.sort(active_landlord: {name: {desc: :nulls_last}})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."active" = TRUE AND "sort_landlords"."id" = "properties"."landlord_id"
      ORDER BY "sort_landlords"."name" DESC NULLS LAST
    SQL

    # one's landlord is inactive, so it sorts with three, which has none.
    assert_equal 'two', query.first.name
    assert_equal ['one', 'three'], query.map(&:name).drop(1).sort
    assert_equal 3, query.count
  end

  # A belongs_to on a column other than the target's primary key can join
  # several rows, so it's grouped and aggregated as a collection is.
  test '::sort(:belongs_to_relationship_with_a_non_primary_key => :column) groups' do
    query = Property.sort(landlord_by_name: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."name" = "properties"."landlord_name"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_landlords"."name") ASC
    SQL
  end

  # A has_one's join isn't limited to one row: the order scope that picks
  # the latest deed can't apply to a join, which matches all of them. So it
  # is still grouped and aggregated, and each record appears once.
  test '::sort(:has_one_relationship_with_an_order_scope => :column) groups' do
    query = Property.sort(latest_deed: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "deeds" "sort_deeds" ON "sort_deeds"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_deeds"."name") ASC
    SQL

    assert_equal 4, Property.left_outer_joins(:latest_deed).to_a.size
    assert_equal ['one', 'two', 'three'], query.map(&:name)
    assert_equal 3, query.count
  end

end
