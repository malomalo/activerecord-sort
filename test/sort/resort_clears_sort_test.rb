require 'test_helper'

# resort clears out any earlier sort completely, not just its order: the
# sort's own joins and the GROUP BY a collection sort added go too. The
# caller's own joins and group stay.
class ResortClearsSortTest < ActiveSupport::TestCase

  schema do
    create_table "landlords", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "views"
      t.integer  "landlord_id"
    end

    create_table "tags", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "properties_tags", id: false, force: :cascade do |t|
      t.integer  "property_id"
      t.integer  "tag_id"
    end

    create_table "addresses", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "property_id"
    end
  end

  class Landlord < ActiveRecord::Base
  end

  class Tag < ActiveRecord::Base
  end

  class Address < ActiveRecord::Base
  end

  class Property < ActiveRecord::Base
    belongs_to :landlord, optional: true
    has_and_belongs_to_many :tags, join_table: 'properties_tags'
    has_many :addresses
  end

  fixtures do
    alice = Landlord.create!(name: 'Alice')
    bob = Landlord.create!(name: 'Bob')
    zoo, apex, mall = %w[Zoo Apex Mall].map { |name| Tag.create!(name: name) }

    b = Property.create!(name: 'b', views: 10, landlord: bob, tags: [zoo])
    a = Property.create!(name: 'a', views: 20, landlord: alice, tags: [apex, mall])
    Property.create!(name: 'c', views: 30)

    b.addresses.create!(name: 'x')
    %w[y z].each { |name| a.addresses.create!(name: name) }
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

  def pk
    Property.arel_table[:id]
  end

  test '::sort(:collection => :column).resort(:column) has no trace of the sort' do
    query = Property.sort(tags: :name).resort(:name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties" ORDER BY "properties"."name" ASC
    SQL
    assert_equal %w[a b c], query.map(&:name)
    assert_empty query.sort_joins_values
    assert_empty query.group_values
    assert_not query.sorted_by_collection?
  end

  test '::sort(:collection => :column).resort(:belongs_to => :column) joins only the new sort' do
    query = Property.sort(tags: :name).resort(landlord: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "landlords" "sort_landlords" ON "sort_landlords"."id" = "properties"."landlord_id"
      ORDER BY "sort_landlords"."name" ASC
    SQL
    assert_equal %w[a b c], query.map(&:name)
    assert_equal [:landlord], query.sort_joins_values
  end

  test '::sort(:collection => :column).resort(:other_collection => :column) joins and groups only for the new sort' do
    query = Property.sort(tags: :name).resort(addresses: {name: :desc})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MAX("sort_addresses"."name") DESC
    SQL
    assert_equal %w[c a b], query.map(&:name)
    assert_equal [:addresses], query.sort_joins_values
  end

  test '::sort(:collection => :column).resort leaves an unsorted relation' do
    [
      Property.sort(tags: :name).resort,
      Property.sort(tags: :name).resort(nil),
      Property.sort(tags: :name, landlord: :name).resort([])
    ].each do |query|
      assert_sql('SELECT "properties".* FROM "properties"', query)
      assert_equal %w[a b c], query.map(&:name).sort
      assert_empty query.sort_joins_values
      assert_empty query.group_values
      assert_not query.sort_group_value
    end
  end

  test '::sort(:collection => :column).resort calculates as Rails does without the sort' do
    [
      [Property.sort(tags: :name).resort, Property.all],
      [Property.sort(tags: :name).resort(:name), Property.order(:name)],
      [Property.where(views: 15..).sort(addresses: :name).resort(landlord: :name), Property.where(views: 15..)]
    ].each do |query, plain|
      count, sqls = queries { query.count }
      assert_equal plain.count, count
      assert_equal 1, sqls.size
      assert_no_match(/GROUP BY|tags|addresses/, sqls.first)

      sum, sqls = queries { query.sum(:views) }
      assert_equal plain.sum(:views), sum
      assert_equal 1, sqls.size
      assert_no_match(/GROUP BY|tags|addresses/, sqls.first)
    end

    count, sqls = queries { Property.sort(tags: :name).resort.count }
    assert_equal 3, count
    assert_equal ['SELECT COUNT(*) FROM "properties"'], sqls

    sum, sqls = queries { Property.sort(tags: :name).resort(:name).sum(:views) }
    assert_equal 60, sum
    assert_equal ['SELECT SUM("properties"."views") FROM "properties"'], sqls
  end

  test '#resort keeps the caller\'s joins and group(:id)' do
    query = Property.joins(:addresses).left_outer_joins(:landlord).group(:id).sort(tags: :name).resort(:name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "landlords" ON "landlords"."id" = "properties"."landlord_id"
      GROUP BY "properties"."id"
      ORDER BY "properties"."name" ASC
    SQL
    assert_equal %w[a b], query.map(&:name)
    assert_equal [2, 1], query.count.values_at(*Property.where(name: %w[a b]).order(:name).ids)
    assert_equal Property.joins(:addresses).left_outer_joins(:landlord).group(:id).count, query.count
  end

  # A group by the primary key attribute itself is the same GROUP BY the
  # sort adds; whichever comes first, the caller's survives resort.
  test '#resort keeps the caller\'s group by the primary key attribute' do
    [
      Property.group(pk).sort(tags: :name),
      Property.sort(tags: :name).group(pk),
      Property.sort(tags: :name).regroup(pk),
      Property.group(pk).merge(Property.sort(tags: :name))
    ].each do |sorted|
      query = sorted.resort(:name)

      assert_sql(<<-SQL, query)
        SELECT "properties".* FROM "properties" GROUP BY "properties"."id" ORDER BY "properties"."name" ASC
      SQL
      assert_equal %w[a b c], query.map(&:name)
      assert_equal Property.group(pk).count, query.count
    end
  end

  test '#resort clears a sort merged in' do
    query = Property.where(views: 15..).merge(Property.sort(tags: :name)).resort(:name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties" WHERE "properties"."views" >= 15 ORDER BY "properties"."name" ASC
    SQL
    assert_equal %w[a c], query.map(&:name)
  end

  test '#resort keeps the caller\'s other group' do
    query = Property.sort(tags: :name).group(:name).resort(:name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties" GROUP BY "properties"."name" ORDER BY "properties"."name" ASC
    SQL
    assert_equal({'a' => 1, 'b' => 1, 'c' => 1}, query.count)
  end

  test '#sort appends to an earlier collection sort as before' do
    query = Property.sort(tags: :name).sort(:name)
    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_tags"."name") ASC, "properties"."name" ASC
    SQL
    assert_equal %w[a b c], query.map(&:name)

    query = Property.sort(tags: :name).sort(addresses: :name)
    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      LEFT OUTER JOIN "addresses" "sort_addresses" ON "sort_addresses"."property_id" = "properties"."id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_tags"."name") ASC, MIN("sort_addresses"."name") ASC
    SQL
    assert_equal %w[a b c], query.map(&:name)
    assert_empty query.group_values
    assert query.sort_group_value
  end

end
