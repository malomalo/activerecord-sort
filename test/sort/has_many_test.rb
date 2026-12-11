require 'test_helper'

class HasManySortTest < ActiveSupport::TestCase

  schema do
    create_table "addresses", force: :cascade do |t|
      t.integer  "name"
      t.integer  "property_id"
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end
  end

  class Address < ActiveRecord::Base
    belongs_to :property
  end

  class Property < ActiveRecord::Base
    has_many :addresses
  end

  # multi's addresses are created first, so it has the lowest address ids
  # and the lowest address name; empty has no addresses at all.
  fixtures do
    multi = Property.create!(name: 'multi')
    multi.addresses.create!(name: 2)
    multi.addresses.create!(name: 1)
    single = Property.create!(name: 'single')
    single.addresses.create!(name: 3)
    Property.create!(name: 'empty')
  end

  test '::sort(:has_many_relationship => :column)' do
    query = Property.sort(addresses: :id)

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_addresses"."id") ASC
    SQL

    assert_equal ['multi', 'single', 'empty'], query.map(&:name)
  end

  test '::sort(:has_many_relationship => {:column => :desc})' do
    query = Property.sort(addresses: {id: :desc})

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_addresses"."id") DESC
    SQL

    assert_equal ['empty', 'single', 'multi'], query.map(&:name)
  end

  test '::sort(:has_many_relationship => {:column => {:asc => :nulls_first}})' do
    query = Property.sort(addresses: {id: {asc: :nulls_first}})

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_addresses"."id") ASC NULLS FIRST
    SQL

    assert_equal ['empty', 'multi', 'single'], query.map(&:name)
  end

  test '::sort(:has_many_relationship => {:column => {:desc => :nulls_last}})' do
    query = Property.sort(addresses: {id: {desc: :nulls_last}})

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_addresses"."id") DESC NULLS LAST
    SQL

    assert_equal ['single', 'multi', 'empty'], query.map(&:name)
  end

  test '::sort(:has_many_relationship => :column) returns each record once and keeps records without members' do
    names = Property.sort(addresses: {name: {asc: :nulls_last}}).map(&:name)

    assert_equal names.uniq, names
    assert_equal ['multi', 'single', 'empty'], names
  end

  test '::sort(:has_many_relationship => {:column => :invalid}) raises' do
    assert_raises(ActiveRecord::StatementInvalid) do
      Property.sort(addresses: {id: :invalid})
    end
  end

  test '::sort(:has_many_relationship => nil_column) raises' do
    assert_raises(ActiveRecord::Sort::InvalidSort) do
      Property.sort(addresses: {nil => :asc})
    end
  end

  test '::sort(:has_many_relationship => non_string_column) raises' do
    assert_raises(ActiveRecord::Sort::InvalidSort) do
      Property.sort(addresses: 123)
    end
  end

  test '::sort(:has_many_relationship => {:column => :invalid_nulls}) raises' do
    assert_raises(ActiveRecord::Sort::InvalidSort) do
      Property.sort(addresses: {id: {asc: :nulls_invalid}})
    end
  end

  # A collection filter joins the collection, repeating a record once per
  # matching member, and callers add DISTINCT to remove those repeats. The
  # sort's GROUP BY already does, and Postgres rejects an ORDER BY aggregate
  # under SELECT DISTINCT, so the DISTINCT is dropped.
  test '::sort(:has_many_relationship => {:column => :desc}) on a filtered, distinct relation' do
    query = Property.joins(:addresses).where(addresses: { name: [1, 2, 3] }).sort(addresses: { name: :desc }).distinct

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      WHERE "addresses"."name" IN (1, 2, 3)
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_addresses"."name") DESC
    SQL

    assert_equal ['single', 'multi'], query.map(&:name)
    assert_equal 2, query.count
    assert_equal 2, query.ids.size
  end

  test '::sort(:has_many_relationship => {:column => :desc}).distinct keeps records without members' do
    assert_equal ['empty', 'single', 'multi'], Property.sort(addresses: { name: :desc }).distinct.map(&:name)
  end

  test '::sort(:has_many_relationship => :column).select(:id).distinct drops the DISTINCT' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :name).select(:id).distinct.to_sql.gsub(/\s+/, ' '))
      SELECT "properties"."id" FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_addresses"."name") ASC
    SQL

    assert_equal 3, Property.sort(addresses: :name).select(:id).distinct.load.size
    assert_equal 3, Property.sort(addresses: :name).distinct.pluck(:id).size
    assert_equal 3, Property.sort(addresses: :name).select(Property.arel_table[:id]).distinct.load.size
    assert_equal 3, Property.sort(addresses: :name).select('"properties".*').distinct.load.size
  end

  # A DISTINCT applies to the calculated column, not just to the records.
  # multi's two addresses share a property_id. A DISTINCT belongs_to sort
  # groups by the primary key, so these go through the calculation
  # override; the collection-sort test below covers a collection sort.
  test '::sort(:belongs_to_relationship => :column).distinct calculations keep the DISTINCT' do
    sorted = Address.sort(property: :name).distinct

    assert_equal 2, sorted.count(:property_id)
    assert_equal Address.distinct.count(:property_id), sorted.count(:property_id)
    assert_equal Address.distinct.sum(:property_id), sorted.sum(:property_id)
    assert_equal Address.distinct.average(:property_id), sorted.average(:property_id)
    assert_equal 2, sorted.async_count(:property_id).value
    assert_equal 3, sorted.count
  end

  # A DISTINCT ON (arel-extensions) keeps one row per value and must stay.
  # A DISTINCT belongs_to sort groups by the primary key, so this checks
  # only a plain DISTINCT is dropped; the collection-sort test below covers
  # a collection sort.
  test '::sort(:belongs_to_relationship => :column).distinct_on(...).distinct keeps the DISTINCT ON' do
    # Rails versions with their own distinct_on (main, after 8.1) raise on
    # distinct + distinct_on, even while arel-extensions also defines it.
    if ActiveRecord::Relation::MULTI_VALUE_METHODS.include?(:distinct_on)
      skip "Rails' native distinct_on doesn't combine with distinct"
    end

    query = Address.order(:property_id).sort(property: :name).distinct_on(:property_id).distinct

    assert_match(/\ASELECT DISTINCT ON \( "addresses"."property_id" \)/, query.to_sql)
    assert_equal 2, query.load.size
  end

  # A collection sort groups by the primary key, so its calculations go
  # through the override, which must keep the DISTINCT on the calculated
  # column. A second property named single makes the names repeat.
  test '::sort(:has_many_relationship => :column).distinct calculations keep the DISTINCT' do
    Property.create!(name: 'single')
    sorted = Property.sort(addresses: :name).distinct

    assert_equal 3, sorted.count(:name)
    assert_equal Property.distinct.count(:name), sorted.count(:name)
    assert_equal 3, sorted.async_count(:name).value
    assert_equal 4, sorted.count
  end

  # Only a plain DISTINCT is redundant with a collection sort's grouping; a
  # DISTINCT ON keeps one row per value and must stay.
  test '::sort(:has_many_relationship => :column).distinct_on(...).distinct keeps the DISTINCT ON' do
    if ActiveRecord::Relation::MULTI_VALUE_METHODS.include?(:distinct_on)
      skip "Rails' native distinct_on doesn't combine with distinct"
    end

    Property.create!(name: 'single')
    query = Property.order(:name).sort(addresses: :name).distinct_on(:name).distinct

    assert_match(/\ASELECT DISTINCT ON \( "properties"."name" \)/, query.to_sql)
    assert_equal ['empty', 'multi', 'single'], query.map(&:name)
  end

  test '::sort(:has_many_relationship => :column).pluck(:name).distinct raises' do
    assert_raises(ActiveRecord::StatementInvalid) do
      Property.sort(addresses: :name).distinct.pluck(:name)
    end
  end

  test '::sort(:has_many_relationship => {:column => {:asc => nil}})' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: {id: {asc: nil}}).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id" ORDER BY MIN("sort_addresses"."id") ASC
    SQL
  end

end
