require 'test_helper'

class ResortTest < ActiveSupport::TestCase

  schema do
    create_table "addresses", force: :cascade do |t|
      t.string   "name"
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
    has_many :addresses, -> { order(:name) }
  end

  test '#resort replaces an existing order' do
    assert_equal('SELECT "properties".* FROM "properties" ORDER BY "properties"."id" ASC', Property.order(:name).resort(:id).to_sql.gsub(/\s+/, ' '))
  end

  test '#sort adds to an existing order' do
    assert_equal('SELECT "properties".* FROM "properties" ORDER BY "properties"."name" ASC, "properties"."id" ASC', Property.order(:name).sort(:id).to_sql.gsub(/\s+/, ' '))
  end

  test '::resort(:column => :desc)' do
    assert_equal('SELECT "properties".* FROM "properties" ORDER BY "properties"."id" DESC', Property.resort(id: :desc).to_sql.gsub(/\s+/, ' '))
  end

  test '#resort replaces the order of an association scope' do
    property = Property.create!(name: 'a')
    b = property.addresses.create!(name: 'b')
    a = property.addresses.create!(name: 'a')

    assert_equal [a, b], property.addresses.to_a
    assert_equal [b, a], property.addresses.resort(:id).to_a
    assert_no_match(/"addresses"\."name"/, property.addresses.resort(:id).to_sql)
  end

  test '#resort with a relation replaces an existing order' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.order(:name).resort(addresses: :id).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_addresses"."id") ASC
    SQL
  end

  test '#resort with no ordering removes the order' do
    assert_equal('SELECT "properties".* FROM "properties"', Property.order(:name).resort.to_sql)
    assert_equal('SELECT "properties".* FROM "properties"', Property.order(:name).resort(nil).to_sql)
    assert_equal('SELECT "properties".* FROM "properties"', Property.order(:name).resort([]).to_sql)
  end

  test '#reorder clears an earlier sort, as #resort does' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :id).reorder(:name).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties" ORDER BY "properties"."name" ASC
    SQL
    assert_equal('SELECT "properties".* FROM "properties"', Property.sort(addresses: :id).reorder(nil).to_sql)
  end

  test '#sort after #reorder adds its joins back' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :id).reorder(:name).sort(addresses: :name).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY "properties"."name" ASC, MIN("sort_addresses"."name") ASC
    SQL
  end

  test '#unscope(:order) clears the sort' do
    assert_equal('SELECT "properties".* FROM "properties"', Property.sort(addresses: :id).unscope(:order).to_sql)
    assert_equal('SELECT "properties".* FROM "properties"', Property.sort(addresses: :id).unscope(:order, :select).to_sql)
  end

  test '#unscope of anything but the order keeps the sort' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :id).unscope(:select).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_addresses"."id") ASC
    SQL
  end

  test '#reorder and #unscope(:order) keep the caller\'s own joins and group' do
    expected = <<-SQL.strip.gsub(/\s+/, ' ')
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."name"
    SQL
    relation = Property.left_joins(:addresses).group(:name).sort(addresses: :id)

    assert_equal expected, relation.reorder(nil).to_sql.gsub(/\s+/, ' ')
    assert_equal expected, relation.unscope(:order).to_sql.gsub(/\s+/, ' ')
  end

  test 'merging a relation that reorders or unscopes the order clears the sort' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :id).merge(Property.reorder(:name)).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties" ORDER BY "properties"."name" ASC
    SQL
    assert_equal('SELECT "properties".* FROM "properties"', Property.sort(addresses: :id).merge(Property.unscope(:order)).to_sql)
  end

  test 'merging a relation that resorts replaces the sort with its own' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :id).merge(Property.resort(addresses: :name)).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_addresses"."name") ASC
    SQL
  end

  test '#except(:order) drops only the order, as in Rails' do
    assert_equal(<<-SQL.strip.gsub(/\s+/, ' '), Property.sort(addresses: :id).except(:order).to_sql.gsub(/\s+/, ' '))
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
    SQL
  end

  test 'find_each on a collection sort batches every record once' do
    properties = 3.times.map { |i| Property.create!(name: i.to_s) }
    properties.each { |p| 2.times { |i| p.addresses.create!(name: i.to_s) } }

    assert_equal properties.map(&:id), Property.sort(addresses: :name).find_each(batch_size: 2).map(&:id)
  end

  test '#resort raises InvalidSort like #sort' do
    assert_raises(ActiveRecord::InvalidSort) { Property.order(:name).resort(:nonexistent) }
  end

end
