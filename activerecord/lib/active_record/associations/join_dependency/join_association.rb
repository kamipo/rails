# frozen_string_literal: true

require "active_record/associations/join_dependency/join_part"
require "active_support/core_ext/array/extract"

module ActiveRecord
  module Associations
    class JoinDependency # :nodoc:
      class JoinAssociation < JoinPart # :nodoc:
        attr_reader :reflection, :tables
        attr_accessor :table

        def initialize(reflection, children)
          super(reflection.klass, children)

          @reflection = reflection
        end

        def match?(other)
          return true if self == other
          super && reflection == other.reflection
        end

        def join_constraints(foreign_table, foreign_klass, join_type, alias_tracker)
          joins = []
          chain = []

          reflection_chain = reflection.chain
          reflection_chain.each_with_index do |reflection, index|
            table, terminated = yield reflection, reflection_chain.drop(index)
            @table ||= table

            if terminated
              foreign_table, foreign_klass = table, reflection.klass
              break
            end

            chain << [reflection, table]
          end

          # The chain starts with the target table, but we want to end with it here (makes
          # more sense in this context), so we reverse
          chain.reverse_each do |reflection, table|
            klass = reflection.klass

            scope = reflection.join_scope(table, foreign_table, foreign_klass)

            if scope.distinct_on_values.any?
              raise ArgumentError, "Cannot join or eager load the association '#{reflection.name}', its scope uses distinct_on. Use preload instead."
            end

            unless scope.references_values.empty?
              associations = scope.eager_load_values | scope.includes_values

              unless associations.empty?
                scope.joins! scope.construct_join_dependency(associations, Arel::Nodes::OuterJoin)
              end
            end

            lateral = lateral_join?(scope, table, alias_tracker)

            # The order an association falls back on picks the rows a `LIMIT`
            # of its own keeps, and the subquery is where that limit is.
            if lateral && (fallback_order = reflection.options[:fallback_order]).present?
              scope = scope.fallback_order(fallback_order)
            end

            # A plain join takes only the scope's `ON` clause, so a `lock` of
            # its own has never reached the query: there is no locking the
            # rows of one side of an outer join, and PostgreSQL says so. Leave
            # it behind here as well, rather than have the subquery start
            # locking rows the same query did not lock before.
            scope = scope.except(:lock) if lateral && scope.lock_value

            # Build the scope with a copy of the aliases, and keep the copy only
            # if its joins are used below. Otherwise the tables of the unused
            # joins would make later joins of the same tables use an alias.
            aliases = alias_tracker.aliases
            unless scope.joins_values.empty? && scope.left_outer_joins_values.empty?
              aliases = aliases.dup
            end
            arel = scope.arel(aliases)

            if lateral
              # A plain join takes only the `ON` clause from the scope, which
              # cannot express a `LIMIT`/`OFFSET` per owner. Run the whole
              # scope once per row of the foreign table instead, correlated on
              # the join keys, so its `ORDER BY` comes along.
              joins << join_type.new(
                Arel::Nodes::TableAlias.new(Arel::Nodes::Lateral.new(arel.ast), table.name),
                Arel::Nodes::On.new(Arel::Nodes::True.new)
              )
            else
              nodes = arel.constraints.first

              if nodes.is_a?(Arel::Nodes::And)
                others = nodes.children.extract! do |node|
                  !Arel.fetch_attribute(node) { |attr| attr.relation.name == table.name }
                end
              end

              joins << join_type.new(table, Arel::Nodes::On.new(nodes))

              if others && !others.empty?
                joins.concat arel.join_sources
                append_constraints(joins.last, others)
                alias_tracker.aliases.replace(aliases) unless aliases.equal?(alias_tracker.aliases)
              end
            end

            # The current table in this iteration becomes the foreign table in the next
            foreign_table, foreign_klass = table, klass
          end

          joins
        end

        # Columns on the associated table used to detect a match in an outer join.
        def destination_key(parent_klass)
          first, adjacent = reflection.chain
          first.association_route_for_join(adjacent&.klass || parent_klass, destination_class: base_klass).destination_key
        end

        def readonly?
          return @readonly if defined?(@readonly)

          @readonly = reflection.scope && reflection.scope_for(base_klass.unscoped).readonly_value
        end

        def strict_loading?
          return @strict_loading if defined?(@strict_loading)

          @strict_loading = reflection.scope && reflection.scope_for(base_klass.unscoped).strict_loading_value
        end

        private
          # Running the scope once per owner takes a `LATERAL` subquery it can
          # be put in whole. Without `limits_per_record`, or where the scope
          # cannot, its `LIMIT`/`OFFSET` is dropped from the join and every
          # row comes back.
          def lateral_join?(scope, table, alias_tracker)
            return false unless reflection.limits_per_record?
            return false unless scope.limit_value || scope.offset_value

            # Nothing to say about a query of ours that opted out: the limit
            # is applied where the records it picks for are loaded.
            return false unless alias_tracker.limits_per_record?

            reason = no_lateral_join_reason(alias_tracker)
            return true unless reason

            Associations.warn_scope_limits_ignored(reason)
            false
          end

          def no_lateral_join_reason(alias_tracker)
            unless alias_tracker.supports_lateral_joins?
              return "#{base_klass.with_connection(&:adapter_name)} has no LATERAL subquery to apply it with"
            end

            association = "#{reflection.active_record.name}##{reflection.name}"

            # An association joined through this one shares its join, where
            # the records a chain passes through are not the ones a limit of
            # this one picks for.
            if alias_tracker.joined_through?(reflection)
              return "another association is joined through #{association}"
            end

            # A limit anywhere in a chain is merged into its first link,
            # where the table joined before it owns neither the limit nor the
            # records it picks, so correlating it there would pick the wrong
            # rows. Applying it per record of the table that does own it
            # takes more than a subquery for that link.
            if reflection.through_reflection?
              return "the scope of #{association} is on a through association"
            end

            nil
          end

          def append_constraints(join, constraints)
            if join.is_a?(Arel::Nodes::StringJoin)
              join_string = Arel::Nodes::And.new(constraints.unshift join.left)
              join.left = join_string
            else
              right = join.right
              right.expr = Arel::Nodes::And.new(constraints.unshift right.expr)
            end
          end
      end
    end
  end
end
