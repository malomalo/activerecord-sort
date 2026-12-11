# frozen_string_literal: true

require 'active_record'
require 'arel/extensions'

require File.expand_path(File.join(__FILE__, '../../../ext/active_record/base'))

module ActiveRecord::Sort
  # The sort_on DSL, extended onto ActiveRecord::Base. Kept apart from
  # ActiveRecord::Sort itself, which holds the relation methods prepended
  # onto QueryMethods.
  module ClassMethods

    def inherited(subclass)
      super
      subclass.instance_variable_set('@sorts', HashWithIndifferentAccess.new)
    end

    def sorts
      @sorts ||= HashWithIndifferentAccess.new
    end

    def sort_on(name, dependent_joins = nil, &block)
      sorts[name.to_s] = { joins: dependent_joins, block: block }
    end

  end
end

ActiveRecord::Base.extend(ActiveRecord::Sort::ClassMethods)
ActiveRecord::QueryMethods.prepend(ActiveRecord::Sort)
ActiveRecord::Querying.delegate :sort, :resort, to: :all