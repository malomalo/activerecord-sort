# frozen_string_literal: true

require 'active_record'
require 'active_record/relation'

module ActiveRecord
  # Prepended onto ActiveRecord::QueryMethods (see lib/active_record/sort.rb).
  # Living in a separate module keeps these methods out of
  # QueryMethods.public_instance_methods(false) — which Rails' own
  # delegation tests assert against — while relations still respond to them.
  module Sort

    # Raised when a sort references an unrecognized column or association,
    # or an unknown direction. Subclasses StatementInvalid so existing
    # `rescue ActiveRecord::StatementInvalid` handlers — the safety
    # contract that makes it OK to pass request params straight through —
    # keep working, while callers can rescue this narrower class to tell a
    # bad sort parameter apart from a genuine database error.
    class InvalidSort < ActiveRecord::StatementInvalid
    end

    # ordering:
    # :id
    # :name, :id
    # :id => :desc
    # :id => {:desc => :nulls_last}
    # :listings => :id
    # :listings => {:id => {:asc => :nulls_first}}
    # :random
    def sort(*ordering, &block)
      # With no arguments, fall back to Ruby's Enumerable#sort so code (and
      # Rails' own test suite) that calls `relation.sort` expecting Ruby
      # semantics keeps working. The ordering DSL only applies when given
      # arguments; `sort(nil)`/`sort([])` still return the relation for
      # chaining.
      return super(&block) if ordering.empty?

      resource = all
      ordering.compact!
      ordering.flatten!
      return resource if ordering.size == 0

      ordering.each do |order|
        order = Array(order)
        order.each do |column_or_relation, options|
          key = column_or_relation.to_s

          if key == 'random'
            resource = resource.order(Arel::Nodes::RandomOrdering.new)
          elsif self.column_names.include?(key)
            resource = resource.sort_for_column(self.arel_table[key], options)
          elsif reflect_on_association(key)
            resource = resource.sort_for_relation(key, options)
          else
            raise InvalidSort.new("Unknown column #{key}")
          end
        end
      end

      resource
    end

    # Like #sort, but replaces any order the relation already has, as
    # +reorder+ does for +order+, including the order of an association's or
    # default scope:
    #
    #   Property.order(:name).resort(:id)
    #   # => "...ORDER BY properties.id ASC"
    #
    # It clears out any earlier sort completely: the order, the sort's own
    # joins, and the GROUP BY a collection sort adds, so
    # Property.sort(tags: :name).resort(:name) neither joins tags nor
    # groups. The caller's own joins and group are kept, as neither is the
    # sort's (see #sort_joins_values and #sort_group_value).
    #
    # With no ordering, or a blank one, its order is removed, as
    # +reorder(nil)+ does. A +default_order+ (Rails 8.2+) still applies when
    # the relation has no other order, as it does after +reorder(nil)+.
    def resort(*ordering)
      resource = reorder(nil).except(:sort_joins, :sort_group)
      ordering.empty? ? resource : resource.sort(*ordering)
    end

    # Normalizes per-column sort options into [direction, nulls]. A blank
    # direction — a bare column, or "" as query params often produce —
    # means 'asc'; a blank or nil value means no NULLS clause.
    def sort_direction_and_nulls(options)
      if options.blank?
        ['asc', nil]
      elsif options.is_a?(Hash) || options.class.name == "ActionController::Parameters"
        direction = options.keys.first.to_s.downcase

        if direction == 'asc' || direction == 'desc'
          [direction, sort_nulls(options.values.first)]
        else
          [direction, nil]
        end
      else
        [options.to_s.downcase, nil]
      end
    end

    # Cast on the way out: Arel's visitor matches the nulls value with
    # `case o.nulls when :nulls_first`, so this is the one value that has
    # to reach the node as a symbol.
    def sort_nulls(value)
      return nil if value.blank?

      nulls = value.to_s.downcase
      if nulls != 'nulls_first' && nulls != 'nulls_last'
        raise InvalidSort.new("Unknown nulls ordering #{value}")
      end

      nulls.to_sym
    end

    # The associations a relation sort joins. They're kept apart from
    # joins_values and left_outer_joins_values, which hold only the joins
    # the caller asked for: the sort adds its own LEFT OUTER JOIN of each
    # when the query is built (see JoinAliases#build_joins), aliased
    # sort_<table> so nothing else in the query refers to it. Other code
    # inspecting a relation's joins never mistakes the sort's for the
    # caller's, and the sort always ranks a record by every associated
    # row. Stored in the relation's values like Rails' own, so spawn,
    # clone and except carry it; Merger carries it through merge.
    def sort_joins_values
      @values.fetch(:sort_joins, QueryMethods::FROZEN_EMPTY_ARRAY)
    end

    def sort_joins_values=(value)
      assert_modifiable!
      @values[:sort_joins] = value
    end

    # Whether a collection sort groups the query by the primary key. Like
    # the sort's joins, that GROUP BY is kept out of group_values, which
    # holds only the caller's group, and added when the query is built (see
    # JoinAliases#build_arel), so nothing inspecting a relation's group
    # mistakes the sort's for the caller's, and #resort clears it with the
    # sort's joins.
    def sort_group_value
      @values.fetch(:sort_group, false)
    end

    def sort_group_value=(value)
      assert_modifiable!
      @values[:sort_group] = value
    end

    def sort_for_column(column, options)
      direction, nulls = sort_direction_and_nulls(options)

      if direction == 'desc'
        self.order(Arel::Nodes::Descending.new(column, nulls))
      elsif direction == 'asc'
        self.order(Arel::Nodes::Ascending.new(column, nulls))
      else
        raise InvalidSort.new("Unknown ordering #{direction}")
      end
    end

    # The sort key lives only in the ORDER BY — nothing is added to the
    # select list. That keeps the ORDER BY self-contained (so pluck/ids,
    # which replace the select list, keep the sort), leaves the caller's
    # select untouched, and means loaded records carry exactly their own
    # attributes (a selected join column would overwrite a same-named
    # attribute on the base table).
    #
    # LEFT JOIN the association and order by the requested column. An
    # association whose join gives at most one row per record (see
    # #sort_join_singular?) is ordered by the column itself:
    #
    #   SELECT properties.*
    #   FROM properties
    #   LEFT JOIN landlords ON landlords.id = properties.landlord_id
    #   ORDER BY landlords.name ASC
    #
    # Any other association can join several rows per record, so the
    # sort groups by this table's primary key — so rows don't fan /
    # duplicate and records with an empty collection still appear — and
    # orders by an aggregate of the requested column:
    #
    #   SELECT properties.*
    #   FROM properties
    #   LEFT JOIN properties_tags ON properties_tags.property_id = properties.id
    #   LEFT JOIN tags ON tags.id = properties_tags.tag_id
    #   GROUP BY properties.id
    #   ORDER BY MIN(tags.name) ASC
    #
    # Ascending keys each record by its smallest member (MIN), descending
    # by its largest (MAX) — the member you'd expect to see first in that
    # direction. Toggling asc/desc therefore re-keys multi-value records
    # rather than strictly reversing the list.
    #
    # A key that is an association of the association's model, rather
    # than a column, sorts through it, to any depth:
    #
    #   Account.sort(property: {landlord: {id: :asc}})
    #
    # joins properties, then the property's landlord, and orders by the
    # landlord's id. The path decides as one association would: ordered by
    # the column itself if every step is singular, grouped and aggregated
    # if any step can join several rows.
    def sort_for_relation(relation, options)
      orders = []
      paths = []
      sort_relation_orders([reflect_on_association(relation)], options, paths) { |order| orders << order }

      # The orders go straight into order_values: order would also add the
      # association's table to references_values, and as the sort's join is
      # aliased (see JoinAliases#build_joins), Rails would take the table
      # for one that isn't joined and eager load an includes.
      resource = spawn
      resource.order_values |= orders
      # The sort's own LEFT OUTER JOINs, added when the query is built:
      # one per path that doesn't continue into another, as a nested Hash
      # ({property: :landlord}) for a path through more than one
      # association. Rails' JoinDependency merges the paths' shared steps
      # into one join.
      resource.sort_joins_values |= paths.reject { |path| paths.any? { |other| other.size > path.size && other.first(path.size) == path } }
        .map { |path| path.map(&:name).reverse.inject { |nested, name| {name => nested} } }
      # For a path that can join several rows per record, the GROUP BY the
      # primary key that collapses the joined, fanned-out rows to one per
      # record, also added when the query is built.
      resource.sort_group_value = true unless paths.all? { |path| sort_path_singular?(path) }
      resource
    end

    # Yields the order for each column sorted through +path+, the
    # reflections from the sorted model to the association whose columns
    # +options+ name, recursing into the associations +options+ names, and
    # adds each path it visits to +paths+.
    def sort_relation_orders(path, options, paths, &block)
      reflection = path.last
      klass = reflection.klass
      singular = sort_path_singular?(path)
      paths << path unless paths.include?(path)
      options = [options] if !options.is_a?(Array)

      options.each do |order|
        Array(order).each do |column_name, column_options|
          if !klass.column_names.include?(column_name.to_s)
            association = klass.reflect_on_association(column_name.to_s) if column_name.is_a?(String) || column_name.is_a?(Symbol)
            raise InvalidSort.new("Unknown column or association #{column_name} on #{klass.name}") unless association

            sort_relation_orders(path + [association], column_options, paths, &block)
            next
          end

          # A collection (has_many / has_and_belongs_to_many) wraps the
          # attribute in an Arel::Attributes::Relation so the aggregate
          # references the joined table correctly; a singular association
          # (belongs_to / has_one) uses the plain attribute. Either way the
          # attribute is a JoinedAttribute, pointed at the table (or alias)
          # the path's join actually uses once the query is built.
          column = JoinedAttribute.new(reflection, column_name, path)
          column = Arel::Attributes::Relation.new(column, reflection.name) if reflection.collection?

          direction, nulls = sort_direction_and_nulls(column_options)

          # A singular column is left bare; if the query turns out to be
          # grouped, JoinAliases aggregates it when the query is built.
          order = if direction == 'desc'
            Arel::Nodes::Descending.new(singular ? column : column.maximum, nulls)
          elsif direction == 'asc'
            Arel::Nodes::Ascending.new(singular ? column : column.minimum, nulls)
          else
            raise InvalidSort.new("Unknown ordering #{direction}")
          end

          yield order
        end
      end
    end

    # Whether the relation sorts by an association that can join more than
    # one row per record, through any step of its path: the sorts that
    # group by the primary key.
    def sorted_by_collection?
      sort_joins_collection?(model, sort_joins_values)
    end

    # Whether any association in +joins+ (sort_joins_values, or a nested
    # part of them, on +klass+) can join more than one row per record.
    def sort_joins_collection?(klass, joins)
      case joins
      when Array
        joins.any? { |join| sort_joins_collection?(klass, join) }
      when Hash
        joins.any? do |name, nested|
          reflection = klass.reflect_on_association(name)
          !sort_join_singular?(reflection) || sort_joins_collection?(reflection.klass, nested)
        end
      else
        !sort_join_singular?(klass.reflect_on_association(joins))
      end
    end

    # Whether every step of +path+ joins at most one row per record.
    def sort_path_singular?(path)
      path.all? { |reflection| sort_join_singular?(reflection) }
    end

    # Whether the association's LEFT OUTER JOIN gives at most one row per
    # record: a belongs_to (or a has_one :through a chain of them) that
    # joins on the target's primary key, so its column can be ordered by
    # directly, without grouping. A has_one doesn't qualify: nothing stops
    # several rows from matching its foreign key, and one with an order
    # scope (has_one :latest_lease, -> { order(...) }) matches all of them
    # by design, since the join can't apply the scope's order and limit.
    def sort_join_singular?(reflection)
      if reflection.through_reflection?
        sort_join_singular?(reflection.through_reflection) && sort_join_singular?(reflection.source_reflection)
      else
        reflection.belongs_to? && !reflection.polymorphic? &&
          Array(reflection.association_primary_key).map(&:to_s) == Array(reflection.klass.primary_key).map(&:to_s)
      end
    end

    # Whether a DISTINCT relation sorted only by singular associations is
    # grouped by its primary key when the query is built (see
    # JoinAliases#build_arel). Postgres rejects the bare ORDER BY column
    # under SELECT DISTINCT, and the DISTINCT can't simply be dropped: a
    # caller's own join may repeat rows. Grouping keeps one row per record,
    # as the DISTINCT would, and lets it be dropped as for a collection sort.
    def groups_singular_sort?
      distinct_value && sort_joins_values.any? && !sort_group_value && group_values.empty?
    end

    # Whether the sort groups the query by the primary key when it's built:
    # a sort by a collection (alone or with singular associations), or a
    # DISTINCT sort by singular associations only.
    def sort_groups_by_primary_key?
      sort_group_value || groups_singular_sort?
    end

    # Whether the query is grouped by the primary key alone, so each record
    # is one row: the sort's GROUP BY, with no group of the caller's but
    # the primary key.
    def grouped_by_sort?
      sort_groups_by_primary_key? && group_values.all? { |value| primary_key_group?(value) }
    end

    # Whether a group value is the model's primary key: the attribute, or
    # its name, bare or qualified with the table's.
    def primary_key_group?(value)
      primary_key = model.primary_key
      if value.is_a?(Arel::Attributes::Attribute)
        value.relation == model.arel_table && value.name.to_s == primary_key
      else
        [primary_key, "#{model.table_name}.#{primary_key}"].include?(value.to_s.delete('"'))
      end
    end

  end

  module Sort
    # A column of a sorted association. The sort's joins are aliased
    # sort_<table>, numbered when a query joins a table more than once (a
    # second belongs_to to the same model, a scoped has_many, a self-join,
    # two sorts or two paths by the same table) — and which number a join
    # gets depends on every join in the final query, so the sort can't name
    # the table up front. This stands in for the column until the query is
    # built, when JoinAliases swaps in the association's actual table. The
    # path of associations to it (the reflections from the sorted model to
    # +reflection+) is part of its identity, so sorts on two associations,
    # or two paths, to the same table aren't deduplicated as one.
    class JoinedAttribute < Arel::Attributes::Attribute
      attr_reader :reflection, :path

      def initialize(reflection, name, path = [reflection])
        super(reflection.klass.arel_table, name)
        @reflection = reflection
        @path = path
      end

      def eql?(other)
        super && path == other.path
      end
      alias == eql?

      def hash
        [super, path].hash
      end
    end

    # The alias tracker the sort's joins are built with, so every table
    # they join, the association's and any join table or through table, is
    # aliased "sort_<table>", numbered as Rails numbers its own aliases when
    # the name is already taken. Rails would use the table's own name when
    # the query hasn't joined it yet. AliasTracker.create builds it with
    # new, so SortAliasTracker.create returns one of these.
    class SortAliasTracker < ActiveRecord::Associations::AliasTracker
      def aliased_table_for(arel_table, table_name = nil)
        aliased_name = table_alias_for("sort_#{table_name || arel_table.name}")
        count = aliases[aliased_name] += 1
        aliased_name = "#{truncate(aliased_name)}_#{count}" if count > 1
        arel_table.alias(aliased_name)
      end
    end

    module JoinAliases
      # ActiveRecord < 8.1's update_all and delete_all group the statement's
      # subquery by group_values rather than by the built query's GROUP BY,
      # so the sort's is handed to them there.
      # TODO: drop once Rails <= 8.0 is no longer supported.
      if ActiveRecord.version < Gem::Version.new('8.1')
        def update_all(updates)
          sort_group_value ? except(:sort_group).group(model.arel_table[model.primary_key]).update_all(updates) : super
        end

        def delete_all
          sort_group_value ? except(:sort_group).group(model.arel_table[model.primary_key]).delete_all : super
        end
      end

      private

      # Builds the query, recording the sort's join dependencies as
      # build_joins builds them, then points each JoinedAttribute in the
      # ORDER BY at the table its association was joined as. The orders are
      # rebuilt rather than modified: order nodes are shared with every
      # relation chained from this one, and those can join differently.
      #
      # The sort's GROUP BY the primary key is added here, after the
      # caller's group, unless the caller already groups by it.
      def build_arel(...)
        return super if order_values.empty? && !sort_group_value

        @sort_join_dependencies = []
        arel = super
        if sort_groups_by_primary_key? && group_values.none? { |value| primary_key_group?(value) }
          arel.group(model.arel_table[model.primary_key])
        end
        arel.ast.orders.map! { |order| resolve_sort_joins(order, @sort_join_dependencies) }
        # Only a plain DISTINCT: distinct(false) clears whatever quantifier
        # is set, including a DISTINCT ON, which isn't redundant.
        if redundant_sort_distinct? && arel.ast.cores.last.set_quantifier.instance_of?(Arel::Nodes::Distinct)
          arel.distinct(false)
        end
        arel
      ensure
        @sort_join_dependencies = nil
      end

      # Adds the sort's LEFT OUTER JOINs after every other join, as a join
      # dependency of their own: Rails would fold them into a join of the
      # same association the caller asked for, which may be filtered (or
      # an INNER JOIN), and the sort has to see every associated row.
      #
      # The sort's joins are private to the sort: every table they join is
      # aliased "sort_<table>" (see SortAliasTracker), so a condition,
      # select, order or group that refers to a table has to come from a
      # join of the caller's, and the sort's joins can be dropped from a
      # calculation without changing which records it sees. The alias
      # tracker starts from all the joins already built, so an alias
      # already taken there gets a number ("sort_tags_2"). The tracker gets
      # a copy of the joins, as it counts them lazily and the sort's are
      # added to join_sources after.
      def build_joins(join_sources, aliases = nil, *)
        join_sources = super
        return join_sources if sort_joins_values.empty?

        join_dependency = construct_join_dependency(sort_joins_values, Arel::Nodes::OuterJoin)
        # As Relation#alias_tracker, with the sort's tracker.
        tracker = SortAliasTracker.create(model.connection_pool, table.name, join_sources.dup, aliases)
        join_sources.concat(join_dependency.join_constraints([], tracker, []))
        @sort_join_dependencies&.push(join_dependency)
        join_sources
      end

      # A relation sort groups by the primary key, so each record is already
      # one row and a DISTINCT over a select list that carries that key
      # removes nothing — but Postgres rejects it, because the ORDER BY
      # aggregate isn't in the select list of a SELECT DISTINCT. Callers add
      # DISTINCT to remove the duplicates a collection filter's join causes,
      # which the grouping removes anyway, so it's dropped from the query.
      # A select list that leaves the key out (pluck(:name)) could have
      # duplicates only DISTINCT removes; that still raises rather than
      # return them.
      def redundant_sort_distinct?
        return false unless distinct_value && grouped_by_sort?

        return true if select_values.empty?

        primary_key = model.primary_key
        select_values.any? do |value|
          if value.is_a?(Arel::Attributes::Attribute)
            value.relation == model.arel_table && (value.name.to_s == primary_key || value.name.to_s == '*')
          else
            [primary_key, '*', "#{model.table_name}.#{primary_key}", "#{model.table_name}.*"].include?(value.to_s.delete('"'))
          end
        end
      end

      def resolve_sort_joins(node, join_dependencies)
        case node
        when Arel::Nodes::Ordering
          expr = resolve_sort_joins(node.expr, join_dependencies)
          # A singular association's column, ordered bare (see
          # sort_for_relation). In a grouped query — a collection sort, the
          # caller's own group, or a DISTINCT singular sort — PostgreSQL only
          # accepts it aggregated, and its one row per record makes MIN and
          # MAX the column itself.
          if node.expr.is_a?(JoinedAttribute) && (!group_values.empty? || sort_groups_by_primary_key?)
            expr = node.is_a?(Arel::Nodes::Descending) ? expr.maximum : expr.minimum
          end
          rebuild_sort_node(node, :expr, expr)
        when JoinedAttribute
          table = sort_join_table(node.path, join_dependencies)
          raise InvalidSort.new("Can't find the join for #{node.path.map(&:name).join('.')} to sort by") unless table
          table[node.name]
        when Arel::Attributes::Relation
          rebuild_sort_node(node, :relation, resolve_sort_joins(node.relation, join_dependencies))
        when Arel::Nodes::Unary
          rebuild_sort_node(node, :expr, resolve_sort_joins(node.expr, join_dependencies))
        when Arel::Nodes::Function
          rebuild_sort_node(node, :expressions, node.expressions.map { |e| resolve_sort_joins(e, join_dependencies) })
        else
          node
        end
      end

      def rebuild_sort_node(node, attribute, value)
        return node if node.public_send(attribute) == value

        node = node.dup
        node.public_send(:"#{attribute}=", value)
        node
      end

      # The table of the sort's own join of the last association in +path+,
      # found by following the path down from the sort's join root — never
      # the caller's or an eager load's join, which may be filtered, nor
      # the same association joined through another path.
      def sort_join_table(path, join_dependencies)
        join_dependencies.each do |join_dependency|
          join = path.inject(join_dependency.send(:join_root)) do |parent, reflection|
            parent.children.find do |child|
              child.reflection.name == reflection.name && child.reflection.active_record == reflection.active_record
            end or break
          end
          return join.table if join&.table
        end
        nil
      end
    end

    module Calculations
      # A sort by a collection groups by the primary key and LEFT JOINs the
      # collection, so aggregates would see grouped, fanned-out rows: count
      # returns a per-group Hash, and sum/average weigh a record once per
      # collection member. But a relation sort is order-only — records are
      # never added or removed — so every aggregate has a well-defined
      # answer: compute it over the base table restricted to the sorted
      # relation's (distinct) primary keys. User joins and conditions still
      # apply inside the subquery, and a user-added group falls through to
      # the standard grouped behavior. The subquery keeps the group and
      # order so a limit or offset picks the same records loading would,
      # rather than counting off fanned-out, unordered rows. The outer query
      # is unscoped: the subquery already carries whatever default scope the
      # relation kept, and must not have one it removed put back. An async
      # calculation (async_count, async_sum, ...) runs that outer query
      # asynchronously, so it returns a promise as Rails' own does.
      #
      # A sort by only singular associations neither groups nor fans out,
      # so Rails' own calculations already give the answer they would
      # without the sort.
      #
      # A plain count (count, count(:all), async_count) doesn't need the
      # override either: how many records a relation has doesn't depend on
      # their order, so it's counted without the sort (see
      # #count_without_sort).
      #
      # A calculation grouped by the caller (group(:name).count) is computed
      # without a collection sort at all (see #calculate_without_sort).
      def calculate(operation, column_name)
        if sort_group_value && !group_values.empty?
          calculate_without_sort(operation, column_name)
        elsif count_without_sort?(operation, column_name)
          count_without_sort
        elsif sort_calculation_override?(operation, column_name)
          relation = model.unscoped.where(model.primary_key => except(:select).select(model.primary_key))
          # A DISTINCT applies to the calculated column (count(:col),
          # sum, average), not only to the records, so it carries over.
          relation = relation.distinct if distinct_value
          relation.async! if @async
          relation.calculate(operation, column_name)
        else
          super
        end
      end

      private

      # A calculation grouped by the caller on a relation sorted by a
      # collection is the same calculation without the sort: its joins, its
      # GROUP BY and its order are dropped, and Rails calculates the rest,
      # the caller's joins, conditions, group, having, order and limit:
      #
      #   Property.sort(tags: :name).group(:name).count
      #   # => SELECT COUNT(*) AS count_all, properties.name AS properties_name
      #   #    FROM properties GROUP BY properties.name
      #
      # The sort orders records, which a grouped calculation doesn't return,
      # and with the sort's joins and GROUP BY each group would be counted
      # once per record and associated row, keyed by more columns than
      # Rails' group_values say. Nothing else can refer to the sort's joins
      # (see JoinAliases#build_joins), so dropping them changes nothing else.
      def calculate_without_sort(operation, column_name)
        relation = except(:sort_joins, :sort_group)
        relation.order_values = order_values.reject { |order| sort_join_order?(order) }
        relation.async! if @async
        relation.calculate(operation, column_name)
      end

      # Whether an order is a sort's by an association, which refers to the
      # sort's join (see JoinedAttribute).
      def sort_join_order?(node)
        case node
        when JoinedAttribute then true
        when Arel::Attributes::Relation then sort_join_order?(node.relation)
        when Arel::Nodes::Unary then sort_join_order?(node.expr)
        when Arel::Nodes::Function then node.expressions.any? { |expression| sort_join_order?(expression) }
        else false
        end
      end

      # The relation values a count without the sort knows how to keep.
      # A relation with any other (a having, a lock, a DISTINCT ON, or one
      # this gem doesn't know about) is counted through the override, as
      # before.
      COUNT_WITHOUT_SORT_VALUES = [
        :where, :from, :joins, :left_outer_joins, :includes, :eager_load,
        :preload, :references, :with, :with_recursive, :limit, :offset,
        :select, :distinct, :order, :reordering, :reverse_order, :group,
        :sort_joins, :sort_group, :extending, :unscope, :readonly, :strict_loading,
        :create_with, :skip_query_cache, :annotate, :optimizer_hints
      ].freeze

      # The values a count without the sort drops: the sort's joins, ORDER
      # BY and GROUP BY, and the select list and DISTINCT, as the count
      # picks its own (the override counted the primary keys too). Nothing
      # else can refer to the sort's joins (see JoinAliases#build_joins).
      COUNT_WITHOUT_SORT_SKIPS = [:select, :distinct, :order, :reordering, :reverse_order, :group, :sort_group, :sort_joins].freeze

      # Whether a count goes through #count_without_sort: a count of the
      # records (not count(:col)) on a relation sorted by a collection and
      # grouped only by the sort.
      def count_without_sort?(operation, column_name)
        operation.to_s == 'count' && (column_name.nil? || column_name.to_s == 'all') &&
          model.primary_key.is_a?(String) && sort_group_value && group_values.empty? &&
          @values.all? { |key, value| COUNT_WITHOUT_SORT_VALUES.include?(key) || value.blank? }
      end

      # A relation sort never adds or removes records: its joins are LEFT
      # OUTER JOINs, and a collection sort's GROUP BY only collapses the
      # rows they, or a join of the caller's, fan out, so each record loads
      # once. A count of the records is therefore the count of the
      # relation's distinct primary keys without the sort's joins, GROUP BY
      # and ORDER BY:
      #
      #   Property.sort(tags: :name).count
      #   # => SELECT COUNT(*) FROM properties
      #
      #   Property.joins(:addresses).sort(tags: :name).count
      #   # => SELECT COUNT(DISTINCT properties.id) FROM properties
      #   #      INNER JOIN addresses ON addresses.property_id = properties.id
      #
      # A page has as many records as its window of the records, whatever
      # their order, so it's counted without the order too:
      # SELECT COUNT(*) FROM (SELECT 1 ... LIMIT n OFFSET m), or, over
      # distinct records, SELECT COUNT(count_column) FROM (SELECT DISTINCT
      # properties.id AS count_column ... LIMIT n OFFSET m).
      #
      # The primary keys are counted DISTINCT when anything else could
      # repeat a record's row: a join of the caller's (joins,
      # left_outer_joins, an eager load) or a FROM.
      def count_without_sort
        relation = except(*COUNT_WITHOUT_SORT_SKIPS)
        if joins_values.any? || left_outer_joins_values.any? || includes_values.any? ||
            eager_load_values.any? || !from_clause.empty?
          relation = relation.distinct
        end

        relation.async! if @async
        relation.calculate(:count, relation.distinct_value ? model.primary_key : :all)
      end

      # Whether a calculation goes through the override above rather than
      # Rails' own.
      #
      # A collection sort's grouping and fanned-out rows always need it.
      #
      # A sort by only singular associations doesn't fan out, and Rails'
      # own count gives the right answer for it in every case, and fast: it
      # counts a page through a subquery, and a DISTINCT through
      # COUNT(DISTINCT pk) or a SELECT DISTINCT subquery without the order.
      # Rails' other calculations don't: sum, average, minimum, maximum and
      # count(:col) put a LIMIT/OFFSET on the one-row aggregate (so a page
      # sums every record, and a later page gives 0 or nil), and on a
      # DISTINCT relation they aren't computed over the distinct records
      # (or, for count(:col) on a page, aren't valid SQL). Those use the
      # override when the relation is DISTINCT or paged.
      def sort_calculation_override?(operation, column_name)
        return sort_group_value if sorted_by_collection?
        return false unless sort_joins_values.any? && group_values.empty?
        return false if operation.to_s == 'count' && (column_name.nil? || column_name.to_s == 'all')

        distinct_value || !limit_value.nil? || !offset_value.nil?
      end
    end

    module Merger
      # Carries the sort's joins through merge, alongside the order and
      # group Rails merges itself. Only from a relation on the same model:
      # a collection sort groups by its model's primary key, which a
      # relation on another model can't be grouped by, so a sort merged in
      # from one raises InvalidSort when the query is built.
      def merge
        super
        if other.model == relation.model && !other.sort_joins_values.empty?
          relation.sort_joins_values |= other.sort_joins_values
          relation.sort_group_value = true if other.sort_group_value
        end
        relation
      end
    end
  end
end

ActiveRecord::Relation.prepend(ActiveRecord::Sort::Calculations)
ActiveRecord::Relation.prepend(ActiveRecord::Sort::JoinAliases)
ActiveRecord::Relation::Merger.prepend(ActiveRecord::Sort::Merger)
