require 'simplecov'
SimpleCov.start do
  skip "/test/"
  skip "/lib/active_record/sort/version"
  cover "{ext,lib}/**/*.rb"
  enable_coverage :branch
  # disable_coverage :line
end

# To make testing/debugging easier, test within this source tree versus an
# installed gem
$LOAD_PATH << File.expand_path('../lib', __FILE__)

require "minitest/autorun"
require 'minitest/reporters'
require 'sunstone'
require 'active_record/sort'
require 'faker'
require 'webmock'
require 'debug'

# sunstone's predicate_builder patch calls TableMetadata#associated_with?,
# which ActiveRecord 8.1 renamed to #associated_with — without the alias any
# nested-hash where (e.g. HABTM writes and preloads) raises NoMethodError.
if !ActiveRecord::TableMetadata.method_defined?(:associated_with?) &&
    ActiveRecord::TableMetadata.method_defined?(:associated_with)
  ActiveRecord::TableMetadata.send(:alias_method, :associated_with?, :associated_with)
end

WebMock.enable!
WebMock.disable_net_connect!

ActiveSupport.test_order = :random

Minitest::Reporters.use! Minitest::Reporters::SpecReporter.new

class ActiveSupport::TestCase
  include WebMock::API

  def deep_transform_query(object)
    case object
    when Hash
      object.each_with_object({}) do |(key, value), result|
        result[key.to_s] = deep_transform_query(value)
      end
    when Array
      object.map {|e| deep_transform_query(e) }
    when Symbol
      object.to_s
    else
      object
    end
  end

  def unpack(data)
    MessagePack.unpack(CGI::unescape(data))
  end

  def webmock(method, path, query=nil)
    query = deep_transform_query(query) if query

    stub_request(method, /^#{SunstoneRecord.connection.instance_variable_get(:@connection).url}/).with do |req|
      if query
        if req&.uri&.path == path && req.uri.query
          puts unpack(req.uri.query.sub(/=true$/, '')).inspect
        end
        req&.uri&.path == path && req.uri.query && unpack(req.uri.query.sub(/=true$/, '')) == query
      else
        req&.uri&.path == path && req.uri.query.nil?
      end
    end
  end

  def setup
      sunstone_schema = {
        points: {
          columns: {
            id: { type: :integer, primary_key: true, null: false, array: false },
            line_id: { type: :integer, primary_key: false, null: true, array: false }
          }
        },
        lines: {
          columns: {
            id: { type: :integer, primary_key: true, null: false, array: false }
          }
        }
      }

      req_stub = stub_request(:get, /^http:\/\/example.com/).with do |req|
        case req.uri.path
        when '/tables'
          true
        when /^\/\w+\/schema$/i
          true
        else
          false
        end
      end

      req_stub.to_return do |req|
        case req.uri.path
        when '/tables'
          {
            body: sunstone_schema.keys.to_json,
            headers: { 'StandardAPI-Version' => '5.0.0.5' }
          }
        when /^\/(\w+)\/schema$/i
          {
            body: sunstone_schema[$1.to_sym].to_json,
            headers: { 'StandardAPI-Version' => '5.0.0.5' }
          }
        end
      end
  end


  # Asserts the block raises because its query refers to a table nothing
  # joins, as a query referring to the tables only a sort joins does. Run
  # in a savepoint so the test's transaction carries on after the error.
  def assert_undefined_table(&block)
    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
    assert_kind_of PG::UndefinedTable, error.cause
  end

  # Assert +query+'s SQL is +expected+, ignoring differences in whitespace
  def assert_sql(expected, query)
    assert_equal(expected.strip.gsub(/\s+/, ' '), query.to_sql.gsub(/\s+/, ' '))
  end

  ## Setup Schema per test suite
  def self.schema(&block)
    self.class_variable_set(:@@schema, block)
  end

  def self.fixtures(&block)
    self.class_variable_set(:@@fixtures, block)
  end

  set_callback(:setup, :before) do
    if !self.class.class_variable_defined?(:@@suite_setup_run) && self.class.class_variable_defined?(:@@schema)
      ActiveRecord::Base.establish_connection({
        adapter:  "postgresql",
        database: "activerecord-sort-test",
        encoding: "utf8"
      })

      db_config = ActiveRecord::Base.connection_db_config
      db_tasks = ActiveRecord::Tasks::PostgreSQLDatabaseTasks.new(db_config)
      db_tasks.purge

      ActiveRecord::Migration.suppress_messages do
        ActiveRecord::Schema.define(&self.class.class_variable_get(:@@schema))
        ActiveRecord::Migration.execute("SELECT c.relname FROM pg_class c WHERE c.relkind = 'S'").each_row do |row|
          ActiveRecord::Migration.execute("ALTER SEQUENCE #{row[0]} RESTART WITH #{rand(1..50_000)}")
          # "INSERT INTO SQLITE_SEQUENCE (name,seq) VALUES ('#{table}', #{rand(50_000)})" for sqlite
        end
      end
    # Use this if not using tranasctional test below
    # else
    #   connection = ActiveRecord::Base.connection
    #   tables = connection.tables - %w[schema_migrations ar_internal_metadata]
    #   connection.execute("TRUNCATE #{tables.map { |t| connection.quote_table_name(t) }.join(', ')} CONTINUE IDENTITY CASCADE")
    end
    self.class.class_variable_set(:@@suite_setup_run, true)

    # Each test (fixtures included) runs inside a transaction rolled back
    # in teardown — much cheaper than truncating every table between
    # tests. joinable: false keeps transactions opened by the code under
    # test on savepoints so their commits/rollbacks stay contained.
    ActiveRecord::Base.connection.begin_transaction(joinable: false)

    if self.class.class_variable_defined?(:@@fixtures)
      self.class.class_variable_get(:@@fixtures).call
    end
  end

  set_callback(:teardown, :after) do
    connection = ActiveRecord::Base.connection
    connection.rollback_transaction if connection.transaction_open?
  end

end
