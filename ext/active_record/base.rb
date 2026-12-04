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
    # With no ordering, or a blank one, its order is removed, as
    # +reorder(nil)+ does. A +default_order+ (Rails 8.2+) still applies when
    # the relation has no other order, as it does after +reorder(nil)+.
    def resort(*ordering)
      resource = reorder(nil)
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
    def sort_for_relation(relation, options)
      resource = self
      relation = reflect_on_association(relation)
      options = [options] if !options.is_a?(Array)

      # LEFT JOIN the association, group by this table's primary key — so
      # rows don't fan / duplicate and records with an empty collection
      # still appear — and order by an aggregate of the requested column:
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
      options.each do |order|
        Array(order).each do |column_name, column_options|
          if !relation.klass.column_names.include?(column_name.to_s)
            raise InvalidSort.new("Unknown column #{column_name}")
          end

          # A collection (has_many / has_and_belongs_to_many) wraps the
          # attribute in an Arel::Attributes::Relation so the aggregate
          # references the joined table correctly; a singular association
          # (belongs_to / has_one) uses the plain attribute. Either way the
          # attribute is a JoinedAttribute, pointed at the table (or alias)
          # the association's join actually uses once the query is built.
          column = JoinedAttribute.new(relation, column_name)
          column = Arel::Attributes::Relation.new(column, relation.name) if relation.collection?

          direction, nulls = sort_direction_and_nulls(column_options)

          order = if direction == 'desc'
            Arel::Nodes::Descending.new(column.maximum, nulls)
          elsif direction == 'asc'
            Arel::Nodes::Ascending.new(column.minimum, nulls)
          else
            raise InvalidSort.new("Unknown ordering #{direction}")
          end

          resource = resource.left_outer_joins(relation.name)
          resource = resource.order(order)
        end
      end

      # Group by the primary key so the aggregate collapses the joined,
      # fanned-out rows to one per record. Every relation sort adds this,
      # so only add it once: ActiveRecord < 8.1's group! appends rather
      # than unioning, which would leave a duplicate [pk, pk] that trips
      # the count override's group_values check below.
      # TODO: once Rails <= 8.0 is no longer supported, group! unions on
      # its own — drop the include? guard and just group(primary_key).
      primary_key = klass.arel_table[klass.primary_key]
      resource = resource.group(primary_key) unless resource.group_values.include?(primary_key)
      # Tag the relation for the count override below. Chained relations
      # are built with clone, which copies instance variables, so the tag
      # survives further chaining.
      resource.instance_variable_set(:@sorted_by_relation, true)
      resource
    end

  end

  module Sort
    # A column of a sorted association. Rails aliases a table it joins more
    # than once — a second belongs_to to the same model, a scoped has_many,
    # a self-join, or a table the caller already joined — and which join
    # gets the alias depends on every join in the final query, so the sort
    # can't name the table up front. This stands in for the column until
    # the query is built, when JoinAliases swaps in the association's
    # actual table. The reflection is part of its identity, so sorts on two
    # associations to the same table aren't deduplicated as one.
    class JoinedAttribute < Arel::Attributes::Attribute
      attr_reader :reflection

      def initialize(reflection, name)
        super(reflection.klass.arel_table, name)
        @reflection = reflection
      end

      def eql?(other)
        super && reflection == other.reflection
      end
      alias == eql?

      def hash
        [super, reflection].hash
      end
    end

    module JoinAliases
      def construct_join_dependency(associations, join_type) # :nodoc:
        join_dependency = super
        @sort_join_dependencies << join_dependency if @sort_join_dependencies
        join_dependency
      end

      private

      # Builds the query, recording the join dependencies Rails constructs
      # for it, then points each JoinedAttribute in the ORDER BY at the
      # table its association was joined as. The orders are rebuilt rather
      # than modified: order nodes are shared with every relation chained
      # from this one, and those can join differently.
      def build_arel(...)
        return super if order_values.empty?

        @sort_join_dependencies = []
        arel = super
        # Plus those built beforehand, as eager loading and merge do.
        join_dependencies = @sort_join_dependencies +
          (joins_values + left_outer_joins_values).grep(ActiveRecord::Associations::JoinDependency)
        arel.ast.orders.map! { |order| resolve_sort_joins(order, join_dependencies) }
        arel.distinct(false) if redundant_sort_distinct?
        arel
      ensure
        @sort_join_dependencies = nil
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
        return false unless @sorted_by_relation && distinct_value
        return false unless group_values == [klass.arel_table[klass.primary_key]]

        select_values.empty? || select_values.any? { |value| selects_primary_key?(value) }
      end

      def selects_primary_key?(value)
        primary_key = klass.primary_key
        if value.is_a?(Arel::Attributes::Attribute)
          value.relation == klass.arel_table && (value.name.to_s == primary_key || value.name.to_s == '*')
        else
          [primary_key, '*', "#{klass.table_name}.#{primary_key}", "#{klass.table_name}.*"].include?(value.to_s.delete('"'))
        end
      end

      def resolve_sort_joins(node, join_dependencies)
        case node
        when JoinedAttribute
          table = sort_join_table(node.reflection, join_dependencies)
          raise InvalidSort.new("Can't find the join for #{node.reflection.name} to sort by") unless table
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

      # The table of a top-level join of the association. Every join of it
      # (the sort's own LEFT JOIN, the caller's, an eager load's) has the
      # same conditions, so the first found will do.
      def sort_join_table(reflection, join_dependencies)
        join_dependencies.each do |join_dependency|
          join_dependency.send(:join_root).children.each do |join|
            if join.table && join.reflection.name == reflection.name && join.reflection.active_record == reflection.active_record
              return join.table
            end
          end
        end
        nil
      end
    end

    module Calculations
      # sort_for_relation groups by the primary key and LEFT JOINs the
      # relation, so aggregates would see grouped, fanned-out rows: count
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
      def calculate(operation, column_name)
        if @sorted_by_relation && group_values == [klass.arel_table[klass.primary_key]]
          relation = klass.unscoped.where(klass.primary_key => except(:select).select(klass.primary_key))
          relation.async! if @async
          relation.calculate(operation, column_name)
        else
          super
        end
      end
    end
  end
end

ActiveRecord::Relation.prepend(ActiveRecord::Sort::Calculations)
ActiveRecord::Relation.prepend(ActiveRecord::Sort::JoinAliases)
