require 'test_helper'

# A collection sort's GROUP BY the primary key is kept out of group_values
# (see #sort_group_value) and added when the query is built. These cover the
# queries built from such a relation, and calculations grouped by the
# caller, which are computed without the sort.
class SortGroupTest < ActiveSupport::TestCase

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
    zoo, apex, mall, kite = %w[Zoo Apex Mall Kite].map { |name| Tag.create!(name: name) }

    # By MIN(tags.name): a (Apex), a2 (Mall), b (Zoo), c (none).
    # By MAX(tags.name): b (Zoo), a2 (Mall), a (Kite), c (none).
    b = Property.create!(name: 'b', views: 10, landlord: bob, tags: [zoo])
    a = Property.create!(name: 'a', views: 20, landlord: alice, tags: [apex, kite])
    Property.create!(name: 'c', views: 30)
    a2 = Property.create!(name: 'a', views: 40, landlord: bob, tags: [mall])

    b.addresses.create!(name: 'x')
    %w[y z].each { |name| a.addresses.create!(name: name) }
    a2.addresses.create!(name: 'w')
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

  CALCULATIONS = {
    'count' => ->(r) { r.count },
    'count(:all)' => ->(r) { r.count(:all) },
    'count(:views)' => ->(r) { r.count(:views) },
    'count(:landlord_id)' => ->(r) { r.count(:landlord_id) },
    'sum(:views)' => ->(r) { r.sum(:views) },
    'average(:views)' => ->(r) { r.average(:views) },
    'minimum(:views)' => ->(r) { r.minimum(:views) },
    'maximum(:views)' => ->(r) { r.maximum(:views) }
  }.freeze

  test 'the sort\'s GROUP BY is added when the query is built, not to group_values' do
    query = Property.sort(tags: :name)

    assert_empty query.group_values
    assert query.sort_group_value
    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_tags"."name") ASC
    SQL
    assert_equal [20, 40, 10, 30], query.map(&:views)
  end

  test 'a singular sort has no GROUP BY' do
    assert_not Property.sort(landlord: :name).sort_group_value
  end

  test 'the sort\'s GROUP BY stays without the order, as its joins do' do
    query = Property.sort(tags: :name).reorder(nil)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."id"
    SQL
    assert_equal 4, query.to_a.size
  end

  test 'the sort\'s GROUP BY isn\'t added twice to a caller\'s group by the primary key' do
    [:id, 'id', 'properties.id', '"properties"."id"', pk].each do |group|
      [Property.group(group).sort(tags: :name), Property.sort(tags: :name).group(group)].each do |query|
        assert_match(/ GROUP BY [^,]+ ORDER BY MIN\("sort_tags"."name"\) ASC\z/, query.to_sql)
        assert_equal [20, 40, 10, 30], query.map(&:views)
      end
    end
  end

  test 'the sort\'s GROUP BY follows a caller\'s other group' do
    query = Property.sort(tags: :name).group(:name).select(:name)

    assert_sql(<<-SQL, query)
      SELECT "properties"."name" FROM "properties"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."name", "properties"."id"
      ORDER BY MIN("sort_tags"."name") ASC
    SQL
    assert_equal %w[a a b c], query.map(&:name)
  end

  test 'merge, except and only carry or drop the sort\'s GROUP BY with its joins' do
    merged = Property.where(views: 15..).merge(Property.sort(tags: :name))
    assert merged.sort_group_value
    assert_equal [20, 40, 30], merged.map(&:views)

    assert_not Property.sort(tags: :name).except(:sort_group).sort_group_value
    assert Property.sort(tags: :name).except(:order).sort_group_value
    assert_not Property.sort(tags: :name).only(:where).sort_group_value
    assert Property.sort(tags: :name).only(:sort_joins, :sort_group, :order).sort_group_value
    assert Property.sort(tags: :name).where(views: 15..).spawn.sort_group_value
  end

  test 'pluck and ids on a collection sort' do
    views, sqls = queries { Property.sort(tags: {name: {desc: :nulls_last}}).pluck(:views) }
    assert_equal [10, 40, 20, 30], views
    assert_match(/GROUP BY "properties"."id" ORDER BY MAX\("sort_tags"."name"\) DESC NULLS LAST\z/, sqls.first)

    assert_equal Property.sort(tags: :name).map(&:id), Property.sort(tags: :name).ids
    assert_equal [['a', 20], ['a', 40]], Property.sort(tags: :name).where(name: 'a').pluck(:name, :views)
  end

  test 'distinct on a collection sort' do
    query = Property.joins(:addresses).sort(tags: :name).distinct

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."id"
      ORDER BY MIN("sort_tags"."name") ASC
    SQL
    assert_equal [20, 40, 10], query.map(&:views)
    assert_equal 3, query.count
    assert_equal 70, query.sum(:views)
  end

  test 'limit and offset on a collection sort' do
    query = Property.sort(tags: :name).limit(2).offset(1)

    assert_equal [40, 10], query.map(&:views)
    assert_equal 2, query.count
    assert_equal 50, query.sum(:views)
    assert_equal 10, query.minimum(:views)
    assert_equal [40, 10], query.pluck(:views)
  end

  test 'async calculations on a collection sort' do
    query = Property.joins(:addresses).sort(tags: :name)

    assert_equal 3, query.async_count.value
    assert_equal 70, query.async_sum(:views).value
    assert_equal 10, query.async_minimum(:views).value
    assert_equal [20, 40, 10], query.async_pluck(:views).value
    assert_equal Property.joins(:addresses).group(:name).count, query.group(:name).async_count.value
  end

  test 'update_all and delete_all on a page of a collection sort' do
    Property.transaction do
      _, sqls = queries { assert_equal 2, Property.sort(tags: :name).limit(2).update_all(views: 0) }
      assert_match(/GROUP BY "properties"."id" ORDER BY MIN\("sort_tags"."name"\) ASC LIMIT/, sqls.first)
      assert_equal [0, 0, 10, 30], Property.order(:views).pluck(:views)

      assert_equal 2, Property.sort(tags: {name: {desc: :nulls_last}}).limit(2).delete_all
      assert_equal %w[a c], Property.order(:name).pluck(:name)
      raise ActiveRecord::Rollback
    end
  end

  # A calculation grouped by the caller is computed as Rails computes it
  # on the relation without the sort: not grouped by the sort's primary key
  # too, and not counting each record once per associated row.
  test 'a calculation grouped by the caller is computed without the sort' do
    [
      [Property.sort(tags: :name).group(:name), Property.group(:name)],
      [Property.group(:name).sort(tags: :name), Property.group(:name)],
      [Property.sort(tags: :name, landlord: :name).group(:name), Property.group(:name)],
      [Property.sort(addresses: {name: :desc}).sort(tags: :name).group(:landlord_id), Property.group(:landlord_id)],
      [Property.sort(tags: :name).group(:name, :landlord_id), Property.group(:name, :landlord_id)],
      [Property.sort(tags: :name).group(:id), Property.group(:id)],
      [Property.sort(tags: :name).group(pk), Property.group(pk)],
      [Property.group(pk).sort(tags: :name), Property.group(pk)],
      [Property.where(views: 15..).sort(tags: :name).group(:name), Property.where(views: 15..).group(:name)],
      [Property.joins(:addresses).sort(tags: :name).group(:name), Property.joins(:addresses).group(:name)],
      [Property.joins(:addresses).sort(tags: :name).group('addresses.name'), Property.joins(:addresses).group('addresses.name')],
      [Property.sort(tags: :name).group(:name).having('COUNT(*) > 1'), Property.group(:name).having('COUNT(*) > 1')],
      [Property.sort(tags: :name).group(:name).distinct, Property.group(:name).distinct],
      [Property.sort(tags: :name).group(:name).order(:name).limit(1), Property.group(:name).order(:name).limit(1)],
      [Property.sort(:views, tags: :name).group(:id), Property.order(:views).group(:id)]
    ].each do |query, plain|
      CALCULATIONS.each do |name, calculation|
        expected, expected_sqls = queries { calculation.(plain) }
        result, sqls = queries { calculation.(query) }

        assert_kind_of Hash, result, "#{query.to_sql} #{name}"
        assert_equal expected, result, "#{query.to_sql} #{name}"
        assert_equal expected_sqls, sqls, "#{query.to_sql} #{name}"
        assert_no_match(/tags/, sqls.join)
      end
    end
  end

  test 'a count grouped by the caller has the keys and counts Rails gives without the sort' do
    counts, sqls = queries { Property.sort(tags: :name).group(:name).count }

    assert_equal({'a' => 2, 'b' => 1, 'c' => 1}, counts)
    assert_equal ['SELECT COUNT(*) AS "count_all", "properties"."name" AS "properties_name" FROM "properties" GROUP BY "properties"."name"'], sqls

    assert_equal({'a' => 60, 'b' => 10, 'c' => 30}, Property.sort(tags: :name).group(:name).sum(:views))
    assert_equal({'a' => 2, 'b' => 1, 'c' => 1}, Property.sort(tags: :name).group(:name).async_count.value)
  end

  test 'a grouped calculation keeps the caller\'s order and limit' do
    counts = Property.sort(tags: :name).group(:name).order(Arel.sql('COUNT(*) DESC'), :name).limit(2).count

    assert_equal [['a', 2], ['b', 1]], counts.to_a
  end

  # The sort's joins are private to the sort (aliased sort_<table>), so a
  # condition on the sorted association's table raises, for a grouped
  # calculation as for loading the records. With the caller's own join of
  # the association, it's Rails' grouped calculation on that join.
  test 'a grouped calculation with a condition on the sort\'s join raises' do
    assert_undefined_table { Property.sort(tags: :name).where.not(tags: {id: nil}).group(:name).count }
    assert_undefined_table { Property.sort(tags: :name).where.not(tags: {id: nil}).to_a }
    assert_undefined_table { Property.sort(tags: :name).where("tags.name = 'Zoo'").group(:name).sum(:views) }

    assert_equal Property.left_joins(:tags).where.not(tags: {id: nil}).group(:name).count,
      Property.left_joins(:tags).sort(tags: :name).where.not(tags: {id: nil}).group(:name).count
    assert_equal Property.left_joins(:tags).where("tags.name = 'Zoo'").group(:name).sum(:views),
      Property.left_joins(:tags).sort(tags: :name).where("tags.name = 'Zoo'").group(:name).sum(:views)
  end

  test 'a calculation grouped by the caller on a singular sort is unchanged' do
    counts, sqls = queries { Property.sort(landlord: :name).group(:name).count }

    assert_equal({'a' => 2, 'b' => 1, 'c' => 1}, counts)
    assert_match(/LEFT OUTER JOIN "landlords"/, sqls.first)
  end

end
