require 'test_helper'

# A key under an association that is an association of that association's
# model, rather than a column, sorts through it, to any depth. The path is
# joined step by step, and decides grouping as one association does: a path
# of belongs_to steps (see #sort_join_singular?) orders by the column itself;
# a collection or has_one anywhere in it groups by the primary key and orders
# by MIN/MAX over every row the path reaches.
class NestedSortTest < ActiveSupport::TestCase

  schema do
    create_table "companies", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "landlords", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "company_id"
      t.integer  "parent_id"
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "views"
      t.integer  "landlord_id"
    end

    create_table "accounts", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "views"
      t.integer  "property_id"
      t.integer  "landlord_id"
    end

    create_table "addresses", force: :cascade do |t|
      t.string   "name",                 limit: 255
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
    end

    create_table "properties_tags", id: false, force: :cascade do |t|
      t.integer  "property_id"
      t.integer  "tag_id"
    end

    create_table "comments", force: :cascade do |t|
      t.string   "body",                 limit: 255
      t.string   "subject_type",         limit: 255
      t.integer  "subject_id"
    end
  end

  class Company < ActiveRecord::Base
    has_many :landlords
  end

  class Landlord < ActiveRecord::Base
    belongs_to :company
    belongs_to :parent, class_name: 'Landlord'
    has_many :properties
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

  class Comment < ActiveRecord::Base
    belongs_to :subject, polymorphic: true
  end

  class Property < ActiveRecord::Base
    belongs_to :landlord
    has_one :owner_account, class_name: 'Account'
    has_many :addresses
    has_many :leases
    has_many :tenants, through: :leases
    has_and_belongs_to_many :tags, join_table: 'properties_tags'
    has_many :comments, as: :subject
  end

  class Account < ActiveRecord::Base
    belongs_to :property
    belongs_to :landlord
  end

  # Landlords: Alice (company Zeta), Bob (Acme, parent Alice), Carl (no
  # company, parent Bob).
  #
  # Properties: one (Bob; addresses c, m; tags Apex, Zoo; tenant Zed; a
  # comment), two (Alice; address x; tag Mall; tenants Bee, Yak), three (no
  # landlord, nothing), four (Carl; address d; tenant Kit).
  #
  # Accounts (views): A (1) and F (32) on one, B (2) on two, C (4) on none,
  # D (8) on three, E (16) on four. A's own landlord is Carl, B's Alice,
  # D's Bob.
  fixtures do
    acme = Company.create!(name: 'Acme')
    zeta = Company.create!(name: 'Zeta')

    alice = Landlord.create!(name: 'Alice', company: zeta)
    bob = Landlord.create!(name: 'Bob', company: acme, parent: alice)
    carl = Landlord.create!(name: 'Carl', parent: bob)

    one = Property.create!(name: 'one', views: 10, landlord: bob)
    two = Property.create!(name: 'two', views: 20, landlord: alice)
    three = Property.create!(name: 'three', views: 30)
    four = Property.create!(name: 'four', views: 40, landlord: carl)

    Address.create!(property_id: one.id, name: 'm')
    Address.create!(property_id: one.id, name: 'c')
    Address.create!(property_id: two.id, name: 'x')
    Address.create!(property_id: four.id, name: 'd')

    one.tags = [Tag.create!(name: 'Zoo'), Tag.create!(name: 'Apex')]
    two.tags = [Tag.create!(name: 'Mall')]

    Lease.create!(property_id: one.id, tenant: Tenant.create!(name: 'Zed'))
    Lease.create!(property_id: two.id, tenant: Tenant.create!(name: 'Bee'))
    Lease.create!(property_id: two.id, tenant: Tenant.create!(name: 'Yak'))
    Lease.create!(property_id: four.id, tenant: Tenant.create!(name: 'Kit'))

    Comment.create!(subject: one, body: 'hi')

    Account.create!(name: 'A', views: 1, property: one, landlord: carl)
    Account.create!(name: 'B', views: 2, property: two, landlord: alice)
    Account.create!(name: 'C', views: 4)
    Account.create!(name: 'D', views: 8, property: three, landlord: bob)
    Account.create!(name: 'E', views: 16, property: four)
    Account.create!(name: 'F', views: 32, property: one)
  end

  test '::sort(:belongs_to => {:belongs_to => :column}) orders by the column without grouping' do
    query = Account.sort({property: {landlord: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC, "accounts"."name" ASC
    SQL

    assert_equal [], query.group_values
    assert_equal [{property: :landlord}], query.sort_joins_values
    assert_equal false, query.sorted_by_collection?
    assert_equal ['B', 'A', 'F', 'E', 'C', 'D'], query.map(&:name)
    assert_equal ['D', 'C', 'E', 'F', 'A', 'B'], query.reverse_order.map(&:name)
  end

  test '::sort(:belongs_to => {:belongs_to => {:belongs_to => :column}}) orders by the column without grouping' do
    query = Account.sort({property: {landlord: {company: :name}}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      LEFT OUTER JOIN "companies" "sort_companies" ON "sort_companies"."id" = "sort_landlords"."company_id"
      ORDER BY "sort_companies"."name" ASC, "accounts"."name" ASC
    SQL

    assert_equal [{property: {landlord: :company}}], query.sort_joins_values
    assert_equal ['A', 'F', 'B', 'C', 'D', 'E'], query.map(&:name)
  end

  # The issue's example, and a self-referential chain: the has_one joins
  # accounts again, aliased. A has_one can match several rows (one has A
  # and F), so the path groups and aggregates.
  test '::sort(:belongs_to => {:has_one => :column}) groups and aggregates' do
    query = Account.sort({property: {owner_account: {name: :desc}}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "accounts" "sort_accounts" ON "sort_accounts"."property_id" = "sort_properties"."id"
      GROUP BY "accounts"."id"
      ORDER BY MAX("sort_accounts"."name") DESC, "accounts"."name" ASC
    SQL

    assert_equal true, query.sorted_by_collection?
    assert_equal ['C', 'A', 'F', 'E', 'D', 'B'], query.map(&:name)
  end

  test '::sort(:belongs_to => {:has_many => :column}) groups and aggregates' do
    query = Account.sort({property: {addresses: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      GROUP BY "accounts"."id"
      ORDER BY MIN("sort_addresses"."name") ASC, "accounts"."name" ASC
    SQL

    assert_equal ['A', 'F', 'E', 'B', 'C', 'D'], query.map(&:name)
    assert_equal ['C', 'D', 'B', 'A', 'F', 'E'], Account.sort({property: {addresses: {name: :desc}}}, :name).map(&:name)
  end

  # A collection first and a belongs_to after it: the belongs_to's column
  # is aggregated over every row of the collection.
  test '::sort(:has_many => {:belongs_to => :column}) groups and aggregates' do
    query = Company.sort(landlords: {parent: :name})

    assert_sql(<<-SQL, query)
      SELECT "companies".* FROM "companies"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."company_id" = "companies"."id"
      LEFT OUTER JOIN "landlords" "sort_landlords_2" ON "sort_landlords_2"."id" = "sort_landlords"."parent_id"
      GROUP BY "companies"."id"
      ORDER BY MIN("sort_landlords_2"."name") ASC
    SQL

    assert_equal true, query.sorted_by_collection?
    assert_equal ['Acme', 'Zeta'], query.map(&:name)
    assert_equal ['Zeta', 'Acme'], query.reverse_order.map(&:name)
  end

  test '::sort(:has_many => {:has_many => :column}) groups and aggregates' do
    query = Landlord.sort({properties: {addresses: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."landlord_id" = "landlords"."id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      GROUP BY "landlords"."id"
      ORDER BY MIN("sort_addresses"."name") ASC, "landlords"."name" ASC
    SQL

    assert_equal ['Bob', 'Carl', 'Alice'], query.map(&:name)
    assert_equal ['Alice', 'Bob', 'Carl'], Landlord.sort(properties: {addresses: {name: :desc}}).map(&:name)
  end

  test '::sort(:has_many => {:habtm => :column}) groups and aggregates' do
    query = Landlord.sort({properties: {tags: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."landlord_id" = "landlords"."id"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "sort_properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "landlords"."id"
      ORDER BY MIN("sort_tags"."name") ASC, "landlords"."name" ASC
    SQL

    assert_equal ['Bob', 'Alice', 'Carl'], query.map(&:name)
  end

  test '::sort(:belongs_to => {:has_many_through => :column}) groups and aggregates' do
    query = Account.sort({property: {tenants: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "leases" "sort_leases" ON "sort_leases"."property_id" = "sort_properties"."id"
      LEFT OUTER JOIN "tenants" "sort_tenants" ON "sort_tenants"."id" = "sort_leases"."tenant_id"
      GROUP BY "accounts"."id"
      ORDER BY MIN("sort_tenants"."name") ASC, "accounts"."name" ASC
    SQL

    assert_equal ['B', 'E', 'A', 'F', 'C', 'D'], query.map(&:name)
  end

  test '::sort(:has_many => {:has_many => {:has_many => :column}}) groups and aggregates' do
    query = Company.sort(landlords: {properties: {addresses: :name}})

    assert_sql(<<-SQL, query)
      SELECT "companies".* FROM "companies"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."company_id" = "companies"."id"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."landlord_id" = "sort_landlords"."id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      GROUP BY "companies"."id"
      ORDER BY MIN("sort_addresses"."name") ASC
    SQL

    assert_equal [{landlords: {properties: :addresses}}], query.sort_joins_values
    assert_equal ['Acme', 'Zeta'], query.map(&:name)
    assert_equal ['Zeta', 'Acme'], Company.sort(landlords: {properties: {addresses: {name: :desc}}}).map(&:name)
  end

  # Columns and associations side by side share the association's join.
  test '::sort(:belongs_to => {:column => :asc, :belongs_to => {:column => :desc}})' do
    query = Account.sort({property: {name: :asc, landlord: {name: :desc}}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_properties"."name" ASC, "sort_landlords"."name" DESC, "accounts"."name" ASC
    SQL

    assert_equal [{property: :landlord}], query.sort_joins_values
    assert_equal ['E', 'A', 'F', 'D', 'B', 'C'], query.map(&:name)
  end

  # A collection beside the column groups the query, so the singular
  # column is aggregated too.
  test '::sort(:belongs_to => {:column => :desc, :has_many => :column})' do
    query = Account.sort({property: {views: :desc, addresses: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      GROUP BY "accounts"."id"
      ORDER BY MAX("sort_properties"."views") DESC, MIN("sort_addresses"."name") ASC, "accounts"."name" ASC
    SQL

    assert_equal ['C', 'E', 'D', 'B', 'A', 'F'], query.map(&:name)
  end

  # A sort by a path's first association and a later sort through it share
  # the join, in either order.
  test '::sort(:belongs_to => :column).sort(:belongs_to => {:belongs_to => :column}) shares the join' do
    query = Account.sort(property: :name).sort(property: {landlord: :name})

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_properties"."name" ASC, "sort_landlords"."name" ASC
    SQL

    assert_sql(<<-SQL, Account.sort(property: {landlord: :name}).sort(property: :name))
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC, "sort_properties"."name" ASC
    SQL
  end

  # The same association (Landlord#company) reached through two paths is
  # two joins, and each column orders by its own path's join, whichever is
  # aliased.
  test '::sort(:belongs_to => {:belongs_to => :column}, :belongs_to => :column) with both paths ending in the same association' do
    query = Landlord.sort(parent: {company: :name}, company: :name)

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "landlords"."parent_id"
      LEFT OUTER JOIN "companies" "sort_companies" ON "sort_companies"."id" = "sort_landlords"."company_id"
      LEFT OUTER JOIN "companies" "sort_companies_2" ON "sort_companies_2"."id" = "landlords"."company_id"
      ORDER BY "sort_companies"."name" ASC, "sort_companies_2"."name" ASC
    SQL

    assert_equal ['Carl', 'Bob', 'Alice'], query.map(&:name)

    query = Landlord.sort(company: :name, parent: {company: :name})

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "companies" "sort_companies" ON "sort_companies"."id" = "landlords"."company_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "landlords"."parent_id"
      LEFT OUTER JOIN "companies" "sort_companies_2" ON "sort_companies_2"."id" = "sort_landlords"."company_id"
      ORDER BY "sort_companies"."name" ASC, "sort_companies_2"."name" ASC
    SQL

    assert_equal ['Bob', 'Alice', 'Carl'], query.map(&:name)
  end

  # Two different associations (Account#landlord, Property#landlord) to
  # the same table.
  test '::sort(:belongs_to => :column, :belongs_to => {:belongs_to => :column}) with both paths ending in the same table' do
    query = Account.sort({landlord: {name: :desc}, property: {landlord: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "accounts"."landlord_id"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords_2" ON "sort_landlords_2"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_landlords"."name" DESC, "sort_landlords_2"."name" ASC, "accounts"."name" ASC
    SQL

    assert_equal ['F', 'E', 'C', 'A', 'D', 'B'], query.map(&:name)
  end

  test '::sort(:self_referential_belongs_to => {:self_referential_belongs_to => :column})' do
    query = Landlord.sort({parent: {parent: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "landlords"."parent_id"
      LEFT OUTER JOIN "landlords" "sort_landlords_2" ON "sort_landlords_2"."id" = "sort_landlords"."parent_id"
      ORDER BY "sort_landlords_2"."name" ASC, "landlords"."name" ASC
    SQL

    assert_equal ['Carl', 'Alice', 'Bob'], query.map(&:name)
  end

  # The caller's join of the same path is filtered; the sort's own,
  # aliased, join still ranks each landlord by every address (Bob by c,
  # not m).
  test '::joins(:has_many => :has_many).where(...).sort(:has_many => {:has_many => :column}) sorts over every row' do
    query = Landlord.joins(properties: :addresses).where(addresses: {name: ['m', 'd', 'x']}).sort(properties: {addresses: :name})

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      INNER JOIN "properties" ON "properties"."landlord_id" = "landlords"."id"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."landlord_id" = "landlords"."id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      WHERE "addresses"."name" IN ('m', 'd', 'x')
      GROUP BY "landlords"."id"
      ORDER BY MIN("sort_addresses"."name") ASC
    SQL

    assert_equal [{properties: :addresses}], query.joins_values
    assert_equal ['Bob', 'Carl', 'Alice'], query.map(&:name)
    assert_equal 3, query.count
  end

  test '::joins(:belongs_to => :belongs_to).where(...).sort(:belongs_to => {:belongs_to => :column})' do
    query = Account.joins(property: :landlord).where(landlords: {name: ['Alice', 'Bob']}).sort({property: {landlord: {name: :desc}}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      INNER JOIN "properties" ON "properties"."id" = "accounts"."property_id"
      INNER JOIN "landlords" ON "landlords"."id" = "properties"."landlord_id"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      WHERE "landlords"."name" IN ('Alice', 'Bob')
      ORDER BY "sort_landlords"."name" DESC, "accounts"."name" ASC
    SQL

    assert_equal ['A', 'F', 'B'], query.map(&:name)
  end

  test '::eager_load(:belongs_to => :belongs_to).sort(:belongs_to => {:belongs_to => :column})' do
    query = Account.eager_load(property: :landlord).sort({property: {landlord: :name}}, :name)

    assert_match(/LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"\."id" = "sort_properties"\."landlord_id" ORDER BY "sort_landlords"\."name" ASC, "accounts"\."name" ASC\z/, query.to_sql)
    records = query.to_a
    assert_equal ['B', 'A', 'F', 'E', 'C', 'D'], records.map(&:name)
    assert_equal ['Alice', 'Bob', 'Bob', 'Carl', nil, nil], records.map { |a| a.property&.landlord&.name }
    assert_equal ['B', 'A', 'F', 'E', 'C', 'D'], Account.includes(property: :landlord).sort({property: {landlord: :name}}, :name).map(&:name)
  end

  # A DISTINCT relation sorted through belongs_to steps only is grouped,
  # as for one level, and the DISTINCT dropped.
  test '::sort(:belongs_to => {:belongs_to => :column}).distinct groups instead' do
    query = Account.joins(property: :addresses).distinct.sort({property: {landlord: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      INNER JOIN "properties" ON "properties"."id" = "accounts"."property_id"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      GROUP BY "accounts"."id"
      ORDER BY MIN("sort_landlords"."name") ASC, "accounts"."name" ASC
    SQL

    assert_equal ['B', 'A', 'F', 'E'], query.map(&:name)
    assert_equal 4, query.count
    assert_equal 2, query.limit(2).offset(1).count
    assert_equal 33, query.limit(2).offset(1).sum(:views)
  end

  test '::sort(:belongs_to => {:has_many => :column}).distinct drops the DISTINCT' do
    query = Account.sort({property: {addresses: :name}}, :name).distinct

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      GROUP BY "accounts"."id"
      ORDER BY MIN("sort_addresses"."name") ASC, "accounts"."name" ASC
    SQL

    assert_equal ['A', 'F', 'E', 'B', 'C', 'D'], query.map(&:name)
    assert_equal 6, query.count
  end

  # A sort never adds or removes records, so calculations match the
  # relation without it, and a page's cover the page's records.
  test '::sort(:belongs_to => {:belongs_to => :column}) calculations' do
    query = Account.sort({property: {landlord: :name}}, :name)

    assert_equal Account.count, query.count
    assert_equal 6, query.count
    assert_equal 63, query.sum(:views)
    assert_equal ['A', 'F'], query.limit(2).offset(1).map(&:name)
    assert_equal 2, query.limit(2).offset(1).count
    assert_equal 33, query.limit(2).offset(1).sum(:views)
    assert_equal 2, query.offset(4).count
    assert_equal 12, query.offset(4).sum(:views)
  end

  test '::sort(:belongs_to => {:has_many => :column}) calculations' do
    query = Account.sort({property: {addresses: :name}}, :name)

    assert_equal Account.count, query.count
    assert_equal 6, query.count
    assert_equal 63, query.sum(:views)
    assert_equal ['F', 'E'], query.limit(2).offset(1).map(&:name)
    assert_equal 2, query.limit(2).offset(1).count
    assert_equal 48, query.limit(2).offset(1).sum(:views)
    assert_equal 2, query.offset(4).count
    assert_equal 12, query.offset(4).sum(:views)
    assert_equal 6, query.async_count.value
  end

  test '::sort(:has_many => {:has_many => :column}) calculations' do
    query = Landlord.sort(properties: {addresses: :name})

    assert_equal 3, query.count
    assert_equal 1, query.limit(1).offset(2).count
    assert_equal ['Alice'], query.limit(1).offset(2).map(&:name)
  end

  test '::where(...).merge(::sort(:belongs_to => {:has_many => :column}))' do
    query = Account.where(name: ['A', 'B', 'C']).merge(Account.sort(property: {addresses: {name: :desc}}))

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      WHERE "accounts"."name" IN ('A', 'B', 'C')
      GROUP BY "accounts"."id"
      ORDER BY MAX("sort_addresses"."name") DESC
    SQL

    assert_equal [{property: :addresses}], query.sort_joins_values
    assert_equal ['C', 'B', 'A'], query.map(&:name)
  end

  test '::sort(...).resort(:belongs_to => {:belongs_to => :column})' do
    query = Account.sort(:views).resort({property: {landlord: :name}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC, "accounts"."name" ASC
    SQL

    assert_equal ['B', 'A', 'F', 'E', 'C', 'D'], query.map(&:name)
  end

  test '::sort(:belongs_to => {:belongs_to => :column}).unscope(:left_outer_joins) keeps the sort\'s joins' do
    query = Account.left_outer_joins(:landlord).sort(property: {landlord: :name}).unscope(:left_outer_joins)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC
    SQL
  end

  # A polymorphic has_many (as:) is a step like any other.
  test '::sort(:has_many => {:polymorphic_has_many => :column})' do
    query = Landlord.sort({properties: {comments: :body}}, :name)

    assert_sql(<<-SQL, query)
      SELECT "landlords".* FROM "landlords"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."landlord_id" = "landlords"."id"
      LEFT OUTER JOIN "comments" "sort_comments" ON "sort_comments"."subject_type" = 'NestedSortTest::Property' AND "sort_comments"."subject_id" = "sort_properties"."id"
      GROUP BY "landlords"."id"
      ORDER BY MIN("sort_comments"."body") ASC, "landlords"."name" ASC
    SQL

    assert_equal ['Bob', 'Alice', 'Carl'], query.map(&:name)
  end

  # A polymorphic belongs_to has no single table to join, at any depth,
  # and raises as it does one level deep.
  test '::sort(:has_many => {:has_many => {:polymorphic_belongs_to => :column}}) raises' do
    error = assert_raises(ArgumentError) { Comment.sort(subject: :name) }
    assert_raises(error.class) { Landlord.sort(properties: {comments: {subject: :name}}) }
    assert_raises(error.class) { Landlord.sort(properties: {comments: {subject: {landlord: :name}}}) }
  end

  test '::sort(...) with an unknown key at any depth raises InvalidSort' do
    error = assert_raises(ActiveRecord::Sort::InvalidSort) { Account.sort(property: {nope: :asc}) }
    assert_equal 'Unknown column or association nope on NestedSortTest::Property', error.message

    error = assert_raises(ActiveRecord::Sort::InvalidSort) { Account.sort(property: {landlord: {company: {nope: :desc}}}) }
    assert_equal 'Unknown column or association nope on NestedSortTest::Company', error.message

    error = assert_raises(ActiveRecord::Sort::InvalidSort) { Account.sort(property: {landlord: {name: :sideways}}) }
    assert_equal 'Unknown ordering sideways', error.message

    assert_raises(ActiveRecord::Sort::InvalidSort) { Account.sort(property: {landlord: {nil => :asc}}) }
    assert_raises(ActiveRecord::Sort::InvalidSort) { Account.sort(property: {landlord: {123 => :asc}}) }
  end

  # Returns the block's result and the SQL of the queries it ran.
  def queries
    sqls = []
    subscriber = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
      sqls << payload[:sql].gsub(/\s+/, ' ').strip unless %w[SCHEMA TRANSACTION].include?(payload[:name])
    end
    result = yield
    [result, sqls]
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  # A count of a relation sorted through a collection, anywhere in the
  # path, is counted without the sort's joins, GROUP BY and order, as for
  # one level.
  test '::sort(:belongs_to => {:has_many => :column}).count counts without the sort' do
    [
      [6, Account.sort(property: {addresses: :name}), 'SELECT COUNT(*) FROM "accounts"'],
      [6, Account.sort(property: {owner_account: :name}), 'SELECT COUNT(*) FROM "accounts"'],
      [6, Account.sort({property: {views: :desc, addresses: :name}}, landlord: :name), 'SELECT COUNT(*) FROM "accounts"'],
      [2, Company.sort(landlords: {parent: :name}), 'SELECT COUNT(*) FROM "companies"'],
      [2, Company.sort(landlords: {properties: {addresses: :name}}), 'SELECT COUNT(*) FROM "companies"']
    ].each do |expected, query, sql|
      count, sqls = queries { query.count }

      assert_equal expected, count
      assert_equal query.to_a.size, count
      assert_equal [sql], sqls
      assert_equal [sql], queries { query.count(:all) }.last
      assert_equal expected, query.async_count.value
    end
  end

  test '::joins(...).sort(:has_many => {:has_many => :column}).count counts distinct records without the sort' do
    query = Landlord.joins(properties: :addresses).where(addresses: {name: ['m', 'd', 'x']}).sort(properties: {addresses: :name})
    count, sqls = queries { query.count }

    assert_equal 3, count
    assert_equal [<<-SQL.strip.gsub(/\s+/, ' ')], sqls
      SELECT COUNT(DISTINCT "landlords"."id") FROM "landlords"
      INNER JOIN "properties" ON "properties"."landlord_id" = "landlords"."id"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      WHERE "addresses"."name" IN ($1, $2, $3)
    SQL
  end

  # resort clears a nested sort completely: its order, every join of its
  # path, and its GROUP BY.
  test '::sort(:belongs_to => {:has_many => :column}).resort clears the nested sort' do
    query = Account.sort(property: {addresses: :name}).resort(:name)

    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts" ORDER BY "accounts"."name" ASC
    SQL
    assert_equal ['A', 'B', 'C', 'D', 'E', 'F'], query.map(&:name)
    assert_empty query.sort_joins_values
    assert_not query.sort_group_value
    assert_not query.sorted_by_collection?

    query = Company.sort(landlords: {properties: {addresses: :name}}).resort
    assert_sql('SELECT "companies".* FROM "companies"', query)
    assert_empty query.sort_joins_values
    assert_not query.sort_group_value

    query = Account.sort(property: {addresses: :name}).resort(property: {landlord: :name})
    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "sort_properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC
    SQL
    assert_equal [{property: :landlord}], query.sort_joins_values
    assert_not query.sort_group_value
  end

  # A calculation grouped by the caller is Rails' own on the relation
  # without a nested collection sort, which it recognises at any depth,
  # including a singular column aggregated beside the collection.
  test '::sort(:belongs_to => {:has_many => :column}).group(...) calculates without the sort' do
    [
      [Account.sort(property: {addresses: :name}).group(:name), Account.group(:name)],
      [Account.sort(property: {addresses: {name: :desc}}).group(:property_id), Account.group(:property_id)],
      [Account.sort({property: {views: :desc, addresses: :name}}, :name).group(:name), Account.order(:name).group(:name)],
      [Account.sort(property: {owner_account: :name}).group(:landlord_id), Account.group(:landlord_id)],
      [Company.sort(landlords: {parent: :name}).group(:name), Company.group(:name)],
      [Landlord.sort(properties: {tags: :name}).group(:company_id), Landlord.group(:company_id)]
    ].each do |query, plain|
      [->(r) { r.count }, ->(r) { r.count(:id) }, ->(r) { r.sum(:id) }, ->(r) { r.async_count.value }].each do |calculation|
        expected, expected_sqls = queries { calculation.(plain) }
        result, sqls = queries { calculation.(query) }

        assert_kind_of Hash, result
        assert_equal expected, result, query.to_sql
        assert_equal expected_sqls, sqls, query.to_sql
        assert_no_match(/sort_/, sqls.join)
      end
    end

    counts, sqls = queries { Account.sort(property: {addresses: :name}).group(:name).count }
    assert_equal({'A' => 1, 'B' => 1, 'C' => 1, 'D' => 1, 'E' => 1, 'F' => 1}, counts)
    assert_equal ['SELECT COUNT(*) AS "count_all", "accounts"."name" AS "accounts_name" FROM "accounts" GROUP BY "accounts"."name"'], sqls
  end

  # The tables of a nested sort's path are the sort's own (aliased
  # sort_<table>), so a condition on any of them needs the caller's join.
  test '::sort(:belongs_to => {:has_many => :column}) with a condition on a sorted table needs the caller\'s join' do
    assert_undefined_table { Account.sort(property: {addresses: :name}).where.not(addresses: {id: nil}).to_a }
    assert_undefined_table { Account.sort(property: {addresses: :name}).where.not(addresses: {id: nil}).count }
    assert_undefined_table { Account.sort(property: {addresses: :name}).where.not(addresses: {id: nil}).group(:name).count }
    assert_undefined_table { Account.sort(property: {addresses: :name}).where(properties: {name: 'one'}).to_a }
    assert_undefined_table { Account.sort(property: {landlord: :name}).where(landlords: {name: 'Bob'}).to_a }

    query = Account.left_joins(property: :addresses).sort({property: {addresses: :name}}, :name).where.not(addresses: {id: nil})
    assert_sql(<<-SQL, query)
      SELECT "accounts".* FROM "accounts"
      LEFT OUTER JOIN "properties" ON "properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "accounts"."property_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "sort_properties"."id"
      WHERE "addresses"."id" IS NOT NULL
      GROUP BY "accounts"."id"
      ORDER BY MIN("sort_addresses"."name") ASC, "accounts"."name" ASC
    SQL
    assert_equal ['A', 'F', 'E', 'B'], query.map(&:name)
    assert_equal 4, query.count
    assert_equal Account.left_joins(property: :addresses).where.not(addresses: {id: nil}).group(:name).count,
      Account.left_joins(property: :addresses).sort(property: {addresses: :name}).where.not(addresses: {id: nil}).group(:name).count

    query = Account.left_joins(property: :landlord).sort({property: {landlord: :name}}, :name).where(landlords: {name: 'Bob'})
    assert_equal ['A', 'F'], query.map(&:name)
    assert_equal 2, query.count
  end

end
