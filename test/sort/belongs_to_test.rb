require 'test_helper'

class BelongsToSortTest < ActiveSupport::TestCase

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

  # first is created before second so it has the lower property id;
  # address 3 has no property at all.
  fixtures do
    first  = Property.create!(name: 'first')
    second = Property.create!(name: 'second')
    Address.create!(name: 2, property: first)
    Address.create!(name: 1, property: second)
    Address.create!(name: 3)
  end

  test '::sort(:belongs_to_relationship => {:column => :desc})' do
    query = Address.sort(property: {id: :desc})

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "addresses".* FROM "addresses"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "addresses"."property_id"
      ORDER BY "sort_properties"."id" DESC
    SQL

    assert_equal [3, 1, 2], query.map(&:name)
  end

  test '::sort(:belongs_to_relationship => {:column => :desc}).distinct_on' do
    query = Address.sort(property: {id: :desc}).distinct_on(:id)

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT DISTINCT ON ( "addresses"."id" ) "addresses".* FROM "addresses"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "addresses"."property_id"
      ORDER BY "sort_properties"."id" DESC
    SQL
  end

  test '::sort(:belongs_to_relationship => {:column => :invalid}) raises' do
    assert_raises(ActiveRecord::StatementInvalid) do
      Address.sort(property: {id: :invalid})
    end
  end

  test '::sort(:belongs_to_relationship => :unknown_column) raises' do
    assert_raises(ActiveRecord::StatementInvalid) do
      Address.sort(property: :not_a_column)
    end
  end

  # The sort column lives only in the ORDER BY, and Postgres requires
  # ORDER BY expressions to appear in the select list of a SELECT DISTINCT.
  # A belongs_to sort doesn't group, but Postgres rejects its bare ORDER BY
  # column under SELECT DISTINCT, and a caller's own join may repeat rows
  # the DISTINCT has to remove. So a DISTINCT relation sorted only by
  # singular associations groups by the primary key, as a collection sort
  # does, and the DISTINCT is dropped rather than rejected.
  test '::sort(:belongs_to_relationship => {:column => :desc}).distinct drops the redundant DISTINCT' do
    query = Address.sort(property: {id: :desc}).distinct

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "addresses".* FROM "addresses"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "addresses"."property_id"
      GROUP BY "addresses"."id"
      ORDER BY MAX("sort_properties"."id") DESC
    SQL

    assert_equal [3, 1, 2], query.map(&:name)
    assert_equal 3, query.count
  end

  # The DISTINCT is still doing its job when the caller's own join repeats
  # rows (here every address once per property): grouping by the primary
  # key keeps one row per record, as the DISTINCT would have.
  test '::sort(:belongs_to_relationship => {:column => :desc}).distinct with a join that repeats rows' do
    repeated = Address.joins('INNER JOIN "properties" "every_property" ON TRUE').sort(property: {id: :desc})

    assert_equal [3, 3, 1, 1, 2, 2], repeated.map(&:name)
    assert_equal [3, 1, 2], repeated.distinct.map(&:name)
    assert_equal 3, repeated.distinct.count
  end

  # Aggregates on a page (limit/offset) cover that page's records, as on a
  # collection sort. Rails' own put the LIMIT/OFFSET on the one-row
  # aggregate instead: the page 1 sum would be every address's, and page 2
  # would be 0/nil. The order is addresses 2, 1, 3 (by property name; 3
  # has no property).
  test '::sort(:belongs_to_relationship => :column) aggregates on a page cover the page' do
    sorted = Address.sort(property: :name)

    assert_equal [2, 1, 3], sorted.map(&:name)
    assert_equal 2, sorted.limit(2).count
    assert_equal 3, sorted.limit(2).sum(:name)
    assert_equal 2, sorted.limit(2).maximum(:name)
    assert_equal 1, sorted.limit(2).offset(2).count
    assert_equal 3, sorted.limit(2).offset(2).sum(:name)
    assert_equal 3, sorted.limit(2).offset(2).minimum(:name)
    assert_equal 2, sorted.offset(1).count
    assert_equal 4, sorted.offset(1).sum(:name)
    assert_equal 2, sorted.offset(1).average(:name)
  end

  # The same on a DISTINCT relation, where count(:col) on a page also
  # needs the override (Rails' own count subquery keeps the DISTINCT and
  # the aggregated ORDER BY, which PostgreSQL rejects).
  test '::sort(:belongs_to_relationship => :column).distinct aggregates on a page cover the page' do
    sorted = Address.joins('INNER JOIN "properties" "every_property" ON TRUE').sort(property: :name).distinct

    assert_equal 2, sorted.limit(2).count
    assert_equal 2, sorted.limit(2).count(:property_id)
    assert_equal 3, sorted.limit(2).sum(:name)
    assert_equal 1, sorted.limit(2).offset(2).count
    assert_equal 3, sorted.limit(2).offset(2).sum(:name)
    assert_equal 4, sorted.offset(1).sum(:name)
  end

  # Calculations on a DISTINCT singular sort apply the DISTINCT to the
  # calculated column. property_id is 1, 2 and NULL.
  test '::sort(:belongs_to_relationship => :column).distinct calculations keep the DISTINCT' do
    sorted = Address.joins('INNER JOIN "properties" "every_property" ON TRUE').sort(property: :name).distinct

    assert_equal Address.distinct.count(:property_id), sorted.count(:property_id)
    assert_equal Address.distinct.sum(:property_id), sorted.sum(:property_id)
    assert_equal 2, sorted.async_count(:property_id).value
  end

  # The same with a select list that leaves the primary key out.
  test '::sort(:belongs_to_relationship => {:column => :desc}).select(:name).distinct raises' do
    assert_raises(ActiveRecord::StatementInvalid) do
      Address.sort(property: {id: :desc}).select(:name).distinct.load
    end
  end

  # The sort column lives only in the ORDER BY, never the select list, so
  # it can't overwrite a same-named attribute on the base record — here
  # the primary key.
  test '::sort(:belongs_to_relationship => :column) does not clobber a same-named attribute on the base record' do
    query = Address.sort(property: {id: {asc: :nulls_last}})

    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
      SELECT "addresses".* FROM "addresses"
      LEFT OUTER JOIN "properties" "sort_properties" ON "sort_properties"."id" = "addresses"."property_id"
      ORDER BY "sort_properties"."id" ASC NULLS LAST
    SQL

    assert_equal [2, 1, 3], query.map(&:name)
  end

  # test 'SunstoneRecord::sort(:belongs_to_relationship => {:column => :desc})' do
  #   webmock(:get, "/points", limit: 1, order: [{lines: {id: :desc}}]).to_return({
  #     body: [{id: 42}].to_json
  #   })

  #   assert_equal 42, Point.sort(:line => {:id => :desc}).first.id
  # end

end
