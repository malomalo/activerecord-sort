require 'test_helper'

# count (count(:all), async_count) on a relation sorted by a collection is
# computed without the sort: its order doesn't change how many records
# there are, so the query has no sort join, GROUP BY or ORDER BY. It counts
# DISTINCT primary keys when a join of the caller's can repeat a record,
# since the sorted relation loads each record once.
class CountSortTest < ActiveSupport::TestCase

  schema do
    create_table "landlords", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "views"
      t.boolean  "active",               default: true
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

    create_table "leases", force: :cascade do |t|
      t.integer  "property_id"
      t.integer  "tenant_id"
    end

    create_table "tenants", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "deeds", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.integer  "property_id"
    end
  end

  class Landlord < ActiveRecord::Base
    has_many :properties
  end

  class Tag < ActiveRecord::Base
    has_and_belongs_to_many :properties
  end

  class Address < ActiveRecord::Base
  end

  class Tenant < ActiveRecord::Base
  end

  class Lease < ActiveRecord::Base
    belongs_to :property
    belongs_to :tenant
  end

  class Deed < ActiveRecord::Base
  end

  class Property < ActiveRecord::Base
    belongs_to :landlord, optional: true
    has_and_belongs_to_many :tags
    has_many :addresses
    has_many :leases
    has_many :tenants, through: :leases
    has_one :deed
  end

  class ScopedProperty < ActiveRecord::Base
    self.table_name = 'properties'
    default_scope { where(active: true) }
    has_many :addresses, foreign_key: 'property_id'
  end

  # Four properties. multi has two of everything (two deeds, too, for the
  # has_one), fourth three addresses, untagged nothing. single is the one
  # inactive property.
  fixtures do
    alice = Landlord.create!(name: 'Alice')
    bob = Landlord.create!(name: 'Bob')
    zoo, apex, mall = %w[Zoo Apex Mall].map { |name| Tag.create!(name: name) }

    multi = Property.create!(name: 'multi', views: 10, landlord: bob, tags: [zoo, apex],
      tenants: [Tenant.create!(name: 'Zoo'), Tenant.create!(name: 'Apex')])
    single = Property.create!(name: 'single', views: 20, active: false, landlord: alice, tags: [mall],
      tenants: [Tenant.create!(name: 'Mall')])
    Property.create!(name: 'untagged', views: 30)
    fourth = Property.create!(name: 'fourth', views: 40, landlord: alice, tags: [apex])

    %w[b a].each { |name| multi.addresses.create!(name: name) }
    single.addresses.create!(name: 'c')
    %w[d e f].each { |name| fourth.addresses.create!(name: name) }

    Deed.create!(property_id: multi.id, name: 'D1')
    Deed.create!(property_id: multi.id, name: 'D9')
    Deed.create!(property_id: single.id, name: 'D2')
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

  # Asserts that loading, counting and a grouped count of the relation all
  # raise: it refers to a table only the sort joins, which it can't.
  def assert_raises_without_the_join(relation)
    assert_undefined_table { relation.to_a }
    assert_undefined_table { relation.count }
    assert_undefined_table { relation.group(:name).count }
  end

  # Asserts the relation's count is +expected+, equals the number of
  # records it loads, and ran the one query +sql+.
  def assert_count(expected, relation, sql)
    count, sqls = queries { relation.count }

    assert_equal expected, count
    assert_equal relation.to_a.size, count
    assert_equal sql ? [sql.strip.gsub(/\s+/, ' ')] : [], sqls
  end

  test '::sort(:habtm_relationship => :column).count counts without the sort' do
    assert_count 4, Property.sort(tags: :name), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
  end

  test '::sort(:habtm_relationship => :column).count(:all) counts without the sort' do
    count, sqls = queries { Property.sort(tags: :name).count(:all) }

    assert_equal 4, count
    assert_equal ['SELECT COUNT(*) FROM "properties"'], sqls
  end

  test '::sort(:has_many_relationship => :column).count counts without the sort' do
    assert_count 4, Property.sort(addresses: {name: :desc}), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
  end

  test '::sort(:has_many_through_relationship => :column).count counts without the sort' do
    assert_count 4, Property.sort(tenants: :name), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
  end

  # A has_one is grouped like a collection (multi has two deeds), and
  # counted without the sort the same way.
  test '::sort(:has_one_relationship => :column).count counts without the sort' do
    assert_count 4, Property.sort(deed: :name), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
  end

  test '::sort(:belongs_to => :column, :collection => :column).count counts without either sort' do
    assert_count 4, Property.sort(landlord: :name).sort(tags: :name), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
    assert_count 4, Property.sort(addresses: :name, landlord: {name: :desc}), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
  end

  test '::sort(...).count keeps the conditions' do
    assert_count 2, Property.sort(tags: :name).where(views: 15..35), <<-SQL
      SELECT COUNT(*) FROM "properties" WHERE "properties"."views" BETWEEN $1 AND $2
    SQL
  end

  # Conditions on the model's own columns don't need the sort's joins.
  test '::sort(...).where(own column).count drops the sort join' do
    assert_count 1, Property.sort(tags: :name).where(name: 'multi'), <<-SQL
      SELECT COUNT(*) FROM "properties" WHERE "properties"."name" = $1
    SQL
    assert_count 3, Property.sort(tags: :name).where.not(name: 'multi'), <<-SQL
      SELECT COUNT(*) FROM "properties" WHERE "properties"."name" != $1
    SQL
  end

  # A semi-join on the primary key is a condition on the model's own
  # table; the subquery's own addresses table isn't the sort's join.
  test '::sort(...).where(id: subquery).count keeps the semi-join' do
    assert_count 2, Property.sort(addresses: :name).where(id: Address.where(name: ['a', 'c']).select(:property_id)), <<-SQL
      SELECT COUNT(*) FROM "properties"
      WHERE "properties"."id" IN (SELECT "addresses"."property_id" FROM "addresses" WHERE "addresses"."name" IN ($1, $2))
    SQL
  end

  # As activerecord-filter writes a filter on a collection:
  # pk IN (SELECT pk ... JOIN the collection).
  test '::sort(...).where(pk IN (subquery)).count drops the sort join' do
    subquery = Property.unscoped.select(Property.arel_table[:id]).joins(:tags).where(tags: {name: 'Apex'})

    assert_count 2, Property.sort(tags: :name).where(Property.arel_table[:id].in(subquery.arel)), <<-SQL
      SELECT COUNT(*) FROM "properties"
      WHERE "properties"."id" IN (SELECT "properties"."id" FROM "properties"
      INNER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      INNER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      WHERE "tags"."name" = $1)
    SQL
  end

  # A SQL string condition can't refer to the sort's joins, which are
  # private to the sort, so they're dropped as for any other condition.
  test '::sort(...).where(sql).count drops the sort join' do
    assert_count 2, Property.sort(addresses: :name).where('properties.id IN (:ids)', ids: Lease.select(:property_id)), <<-SQL
      SELECT COUNT(*) FROM "properties"
      WHERE (properties.id IN (SELECT "leases"."property_id" FROM "leases"))
    SQL
    assert_count 2, Property.sort(addresses: :name).where('properties.id IN (?)', Address.where(name: ['a', 'c']).select(:property_id)), <<-SQL
      SELECT COUNT(*) FROM "properties"
      WHERE (properties.id IN (SELECT "addresses"."property_id" FROM "addresses" WHERE "addresses"."name" IN ('a', 'c')))
    SQL
    assert_count 2, Property.sort(addresses: :name).where('views > 15 AND views < 35'), <<-SQL
      SELECT COUNT(*) FROM "properties"
      WHERE (views > 15 AND views < 35)
    SQL
  end

  # An or drops the sort's joins like any other condition. One that refers
  # to the sorted association's table needs the caller's own join of it.
  test '::sort(...).where(...).or(...).count drops the sort join' do
    assert_count 2, Property.sort(tags: :name).where(name: 'multi').or(Property.where(name: 'fourth')), <<-SQL
      SELECT COUNT(*) FROM "properties"
      WHERE ("properties"."name" = $1 OR "properties"."name" = $2)
    SQL
    assert_count 3, Property.left_joins(:tags).sort(tags: :name).where(name: 'untagged').or(Property.left_joins(:tags).where(tags: {name: 'Apex'})), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      WHERE ("properties"."name" = $1 OR "tags"."name" = $2)
    SQL
    assert_raises_without_the_join Property.sort(tags: :name).where(name: 'untagged').or(Property.where(tags: {name: 'Apex'}))
  end

  # A SQL string join is the caller's, and its conditions refer to its
  # own tables; the sort's joins are dropped.
  test '::joins(sql).sort(...).count drops the sort join' do
    assert_count 3, Property.joins('INNER JOIN addresses a ON a.property_id = properties.id').sort(tags: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN addresses a ON a.property_id = properties.id
    SQL
    assert_count 2, Property.joins('INNER JOIN properties_tags pt ON pt.property_id = properties.id INNER JOIN tags t ON t.id = pt.tag_id').where("t.name = 'Apex'").sort(tags: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN properties_tags pt ON pt.property_id = properties.id INNER JOIN tags t ON t.id = pt.tag_id
      WHERE (t.name = 'Apex')
    SQL
    assert_raises_without_the_join Property.joins('INNER JOIN properties_tags pt ON pt.property_id = properties.id').where('pt.tag_id = tags.id').where(tags: {name: 'Apex'}).sort(tags: :name)
  end

  # The sorted relation loads each record once, however many rows the
  # caller's join gives it, so the count is of distinct records, not of
  # the join's rows.
  test '::joins(:collection).sort(:collection => :column).count counts each record once' do
    assert_equal 6, Property.joins(:addresses).count

    assert_count 3, Property.joins(:addresses).sort(tags: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
    SQL
    assert_count 3, Property.joins(:addresses).sort(addresses: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
    SQL
  end

  test '::left_outer_joins(...).sort(...).count counts each record once' do
    assert_count 4, Property.left_outer_joins(:addresses).sort(tags: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
    SQL
  end

  test '::eager_load(...).sort(...).count counts each record once' do
    count, sqls = queries { Property.eager_load(:addresses).sort(tags: :name).count }

    assert_equal 4, count
    assert_equal [<<-SQL.strip.gsub(/\s+/, ' ')], sqls
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      LEFT OUTER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
    SQL
  end

  test '::sort(...).distinct.count counts without the sort' do
    assert_count 4, Property.sort(addresses: :name).distinct, <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
    assert_count 3, Property.joins(:addresses).sort(addresses: :name).distinct, <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
    SQL
  end

  # A page has as many records as there are in its window, whatever their
  # order: a full page, the partial last one, and one past the end.
  test '::sort(...).limit(...).offset(...).count counts the page without the sort' do
    assert_count 3, Property.sort(tags: :name).limit(3), <<-SQL
      SELECT COUNT(*) FROM (SELECT 1 AS one FROM "properties" LIMIT $1) subquery_for_count
    SQL
    assert_count 1, Property.sort(tags: :name).limit(3).offset(3), <<-SQL
      SELECT COUNT(*) FROM (SELECT 1 AS one FROM "properties" LIMIT $1 OFFSET $2) subquery_for_count
    SQL
    assert_count 0, Property.sort(tags: :name).limit(3).offset(6), <<-SQL
      SELECT COUNT(*) FROM (SELECT 1 AS one FROM "properties" LIMIT $1 OFFSET $2) subquery_for_count
    SQL
    assert_count 2, Property.sort(tags: :name).offset(2), <<-SQL
      SELECT COUNT(*) FROM (SELECT 1 AS one FROM "properties" OFFSET $1) subquery_for_count
    SQL
  end

  # With a join of the caller's, the window is over the distinct records
  # (three here, over six rows), as the sorted relation loads them.
  test '::joins(...).sort(...).limit(...).offset(...).count counts the page of distinct records' do
    sql = <<-SQL
      SELECT COUNT(count_column) FROM (SELECT DISTINCT "properties"."id" AS count_column FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LIMIT $1 OFFSET $2) subquery_for_count
    SQL

    assert_count 2, Property.joins(:addresses).sort(tags: :name).limit(2).offset(0), sql
    assert_count 1, Property.joins(:addresses).sort(tags: :name).limit(2).offset(2), sql
    assert_count 0, Property.joins(:addresses).sort(tags: :name).limit(2).offset(4), sql
  end

  # The sort's joins are private to the sort, aliased sort_<table>: a
  # condition on the sorted association's table refers to a table nothing
  # joins, so loading, counting and a grouped count all raise alike.
  test '::sort(...).where(...on the sorted association...) raises without a join of the caller\'s' do
    assert_raises_without_the_join Property.sort(tags: :name).where.not(tags: {id: nil})
    assert_raises_without_the_join Property.sort(tags: :name).where("tags.name = 'Apex'")
    assert_raises_without_the_join Property.sort(tags: :name).where("tags.name = 'Apex'").limit(1).offset(1)
    assert_raises_without_the_join Property.sort(addresses: :name).where.not(addresses: {id: nil})
    assert_raises_without_the_join Property.sort(landlord: :name).sort(tags: :name).where.not(tags: {id: nil})
  end

  # An unqualified column only the sort's join table has isn't hidden by
  # the alias: loading resolves it against the sort's join, while a count,
  # without the sort's joins, raises. Not supported; this pins the gap.
  test '::sort(...).where(unqualified column of the sort\'s table).count raises' do
    relation = Property.sort(tags: :name).where('tag_id IS NOT NULL')

    assert_equal 3, relation.to_a.size
    error = assert_raises(ActiveRecord::StatementInvalid) { Property.transaction(requires_new: true) { relation.count } }
    assert_kind_of PG::UndefinedColumn, error.cause
  end

  # With the caller's own join of the association, the caller's join
  # decides which records there are, and the sort's aliased join only
  # orders them. The count drops the sort's joins and counts each record
  # once.
  test '::left_joins(:collection).sort(:collection => :column).where(...on the caller\'s join...).count' do
    joins = <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
    SQL

    assert_count 3, Property.left_joins(:tags).sort(tags: :name).where.not(tags: {id: nil}), <<-SQL
      #{joins} WHERE "tags"."id" IS NOT NULL
    SQL
    assert_equal %w[multi single fourth], Property.left_joins(:tags).sort(tags: {name: :desc}).where.not(tags: {id: nil}).map(&:name)
    assert_count 2, Property.left_joins(:tags).sort(tags: :name).where("tags.name = 'Apex'"), <<-SQL
      #{joins} WHERE (tags.name = 'Apex')
    SQL
    assert_count 1, Property.left_joins(:tags).sort(tags: :name).where("tags.name = 'Apex'").limit(1).offset(1), <<-SQL
      SELECT COUNT(count_column) FROM (SELECT DISTINCT "properties"."id" AS count_column FROM "properties"
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      WHERE (tags.name = 'Apex') LIMIT $1 OFFSET $2) subquery_for_count
    SQL

    grouped = Property.left_joins(:tags).sort(tags: :name).where.not(tags: {id: nil}).group(:name)
    assert_equal Property.left_joins(:tags).where.not(tags: {id: nil}).group(:name).count, grouped.count
  end

  # A condition on the caller's join of the sorted association is on the
  # caller's join, not the sort's aliased one, which is dropped.
  test '::joins(:collection).where(...).sort(:collection => :column).count drops the aliased sort join' do
    assert_count 2, Property.joins(:tags).where(tags: {name: 'Apex'}).sort(tags: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      INNER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      WHERE "tags"."name" = $1
    SQL
  end

  test '::sort(...).count on a default scoped model keeps the scope it has' do
    assert_count 3, ScopedProperty.sort(addresses: :name), <<-SQL
      SELECT COUNT(*) FROM "properties" WHERE "properties"."active" = $1
    SQL
    assert_count 4, ScopedProperty.unscoped.sort(addresses: :name), <<-SQL
      SELECT COUNT(*) FROM "properties"
    SQL
  end

  # A habtm association's condition is on its join table, which the
  # association joins itself; the sort's joins are dropped.
  test 'association.sort(...).count counts without the order' do
    assert_count 2, Tag.find_by!(name: 'Apex').properties.sort(addresses: :name), <<-SQL
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN "properties_tags" ON "properties"."id" = "properties_tags"."property_id"
      WHERE "properties_tags"."tag_id" = $1
    SQL
    assert_count 2, Landlord.find_by!(name: 'Alice').properties.sort(tags: :name), <<-SQL
      SELECT COUNT(*) FROM "properties" WHERE "properties"."landlord_id" = $1
    SQL
  end

  test '::sort(...).none.count returns 0 without a query' do
    assert_count 0, Property.sort(tags: :name).none, nil
  end

  test '::sort(...).async_count returns a promise of the count without the sort' do
    connection = Property.connection
    selects = []
    connection.define_singleton_method(:select_all) do |arel, name = nil, binds = [], **options|
      selects << options[:async]
      super(arel, name, binds, **options)
    end

    promise, sqls = queries { Property.joins(:addresses).sort(tags: :name).async_count }

    assert promise.is_a?(ActiveRecord::Promise)
    assert_equal 3, promise.value
    assert_equal [true], selects
    assert_equal [<<-SQL.strip.gsub(/\s+/, ' ')], sqls
      SELECT COUNT(DISTINCT "properties"."id") FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
    SQL
  ensure
    connection.singleton_class.send(:remove_method, :select_all)
  end

  # Calculations over a column, and grouped or HAVING counts, still go
  # through the sort's override or Rails' grouped calculation, as before.
  test '::sort(...).count(:column) is unchanged' do
    count, sqls = queries { Property.joins(:addresses).sort(tags: :name).limit(2).count(:views) }

    assert_equal 2, count
    assert_equal [<<-SQL.strip.gsub(/\s+/, ' ')], sqls
      SELECT COUNT("properties"."views") FROM "properties"
      WHERE "properties"."id" IN (SELECT "properties"."id" FROM "properties"
      INNER JOIN "addresses" ON "addresses"."property_id" = "properties"."id"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."id" ORDER BY MIN("sort_tags"."name") ASC LIMIT $1)
    SQL
  end

  # A count grouped by the caller is Rails' grouped count without the
  # sort: grouped by the caller's column alone, not also by the sort's
  # primary key per fanned-out row.
  test '::sort(...).group(...).count counts without the sort' do
    counts, sqls = queries { Property.sort(tags: :name).group(:name).count }

    assert_equal Property.group(:name).count, counts
    assert_equal [['fourth', 1], ['multi', 1], ['single', 1], ['untagged', 1]], counts.sort
    assert_equal [<<-SQL.strip.gsub(/\s+/, ' ')], sqls
      SELECT COUNT(*) AS "count_all", "properties"."name" AS "properties_name"
      FROM "properties"
      GROUP BY "properties"."name"
    SQL
  end

  # A having on the sorted association's table needs the caller's own join
  # of it too. It still goes through the override, sort's joins included.
  test '::sort(...).having(...).count is unchanged' do
    count, sqls = queries { Property.left_joins(:tags).sort(tags: :name).having('COUNT(DISTINCT tags.id) > 1').count }

    assert_equal 1, count
    assert_equal [<<-SQL.strip.gsub(/\s+/, ' ')], sqls
      SELECT COUNT(*) FROM "properties"
      WHERE "properties"."id" IN (SELECT "properties"."id" FROM "properties"
      LEFT OUTER JOIN "properties_tags" ON "properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" ON "tags"."id" = "properties_tags"."tag_id"
      LEFT OUTER JOIN "properties_tags" "sort_properties_tags" ON "sort_properties_tags"."property_id" = "properties"."id"
      LEFT OUTER JOIN "tags" "sort_tags" ON "sort_tags"."id" = "sort_properties_tags"."tag_id"
      GROUP BY "properties"."id" HAVING (COUNT(DISTINCT tags.id) > 1) ORDER BY MIN("sort_tags"."name") ASC)
    SQL
    assert_undefined_table { Property.sort(tags: :name).having('COUNT(tags.id) > 1').count }
    assert_undefined_table { Property.sort(tags: :name).having('COUNT(tags.id) > 1').to_a }
  end

  test '::sort(...) other calculations are unchanged' do
    query = Property.joins(:addresses).sort(tags: :name)

    assert_equal 70, query.sum(:views)
    assert_equal 10, query.minimum(:views)
    assert_equal 40, query.maximum(:views)
  end

end
