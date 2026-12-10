require 'test_helper'

# A relation sort orders by a subquery over the association it was given,
# whatever else in the query uses the same table: a second belongs_to to the
# same model, a scoped has_many, a self-join, or a table the caller already
# joined. The subquery is a scope of its own, so its tables hide any of the
# outer query's with the same name; the one outer table it names is the
# sorted model's, so that one is aliased inside it.
class AliasedJoinSortTest < ActiveSupport::TestCase

  schema do
    create_table "landlords", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "parent_id"
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "landlord_id"
      t.integer  "manager_id"
    end

    create_table "addresses", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.boolean  "verified"
      t.integer  "property_id"
    end

    create_table "leases", force: :cascade do |t|
      t.integer  "property_id"
      t.integer  "tenant_id"
    end

    create_table "tenants", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "tags", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.boolean  "featured"
    end

    create_table "properties_tags", id: false, force: :cascade do |t|
      t.integer  "property_id"
      t.integer  "tag_id"
    end
  end

  class Landlord < ActiveRecord::Base
    has_many :children, class_name: 'Landlord', foreign_key: :parent_id
    has_many :properties, class_name: 'AliasedJoinSortTest::Property'
  end

  class Address < ActiveRecord::Base
  end

  class Tenant < ActiveRecord::Base
  end

  class Lease < ActiveRecord::Base
    belongs_to :tenant
  end

  class Tag < ActiveRecord::Base
  end

  class Property < ActiveRecord::Base
    belongs_to :landlord
    belongs_to :manager, class_name: 'Landlord'
    has_many :addresses
    has_many :verified_addresses, -> { where(verified: true) }, class_name: 'Address'
    has_many :leases
    has_many :tenants, through: :leases
    has_and_belongs_to_many :tags, join_table: 'properties_tags'
    has_many :neighbours, through: :landlord, source: :properties
    has_and_belongs_to_many :featured_tags, -> { where(featured: true) }, class_name: 'Tag', join_table: 'properties_tags'
  end

  # By landlord: one and three (Alice), then two (Zed). By manager: two
  # and three (Alice), then one (Zed). one and two tie on their smallest
  # address, but two has the larger verified one. Alice's child is Zara,
  # Zed's is Aaron. three has no addresses, tenants or tags.
  fixtures do
    alice = Landlord.create!(name: 'Alice')
    zed = Landlord.create!(name: 'Zed')
    Landlord.create!(name: 'Zara', parent_id: alice.id)
    Landlord.create!(name: 'Aaron', parent_id: zed.id)

    one = Property.create!(name: 'one', landlord: alice, manager: zed)
    two = Property.create!(name: 'two', landlord: zed, manager: alice)
    three = Property.create!(name: 'three', landlord: alice, manager: alice)

    Address.create!(property_id: one.id, name: 'a', verified: true)
    Address.create!(property_id: one.id, name: 'z', verified: false)
    Address.create!(property_id: two.id, name: 'a', verified: false)
    Address.create!(property_id: two.id, name: 'm', verified: true)

    mall = Tenant.create!(name: 'Mall')
    Lease.create!(property_id: one.id, tenant: mall)
    Lease.create!(property_id: one.id, tenant: Tenant.create!(name: 'Zoo'))
    Lease.create!(property_id: two.id, tenant: mall)
    Lease.create!(property_id: two.id, tenant: Tenant.create!(name: 'Apex'))

    one.tags = [Tag.create!(name: 'Apex', featured: false), Tag.create!(name: 'Zoo', featured: true)]
    two.tags = [Tag.create!(name: 'Mall', featured: true)]
  end

  test '::joins(:belongs_to_relationship).sort(:other_belongs_to_relationship_to_the_same_table => :column)' do
    query = Property.joins(:landlord).sort(manager: {name: :asc}, name: :asc)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "landlords" ON "landlords"."id" = "properties"."landlord_id"
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") ASC, "properties"."name" ASC
    SQL

    assert_equal ['three', 'two', 'one'], query.map(&:name)
  end

  test '::sort(:belongs_to_relationship => :column, :other_belongs_to_relationship_to_the_same_table => :column)' do
    query = Property.sort(landlord: {name: :asc}, manager: {name: :desc})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."landlord_id") ASC,
      (SELECT MAX("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") DESC
    SQL

    assert_equal ['one', 'three', 'two'], query.map(&:name)
  end

  # The two sorts' ORDER BY entries differ only in their correlation, so
  # neither is deduplicated as the other.
  test '::sort(:belongs_to_relationship => :column).sort(:other_belongs_to_relationship_to_the_same_table => :column)' do
    query = Property.sort(manager: :name).sort(landlord: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") ASC,
      (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."landlord_id") ASC
    SQL

    assert_equal ['three', 'two', 'one'], query.map(&:name)
  end

  # Joins added after the sort don't change it.
  test '::sort(:belongs_to_relationship => :column).joins(:other_belongs_to_relationship_to_the_same_table)' do
    query = Property.sort(manager: {name: :desc}, name: :asc).joins(:landlord)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "landlords" ON "landlords"."id" = "properties"."landlord_id"
      ORDER BY (SELECT MAX("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") DESC, "properties"."name" ASC
    SQL

    assert_equal ['one', 'three', 'two'], query.map(&:name)
    assert_equal ['two', 'three', 'one'], query.reverse_order.map(&:name)
  end

  # A string join of the same table doesn't change the sort.
  test '::joins("...").sort(:belongs_to_relationship => :column) with the table already joined by a string' do
    query = Property.joins('INNER JOIN landlords ON landlords.id = properties.manager_id').sort(landlord: :name, name: :desc)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN landlords ON landlords.id = properties.manager_id
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."landlord_id") ASC, "properties"."name" DESC
    SQL

    assert_equal ['three', 'one', 'two'], query.map(&:name)
  end

  # The sort doesn't use the caller's join of the association, which may
  # be filtered.
  test '::joins(:belongs_to_relationship).sort(:belongs_to_relationship => :column).sort(...)' do
    query = Property.joins(:manager).sort(manager: :name).sort(manager: {name: :desc}, name: :asc)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "landlords" ON "landlords"."id" = "properties"."manager_id"
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") ASC,
      (SELECT MAX("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") DESC, "properties"."name" ASC
    SQL

    assert_equal ['three', 'two', 'one'], query.map(&:name)
  end

  test '::sort(:has_many_relationship => :column, :scoped_has_many_relationship_to_the_same_table => :column)' do
    query = Property.sort(addresses: {name: :asc}, verified_addresses: {name: :desc})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("addresses"."name") FROM "addresses"
        WHERE "addresses"."property_id" = "properties"."id") ASC,
      (SELECT MAX("addresses"."name") FROM "addresses"
        WHERE "addresses"."verified" = TRUE AND "addresses"."property_id" = "properties"."id") DESC
    SQL

    assert_equal ['two', 'one', 'three'], query.map(&:name)
  end

  test '::sort(:self_referential_has_many_relationship => :column)' do
    query = Landlord.where(parent_id: nil).sort(children: :name)

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      WHERE "landlords"."parent_id" IS NULL
      ORDER BY (SELECT MIN("children_landlords"."name") FROM "landlords" "children_landlords"
        WHERE "children_landlords"."parent_id" = "landlords"."id") ASC
    SQL

    assert_equal ['Zed', 'Alice'], query.map(&:name)
  end

  # The caller's join is filtered to one tenant; the sort still sees all
  # of each property's tenants through its own subquery.
  test '::joins(:through => :target).where(...).sort(:has_many_through_relationship => :column)' do
    query = Property.joins(leases: :tenant).where(tenants: {name: 'Mall'}).sort(tenants: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "leases" ON "leases"."property_id" = "properties"."id"
      INNER JOIN "tenants" ON "tenants"."id" = "leases"."tenant_id"
      WHERE "tenants"."name" = 'Mall'
      ORDER BY (SELECT MIN("tenants"."name") FROM "leases"
        INNER JOIN "tenants" ON "tenants"."id" = "leases"."tenant_id"
        WHERE "leases"."property_id" = "properties"."id") ASC
    SQL

    assert_equal ['two', 'one'], query.map(&:name)
  end

  test '::sort(:habtm_relationship => :column, :scoped_habtm_relationship_to_the_same_table => :column)' do
    query = Property.sort(tags: {name: :asc}, featured_tags: {name: {desc: :nulls_last}})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("tags"."name") FROM "properties_tags"
        INNER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
        WHERE "properties_tags"."property_id" = "properties"."id") ASC,
      (SELECT MAX("tags"."name") FROM "properties_tags"
        INNER JOIN "tags" ON "tags"."featured" = TRUE AND "tags"."id" = "properties_tags"."tag_id"
        WHERE "properties_tags"."property_id" = "properties"."id") DESC NULLS LAST
    SQL

    assert_equal ['one', 'two', 'three'], query.map(&:name)
    assert_equal ['two', 'one', 'three'], Property.sort(featured_tags: {name: :asc}, tags: :name).map(&:name)
  end

  # A self-referential :through chain passes back through the sorted
  # model's table, which the subquery aliases so its correlation still
  # names the outer row.
  test '::sort(:has_many_through_relationship_back_to_the_same_table => :column)' do
    query = Property.where(name: ['one', 'two']).sort(neighbours: {name: :desc}, name: :asc)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      WHERE "properties"."name" IN ('one', 'two')
      ORDER BY (SELECT MAX("neighbours_properties"."name") FROM "landlords"
        INNER JOIN "properties" "neighbours_properties" ON "neighbours_properties"."landlord_id" = "landlords"."id"
        WHERE "landlords"."id" = "properties"."landlord_id") DESC, "properties"."name" ASC
    SQL

    # one's landlord (Alice) also has three; two's (Zed) only two.
    assert_equal ['two', 'one'], query.map(&:name)
    assert_equal ['one', 'two'], Property.where(name: ['one', 'two']).sort(neighbours: {name: :asc}, name: :asc).map(&:name)
  end

  # The sort adds nothing to the relation's joins, so removing them leaves
  # it in place.
  test '::sort(:relationship => :column).unscope(:left_outer_joins) keeps the sort' do
    query = Property.left_outer_joins(:landlord).sort(manager: :name).unscope(:left_outer_joins)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") ASC
    SQL
  end

  # The sort's order is self-contained, so it can be copied onto another
  # relation, even one joining the same table, and still orders by the
  # association it was given.
  test '::order(*::sort(:relationship => :column).order_values) orders by the association' do
    query = Property.joins(:landlord).order(*Property.sort(manager: :name).order_values, :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "landlords" ON "landlords"."id" = "properties"."landlord_id"
      ORDER BY (SELECT MIN("landlords"."name") FROM "landlords"
        WHERE "landlords"."id" = "properties"."manager_id") ASC, "properties"."name" ASC
    SQL

    assert_equal ['three', 'two', 'one'], query.map(&:name)
  end

end
