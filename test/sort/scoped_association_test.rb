require 'test_helper'

# The sort's subquery joins the association the way Rails joins it, so
# every condition Rails puts on that join applies: a polymorphic type
# column, the target's default scope, and its STI type.
class ScopedAssociationSortTest < ActiveSupport::TestCase

  schema do
    create_table "properties", force: :cascade do |t|
      t.string   "name",                 limit: 255
    end

    create_table "photos", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.string   "imageable_type"
      t.integer  "imageable_id"
    end

    create_table "notes", force: :cascade do |t|
      t.string   "name",                 limit: 255
      t.string   "type"
      t.boolean  "archived",             default: false
      t.integer  "property_id"
    end
  end

  class Photo < ActiveRecord::Base
    belongs_to :imageable, polymorphic: true
  end

  class Note < ActiveRecord::Base
    default_scope { where(archived: false) }
  end

  class Memo < Note
  end

  class Property < ActiveRecord::Base
    has_many :photos, as: :imageable
    has_many :notes
    has_many :memos
  end

  class Landlord < ActiveRecord::Base
    self.table_name = 'properties'
  end

  # a's own photo is "m"; the photo with a's id but another imageable_type
  # is "a". a's smallest note is archived ("a"), and its only memo is "z",
  # while its smallest plain note is "m". b has one of each, all "k".
  fixtures do
    a = Property.create!(name: 'a')
    b = Property.create!(name: 'b')

    Photo.create!(name: 'm', imageable: a)
    Photo.create!(name: 'k', imageable: b)
    Photo.create!(name: 'a', imageable_type: 'ScopedAssociationSortTest::Landlord', imageable_id: a.id)

    Note.create!(name: 'a', property_id: a.id, archived: true)
    Note.create!(name: 'm', property_id: a.id)
    Memo.create!(name: 'z', property_id: a.id)
    Note.create!(name: 'k', property_id: b.id)
    Memo.create!(name: 'k', property_id: b.id)
  end

  test '::sort(:polymorphic_has_many_relationship => :column)' do
    query = Property.sort(photos: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("photos"."name") FROM "photos"
        WHERE "photos"."imageable_type" = 'ScopedAssociationSortTest::Property' AND "photos"."imageable_id" = "properties"."id") ASC
    SQL

    assert_equal ['b', 'a'], query.map(&:name)
  end

  test '::sort(:has_many_relationship_with_a_default_scoped_target => :column)' do
    query = Property.sort(notes: :name)

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MIN("notes"."name") FROM "notes"
        WHERE "notes"."archived" = FALSE AND "notes"."property_id" = "properties"."id") ASC
    SQL

    assert_equal ['b', 'a'], query.map(&:name)
  end

  test '::sort(:has_many_relationship_with_an_sti_target => :column)' do
    query = Property.sort(memos: {name: :desc})

    assert_sql(<<-SQL, query)
      SELECT "properties".* FROM "properties"
      ORDER BY (SELECT MAX("notes"."name") FROM "notes"
        WHERE "notes"."archived" = FALSE AND "notes"."property_id" = "properties"."id" AND "notes"."type" = 'ScopedAssociationSortTest::Memo') DESC
    SQL

    assert_equal ['a', 'b'], query.map(&:name)
    assert_equal ['b', 'a'], Property.sort(memos: :name).map(&:name)
  end

end
