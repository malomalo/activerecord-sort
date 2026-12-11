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
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      GROUP BY "properties"."id"
      ORDER BY MIN("tags"."name") ASC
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
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      GROUP BY "properties"."id"
    SQL
    assert_equal 4, query.to_a.size
  end

  test 'the sort\'s GROUP BY isn\'t added twice to a caller\'s group by the primary key' do
    [:id, 'id', 'properties.id', '"properties"."id"', pk].each do |group|
      [Property.group(group).sort(tags: :name), Property.sort(tags: :name).group(group)].each do |query|
        assert_match(/ GROUP BY [^,]+ ORDER BY MIN\("tags"."name"\) ASC\z/, query.to_sql)
        assert_equal [20, 40, 10, 30], query.map(&:views)
      end
    end
  end

  test 'the sort\'s GROUP BY follows a caller\'s other group' do
    query = Property.sort(tags: :name).group(:name).select(:name)

    assert_sql(<<-SQL, query)
      SELECT "properties"."name" FROM "properties"
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      GROUP BY "properties"."name", "properties"."id"
      ORDER BY MIN("tags"."name") ASC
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
    assert_match(/GROUP BY "properties"."id" ORDER BY MAX\("tags"."name"\) DESC NULLS LAST\z/, sqls.first)

    assert_equal Property.sort(tags: :name).map(&:id), Property.sort(tags: :name).ids
    assert_equal [['a', 20], ['a', 40]], Property.sort(tags: :name).where(name: 'a').pluck(:name, :views)
  end

  test 'distinct on a collection sort' do
    query = Property.joins(:addresses).sort(tags: :name).distinct

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      GROUP BY "properties"."id"
      ORDER BY MIN("tags"."name") ASC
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
      assert_match(/GROUP BY "properties"."id" ORDER BY MIN\("tags"."name"\) ASC LIMIT/, sqls.first)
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

  # The expected grouped calculation, computed in Ruby over the records
  # the relation loads, each once.
  def grouped_in_ruby(records, name)
    records.group_by(&:name).transform_values do |group|
      case name
      when 'count', 'count(:all)' then group.size
      when 'count(:views)' then group.count(&:views)
      when 'count(:landlord_id)' then group.count(&:landlord_id)
      when 'sum(:views)' then group.sum(&:views)
      when 'average(:views)' then group.sum(&:views).to_d / group.size
      when 'minimum(:views)' then group.map(&:views).min
      when 'maximum(:views)' then group.map(&:views).max
      end
    end
  end

  # A condition on a table only the sort joins picks records through the
  # sort's joins; the calculation counts each of them once, as the
  # relation loads it.
  test 'a grouped calculation with a condition on the sort\'s join counts each record once' do
    [
      Property.sort(tags: :name).where.not(tags: {id: nil}),
      Property.sort(tags: :name).where("tags.name IN ('Zoo', 'Apex', 'Kite')"),
      Property.sort(tags: :name).where('tag_id IS NOT NULL'),
      Property.sort(tags: :name).where.not(tags: {id: nil}).where(views: ..30),
      Property.sort(tags: :name).where.not(tags: {name: 'Zoo'}),
      Property.sort(tags: :name).where(tags: {name: 'Mall'}).or(Property.sort(tags: :name).where(views: 30)),
      Property.sort(addresses: {name: :desc}).where.not(addresses: {id: nil}),
      Property.sort(landlord: :name).sort(tags: :name).where.not(tags: {id: nil}),
      Property.sort(landlord: :name).sort(tags: :name).where("tags.name IN ('Zoo', 'Apex', 'Kite')"),
      Property.sort(landlord: :name).sort(tags: :name).where('tag_id IS NOT NULL'),
      Property.sort(addresses: :name, landlord: {name: :desc}).where.not(addresses: {id: nil}),
      Property.sort(addresses: :name, landlord: {name: :desc}).where.not(landlords: {name: 'Alice'})
    ].each do |query|
      records = query.to_a
      assert_equal records.map(&:id).uniq, records.map(&:id)

      CALCULATIONS.each do |name, calculation|
        result, sqls = queries { calculation.(query.group(:name)) }

        assert_equal grouped_in_ruby(records, name), result, "#{query.to_sql} #{name}"
        assert_equal 1, sqls.size
        assert_match(/"properties"."id" IN \(SELECT "properties"."id" FROM "properties" LEFT OUTER JOIN /, sqls.first)
        assert_no_match(/ORDER BY/, sqls.first)
      end
    end
  end

  test 'a grouped calculation with a condition on the sort\'s join' do
    counts, sqls = queries { Property.sort(tags: :name).where.not(tags: {id: nil}).group(:name).count }
    assert_equal({'a' => 2, 'b' => 1}, counts)
    assert_equal [<<~SQL.squish], sqls
      SELECT COUNT(*) AS "count_all", "properties"."name" AS "properties_name" FROM "properties"
      WHERE "properties"."id" IN (SELECT "properties"."id" FROM "properties"
        LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
        LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
        WHERE "tags"."id" IS NOT NULL)
      GROUP BY "properties"."name"
    SQL

    sums, sqls = queries { Property.sort(tags: :name).where.not(tags: {id: nil}).group(:name).sum(:views) }
    assert_equal({'a' => 60, 'b' => 10}, sums)
    assert_equal [<<~SQL.squish], sqls
      SELECT SUM("properties"."views") AS "sum_views", "properties"."name" AS "properties_name" FROM "properties"
      WHERE "properties"."id" IN (SELECT "properties"."id" FROM "properties"
        LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
        LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
        WHERE "tags"."id" IS NOT NULL)
      GROUP BY "properties"."name"
    SQL

    # The other conditions stay on the outer query too.
    sums, sqls = queries { Property.sort(tags: :name).where("tags.name = 'Zoo'").where(views: ..30).group(:landlord_id).sum(:views) }
    assert_equal({Landlord.find_by!(name: 'Bob').id => 10}, sums)
    assert_equal [<<~SQL.squish], sqls
      SELECT SUM("properties"."views") AS "sum_views", "properties"."landlord_id" AS "properties_landlord_id" FROM "properties"
      WHERE "properties"."views" <= $1 AND "properties"."id" IN (SELECT "properties"."id" FROM "properties"
        LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
        LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
        WHERE (tags.name = 'Zoo') AND "properties"."views" <= $2)
      GROUP BY "properties"."landlord_id"
    SQL
  end

  # A join of the caller's gives its rows as it does without the sort:
  # a condition on the caller's join filters them in the outer query, and
  # the sort's joins only pick the records.
  test 'a grouped calculation with conditions on the sort\'s join and the caller\'s' do
    on_tags = Property.left_joins(:tags).where.not(tags: {id: nil}).select(:id)
    [
      [Property.sort(tags: :name).joins(:addresses).where.not(tags: {id: nil}),
       Property.joins(:addresses).where(id: on_tags)],
      [Property.sort(tags: :name).joins(:addresses).where.not(tags: {id: nil}).where(addresses: {name: %w[x z w]}),
       Property.joins(:addresses).where(addresses: {name: %w[x z w]}).where(id: on_tags)],
      [Property.sort(tags: :name).left_outer_joins(:addresses).where.not(tags: {id: nil}).where.not(addresses: {name: 'y'}),
       Property.left_outer_joins(:addresses).where.not(addresses: {name: 'y'}).where(id: on_tags)],
      [Property.sort(tags: :name).joins(:addresses).where.not(tags: {id: nil}).where("addresses.name <> 'z'"),
       Property.joins(:addresses).where("addresses.name <> 'z'").where(id: on_tags)],
      [Property.sort(tags: :name).joins(:addresses).where.not(tags: {id: nil}).order(:name).limit(2).offset(1),
       Property.joins(:addresses).where(id: on_tags).order(:name).limit(2).offset(1)],
      [Property.joins(:tags).sort(tags: :name).where(tags: {name: %w[Apex Kite Mall]}).where.not(tags_properties: {name: 'Zoo'}),
       Property.joins(:tags).where(tags: {name: %w[Apex Kite Mall]}).where(id: Property.left_joins(:tags).where.not(tags: {name: 'Zoo'}).select(:id))],
      [Property.sort(tags: :name).includes(:addresses).where(addresses: {name: %w[x z w]}).where.not(tags: {id: nil}),
       Property.includes(:addresses).where(addresses: {name: %w[x z w]}).where(id: on_tags)]
    ].each do |query, plain|
      CALCULATIONS.each do |name, calculation|
        result, sqls = queries { calculation.(query.group(:name)) }

        assert_equal calculation.(plain.group(:name)), result, "#{query.to_sql} #{name}"
        assert_equal 1, sqls.size
      end
    end

    sums, sqls = queries { Property.sort(tags: :name).joins(:addresses).where.not(tags: {id: nil}).where(addresses: {name: %w[x z w]}).group(:name).sum(:views) }
    assert_equal({'a' => 60, 'b' => 10}, sums)
    assert_equal [<<~SQL.squish], sqls
      SELECT SUM("properties"."views") AS "sum_views", "properties"."name" AS "properties_name" FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      WHERE "addresses"."name" IN ($1, $2, $3) AND "properties"."id" IN (SELECT "properties"."id" FROM "properties"
        INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
        LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
        LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
        WHERE "tags"."id" IS NOT NULL AND "addresses"."name" IN ($4, $5, $6))
      GROUP BY "properties"."name"
    SQL
  end

  test 'async grouped calculations with a condition on the sort\'s join' do
    query = Property.sort(tags: :name).where.not(tags: {id: nil}).group(:name)

    assert_equal({'a' => 2, 'b' => 1}, query.async_count.value)
    assert_equal({'a' => 2, 'b' => 1}, query.async_count(:views).value)
    assert_equal({'a' => 60, 'b' => 10}, query.async_sum(:views).value)
    assert_equal({'a' => 30, 'b' => 10}, query.async_average(:views).value)
    assert_equal({'a' => 20, 'b' => 10}, query.async_minimum(:views).value)
    assert_equal({'a' => 40, 'b' => 10}, query.async_maximum(:views).value)
  end

  # Conditions that don't need the sort's joins leave the calculation as
  # Rails computes it without the sort.
  test 'a grouped calculation with conditions the sort\'s joins aren\'t needed for' do
    [
      [Property.sort(tags: :name).where(name: %w[a b]), Property.where(name: %w[a b])],
      [Property.sort(tags: :name).where.not(id: nil), Property.where.not(id: nil)],
      [Property.sort(tags: :name).joins(:addresses).where(addresses: {name: %w[x z w]}),
       Property.joins(:addresses).where(addresses: {name: %w[x z w]})],
      [Property.sort(tags: :name).joins(:addresses).where("addresses.name <> 'z'"),
       Property.joins(:addresses).where("addresses.name <> 'z'")],
      [Property.sort(tags: :name).joins('INNER JOIN addresses a2 ON a2.property_id = properties.id').where.not(a2: {name: 'z'}),
       Property.joins('INNER JOIN addresses a2 ON a2.property_id = properties.id').where.not(a2: {name: 'z'})],
      [Property.joins(:tags).sort(tags: :name).where(tags: {name: %w[Apex Kite Mall]}),
       Property.joins(:tags).where(tags: {name: %w[Apex Kite Mall]})],
      [Property.sort(addresses: :name).joins(:addresses).where(addresses: {name: %w[x z w]}),
       Property.joins(:addresses).where(addresses: {name: %w[x z w]})],
      [Property.sort(addresses: :name).includes(:addresses).where(addresses: {name: %w[x z w]}),
       Property.includes(:addresses).where(addresses: {name: %w[x z w]})],
      [Property.sort(tags: :name).eager_load(:tags).where.not(tags: {name: 'Zoo'}),
       Property.eager_load(:tags).where.not(tags: {name: 'Zoo'})]
    ].each do |query, plain|
      CALCULATIONS.each do |name, calculation|
        expected, expected_sqls = queries { calculation.(plain.group(:name)) }
        result, sqls = queries { calculation.(query.group(:name)) }

        assert_equal expected, result, "#{query.to_sql} #{name}"
        assert_equal expected_sqls, sqls, "#{query.to_sql} #{name}"
      end
    end
  end

  # A SQL string condition could be on a table only the sort joins, so
  # without a join of the caller's it picks the records through the
  # sort's joins, whatever it refers to.
  test 'a grouped calculation with a SQL string condition' do
    counts, sqls = queries { Property.sort(tags: :name).where('properties.views > 15').group(:name).count }

    assert_equal Property.where('properties.views > 15').group(:name).count, counts
    assert_equal [<<~SQL.squish], sqls
      SELECT COUNT(*) AS "count_all", "properties"."name" AS "properties_name" FROM "properties"
      WHERE "properties"."id" IN (SELECT "properties"."id" FROM "properties"
        LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
        LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
        WHERE (properties.views > 15))
      GROUP BY "properties"."name"
    SQL
  end

  # A caller's order its group doesn't cover raises, as it does without
  # the sort.
  test 'a grouped calculation with an order the group doesn\'t cover raises' do
    assert_raises(ActiveRecord::StatementInvalid) { Property.reorder(:id).group(:name).count }
    [
      Property.sort(tags: :name).reorder(:id),
      Property.sort(addresses: {name: :desc}).reorder(:id),
      Property.sort(landlord: :name).sort(tags: :name).reorder(:id),
      Property.sort(addresses: :name, landlord: {name: :desc}).reorder(:id)
    ].each do |query|
      assert_raises(ActiveRecord::StatementInvalid) { query.group(:name).count }
    end
  end

  test 'a calculation grouped by the caller on a singular sort is unchanged' do
    counts, sqls = queries { Property.sort(landlord: :name).group(:name).count }

    assert_equal({'a' => 2, 'b' => 1, 'c' => 1}, counts)
    assert_match(/LEFT OUTER JOIN "landlords"/, sqls.first)
  end

end
