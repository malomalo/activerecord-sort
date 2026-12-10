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
    # attributes.
    def sort_for_relation(relation, options)
      resource = self
      relation = reflect_on_association(relation)
      options = [options] if !options.is_a?(Array)

      # Order by a correlated subquery that aggregates the requested column
      # over all of the record's associated rows:
      #
      #   SELECT properties.*
      #   FROM properties
      #   ORDER BY (
      #     SELECT MIN(tags.name) FROM properties_tags
      #     INNER JOIN tags ON tags.id = properties_tags.tag_id
      #     WHERE properties_tags.property_id = properties.id
      #   ) ASC
      #
      # Ascending keys each record by its smallest member (MIN), descending
      # by its largest (MAX) — the member you'd expect to see first in that
      # direction. Toggling asc/desc therefore re-keys multi-value records
      # rather than strictly reversing the list. A record with no
      # associated rows gets a NULL key.
      options.each do |order|
        Array(order).each do |column_name, column_options|
          if !relation.klass.column_names.include?(column_name.to_s)
            raise InvalidSort.new("Unknown column #{column_name}")
          end

          direction, nulls = sort_direction_and_nulls(column_options)

          order = if direction == 'desc'
            Arel::Nodes::Descending.new(sort_subquery(relation, column_name, :maximum), nulls)
          elsif direction == 'asc'
            Arel::Nodes::Ascending.new(sort_subquery(relation, column_name, :minimum), nulls)
          else
            raise InvalidSort.new("Unknown ordering #{direction}")
          end

          resource = resource.order(order)
        end
      end

      resource
    end

    private

    # The subquery aggregating +column_name+ over a record's rows of
    # +reflection+. The association is joined the way Rails joins it for
    # +joins+ — a JoinDependency rooted at this model's table, so the
    # reflection's scope, the target's default scope and STI condition, a
    # polymorphic type column and every step of a :through chain or HABTM
    # join table are all in the conditions. Its first join's table becomes
    # the subquery's FROM and that join's ON its WHERE; that condition is
    # the one naming the outer table, so it's what correlates the subquery
    # with the outer row. The rest of the chain stays joined. Inner joins
    # throughout: the aggregate ignores the NULL rows a LEFT JOIN would add,
    # and a record with no rows gets NULL either way.
    #
    # The subquery is a scope of its own, so its tables can share names
    # with the outer query's joins: inside it, they hide those. The one
    # outer name it uses is this model's table, so the alias tracker starts
    # with that table counted and a self-referential association, or a
    # chain passing back through this table, gets an alias instead.
    def sort_subquery(reflection, column_name, aggregate)
      join_dependency = construct_join_dependency([reflection.name], Arel::Nodes::InnerJoin)
      first_join, *joins = join_dependency.join_constraints([], alias_tracker, [])
      target = join_dependency.send(:join_root).children.first.table

      subquery = Arel::SelectManager.new(first_join.left)
      subquery.join_sources.concat(joins)
      subquery.where(first_join.right.expr)
      subquery.project(target[column_name].public_send(aggregate))
      SortSubquery.new(subquery.ast)
    end
  end

  module Sort
    # The parenthesized subquery a relation sort orders by. Its own class
    # so a grouped calculation can recognize and drop it (see Calculations).
    class SortSubquery < Arel::Nodes::Grouping
    end

    module Calculations
      private

      # A grouped calculation (group(:name).count) keeps the relation's
      # order, but a relation sort's subquery is correlated with each
      # record's primary key, which isn't grouped — PostgreSQL rejects it
      # ("subquery uses ungrouped column"), and a per-record key wouldn't
      # order the groups anyway. Those orders are dropped from it.
      def execute_grouped_calculation(...)
        sort_orders = order_values.select { |order| order.is_a?(Arel::Nodes::Ordering) && order.expr.is_a?(SortSubquery) }
        return super if sort_orders.empty?

        relation = spawn
        relation.order_values -= sort_orders
        relation.send(:execute_grouped_calculation, ...)
      end
    end
  end
end

ActiveRecord::Relation.prepend(ActiveRecord::Sort::Calculations)
