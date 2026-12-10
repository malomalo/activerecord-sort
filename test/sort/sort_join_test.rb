require 'test_helper'

# A relation sort adds its own LEFT OUTER JOIN of the association, kept out
# of the relation's joins_values and left_outer_joins_values. Code that
# inspects a relation's joins sees only the ones the caller asked for, and
# the sort aggregates over every associated row even when the caller joined
# (and filtered) the same association.
class SortJoinTest < ActiveSupport::TestCase

  schema do
    create_table "addresses", force: :cascade do |t|
      t.integer  "name"
      t.integer  "property_id"
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "tags", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "properties_tags", id: false, force: :cascade do |t|
      t.integer  "property_id"
      t.integer  "tag_id"
    end
  end

  class Address < ActiveRecord::Base
  end

  class Tag < ActiveRecord::Base
  end

  class Property < ActiveRecord::Base
    has_many :addresses
    has_and_belongs_to_many :tags, join_table: 'properties_tags'
  end

  # Over all their addresses, a (1) sorts before b (5). Over only the
  # addresses named 5 or 9, b (5) sorts before a (9). Likewise for tags:
  # over all of them a (Apex) before b (Mall); over only Mall and Zoo, b
  # (Mall) before a (Zoo). c has no addresses or tags.
  fixtures do
    a = Property.create!(name: 'a')
    Address.create!(property_id: a.id, name: 1)
    Address.create!(property_id: a.id, name: 9)
    b = Property.create!(name: 'b')
    Address.create!(property_id: b.id, name: 5)
    Property.create!(name: 'c')

    a.tags = [Tag.create!(name: 'Apex'), Tag.create!(name: 'Zoo')]
    b.tags = [Tag.create!(name: 'Mall')]
  end

  test '::sort(:has_many_relationship => :column) keeps its join out of joins_values and left_outer_joins_values' do
    query = Property.sort(addresses: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("addresses"."name") ASC
    SQL

    assert_equal [], query.joins_values
    assert_equal [], query.left_outer_joins_values
    assert_equal [:addresses], query.sort_joins_values
    assert_equal ['a', 'b', 'c'], query.map(&:name)
  end

  test '::joins(:has_many_relationship).sort(...) keeps the caller\'s join as the only one in joins_values' do
    query = Property.joins(:addresses).left_outer_joins(:tags).sort(addresses: :name, tags: :name)

    assert_equal [:addresses], query.joins_values
    assert_equal [:tags], query.left_outer_joins_values
    assert_equal [:addresses, :tags], query.sort_joins_values
  end

  # The caller's INNER JOIN still decides which records are returned; the
  # sort's own join ranks them by all their addresses, not just the ones
  # the caller's condition matched.
  test '::joins(:has_many_relationship).where(...).sort(:has_many_relationship => :column) sorts over every associated row' do
    query = Property.joins(:addresses).where(addresses: {name: [5, 9]}).sort(addresses: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "addresses" "addresses_properties" ON "addresses_properties"."property_id" = "properties"."id"
      WHERE "addresses"."name" IN (5, 9)
      GROUP BY "properties"."id"
      ORDER BY MIN("addresses_properties"."name") ASC
    SQL

    assert_equal ['a', 'b'], query.map(&:name)
    assert_equal 2, query.count
    assert_equal 2, query.ids.size
  end

  test '::left_outer_joins(:has_many_relationship).where(...).sort(:has_many_relationship => :column) sorts over every associated row' do
    query = Property.left_outer_joins(:addresses).where(addresses: {name: [5, 9]}).sort(addresses: {name: :asc})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "addresses" "addresses_properties" ON "addresses_properties"."property_id" = "properties"."id"
      WHERE "addresses"."name" IN (5, 9)
      GROUP BY "properties"."id"
      ORDER BY MIN("addresses_properties"."name") ASC
    SQL

    assert_equal ['a', 'b'], query.map(&:name)
    assert_equal 2, query.count
  end

  test '::joins(:habtm_relationship).where(...).sort(:habtm_relationship => :column) sorts over every associated row' do
    query = Property.joins(:tags).where(tags: {name: ['Mall', 'Zoo']}).sort(tags: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      INNER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      LEFT OUTER JOIN "properties_tags" "sortjointest_properties_tags_properties_join" ON "sortjointest_properties_tags_properties_join"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "tags_properties" ON "tags_properties"."id" = "sortjointest_properties_tags_properties_join"."tag_id"
      WHERE "tags"."name" IN ('Mall', 'Zoo')
      GROUP BY "properties"."id"
      ORDER BY MIN("tags_properties"."name") ASC
    SQL

    assert_equal ['a', 'b'], query.map(&:name)
    assert_equal 2, query.count
  end

  test '::sort(:has_many_relationship => :column) keeps its join through chaining' do
    query = Property.sort(addresses: :name).where(name: ['a', 'b', 'c']).limit(10).reverse_order

    assert_equal [:addresses], query.sort_joins_values
    assert_equal [:addresses], query.except(:order).sort_joins_values
    assert_equal ['c', 'b', 'a'], query.map(&:name)
    assert_equal 3, query.count
  end

  test '::merge(::sort(:has_many_relationship => :column)) keeps the sort\'s join' do
    query = Property.where(name: ['a', 'b']).merge(Property.sort(addresses: {name: :desc}))

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      WHERE "properties"."name" IN ('a', 'b')
      GROUP BY "properties"."id"
      ORDER BY MAX("addresses"."name") DESC
    SQL

    assert_equal [], query.left_outer_joins_values
    assert_equal [:addresses], query.sort_joins_values
    assert_equal ['a', 'b'], query.map(&:name)
    assert_equal 2, query.count
  end

  test '::joins(:has_many_relationship).where(...).merge(::sort(:has_many_relationship => :column)) sorts over every associated row' do
    query = Property.joins(:addresses).where(addresses: {name: [5, 9]}).merge(Property.sort(addresses: :name))

    assert_equal [:addresses], query.joins_values
    assert_equal ['a', 'b'], query.map(&:name)
    assert_equal 2, query.count
  end

end
