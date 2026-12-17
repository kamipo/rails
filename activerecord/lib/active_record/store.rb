# frozen_string_literal: true

require "active_support/core_ext/hash/indifferent_access"

module ActiveRecord
  # Active Record \Store
  # ====================
  #
  # Store gives you a thin wrapper around serialize for the purpose of storing hashes in a single column.
  # It's like a simple key/value store baked into your record when you don't care about being able to
  # query that store outside the context of a single record.
  #
  # You can then declare accessors to this store that are then accessible just like any other attribute
  # of the model. This is very helpful for easily exposing store keys to a form or elsewhere that's
  # already built around just accessing attributes on the model.
  #
  # Every accessor comes with the same attribute methods any other attribute has: a
  # query predicate (`key?`), dirty tracking (`key_changed?`, `key_was`, `key_change`,
  # `restore_key!`), the changes made during the last save (`saved_change_to_key?`,
  # `saved_change_to_key`, `key_before_last_save`), and the changes about to be saved,
  # for use in a `before_save` callback (`will_save_change_to_key?`,
  # `key_change_to_be_saved`, `key_in_database`).
  #
  # NOTE: A key has no column of its own, so `key_will_change!` and `clear_key_change`
  # cannot affect what is saved. Use `store_will_change!` and `clear_store_change`.
  #
  # Make sure that you declare the database column used for the serialized store as a text, so there's
  # plenty of room.
  #
  # You can set custom coder to encode/decode your serialized attributes to/from different formats.
  # JSON, YAML, Marshal are supported out of the box. Generally it can be any wrapper that provides `load` and `dump`.
  #
  # NOTE: If you are using structured database data types (e.g. PostgreSQL `hstore`/`json`, MySQL 5.7+
  # `json`, or SQLite 3.38+ `json`) there is no need for the serialization provided by [.store](rdoc-ref:rdoc-ref:ClassMethods#store).
  # Simply use [.store_accessor](rdoc-ref:ClassMethods#store_accessor) instead to generate
  # the accessor methods. Be aware that these columns use a string keyed hash and do not allow access
  # using a symbol.
  #
  # NOTE: The default validations with the exception of `uniqueness` will work.
  # For example, if you want to check for `uniqueness` with `hstore` you will
  # need to use a custom validation to handle it.
  #
  # Examples:
  #
  # ```
  # class User < ActiveRecord::Base
  #   store :settings, accessors: [ :color, :homepage ], coder: JSON
  #   store :parent, accessors: [ :name ], coder: JSON, prefix: true
  #   store :spouse, accessors: [ :name ], coder: JSON, prefix: :partner
  #   store :settings, accessors: [ :two_factor_auth ], suffix: true
  #   store :settings, accessors: [ :login_retry ], suffix: :config
  # end
  #
  # u = User.create!(color: 'black', homepage: '37signals.com', parent_name: 'Mary', partner_name: 'Lily')
  # u.color                          # Accessor stored attribute
  # u.parent_name                    # Accessor stored attribute with prefix
  # u.partner_name                   # Accessor stored attribute with custom prefix
  # u.two_factor_auth_settings       # Accessor stored attribute with suffix
  # u.login_retry_config             # Accessor stored attribute with custom suffix
  # u.settings[:country] = 'Denmark' # Any attribute, even if not specified with an accessor
  #
  # # There is no difference between strings and symbols for accessing custom attributes
  # u.settings[:country]  # => 'Denmark'
  # u.settings['country'] # => 'Denmark'
  #
  # # Dirty tracking
  # u.color = 'green'
  # u.color_changed? # => true
  # u.color_was # => 'black'
  # u.color_change # => ['black', 'green']
  #
  # # Add additional accessors to an existing store through store_accessor
  # class SuperUser < User
  #   store_accessor :settings, :privileges, :servants
  #   store_accessor :parent, :birthday, prefix: true
  #   store_accessor :settings, :secret_question, suffix: :config
  # end
  # ```
  #
  # The stored attribute names can be retrieved using [.stored_attributes](rdoc-ref:rdoc-ref:ClassMethods#stored_attributes).
  #
  # ```
  # User.stored_attributes[:settings] # => [:color, :homepage, :two_factor_auth, :login_retry]
  # ```
  #
  # Overwriting default accessors
  # -----------------------------
  #
  # All stored values are automatically available through accessors on the Active Record
  # object, but sometimes you want to specialize this behavior. This can be done by overwriting
  # the default accessors (using the same name as the attribute) and calling `super`
  # to actually change things.
  #
  # ```
  # class Song < ActiveRecord::Base
  #   # Uses a stored integer to hold the volume adjustment of the song
  #   store :settings, accessors: [:volume_adjustment]
  #
  #   def volume_adjustment=(decibels)
  #     super(decibels.to_i)
  #   end
  #
  #   def volume_adjustment
  #     super.to_i
  #   end
  # end
  # ```
  module Store
    extend ActiveSupport::Concern

    included do
      class << self
        attr_accessor :local_stored_attributes
      end

      @local_store_attribute_definitions = {}
    end

    module ClassMethods
      def inherited(subclass) # :nodoc:
        super
        subclass.instance_variable_set(:@local_stored_attributes, nil)
        subclass.instance_variable_set(:@local_store_attribute_definitions, {})
      end

      def store(store_attribute, options = {})
        coder = build_column_serializer(store_attribute, options[:coder], Object, options[:yaml])
        serialize store_attribute, coder: IndifferentCoder.new(store_attribute, coder)
        store_accessor(store_attribute, options[:accessors], **options.slice(:prefix, :suffix)) if options.has_key? :accessors
      end

      def store_accessor(store_name, *keys, prefix: nil, suffix: nil)
        keys = keys.flatten

        accessor_prefix =
          case prefix
          when String, Symbol
            "#{prefix}_"
          when TrueClass
            "#{store_name}_"
          else
            ""
          end
        accessor_suffix =
          case suffix
          when String, Symbol
            "_#{suffix}"
          when TrueClass
            "_#{store_name}"
          else
            ""
          end

        keys.each do |key|
          accessor_name = resolve_attribute_name("#{accessor_prefix}#{key}#{accessor_suffix}")
          add_store_attribute_definition(accessor_name, Definition.new(store_name.to_s, key.to_s))
        end

        reset_default_attributes

        # assign new store attribute and create new hash to ensure that each class in the hierarchy
        # has its own hash of stored attributes.
        self.local_stored_attributes ||= {}
        self.local_stored_attributes[store_name] ||= []
        self.local_stored_attributes[store_name] |= keys
      end

      def stored_attributes
        parent = superclass.respond_to?(:stored_attributes) ? superclass.stored_attributes : {}
        if local_stored_attributes
          parent.merge!(local_stored_attributes) { |k, a, b| a | b }
        end
        parent
      end

      # The store accessors this class and its ancestors declare, keyed by
      # accessor name.
      def store_attribute_definitions # :nodoc:
        @store_attribute_definitions ||= ActiveSupport::Ractors.make_shareable(apply_store_attribute_definitions)
      end

      # Wraps +set+ for this model, or hands it back unchanged when the model
      # declares no store accessors.
      def wrap_attribute_set(set) # :nodoc:
        definitions = store_attribute_definitions
        definitions.empty? ? set : AttributeSet.new(set, definitions)
      end

      def apply_store_attribute_definitions(collected = {}) # :nodoc:
        if superclass.respond_to?(:apply_store_attribute_definitions, true)
          superclass.send(:apply_store_attribute_definitions, collected)
        end

        collected.merge!(@local_store_attribute_definitions)
      end

      def make_store_attribute_definitions_shareable # :nodoc:
        if superclass.respond_to?(:make_store_attribute_definitions_shareable, true)
          superclass.send(:make_store_attribute_definitions_shareable)
        end

        @local_store_attribute_definitions = ActiveSupport::Ractors.try_make_shareable(@local_store_attribute_definitions)
        store_attribute_definitions
      end

      private
        def add_store_attribute_definition(name, definition)
          @local_store_attribute_definitions = { **@local_store_attribute_definitions, name => definition }
        end

        def reset_default_attributes!
          super
          @store_attribute_definitions = nil
        end
    end

    # Wraps the attribute set of a model that declares store accessors. An
    # accessor has no slot of its own, so it is synthesized here on lookup
    # from the store column backing it; every other name is handed to the
    # wrapped set.
    class AttributeSet # :nodoc:
      # Everything the wrapped set answers that this class does not intercept.
      # A name missing from here raises NoMethodError instead of reaching the
      # set, so it fails loudly rather than skipping the store accessors.
      delegate :accessed, :cast_types, :each_value, :except, :fetch,
               :fetch_value_at, :fetch_value_at!, :include?, :indexes, :key?,
               :keys, :name_at, :read_only?, :reset, :to_h, :to_hash, :values,
               :values_before_type_cast, :values_for_database, :==,
               to: :@set

      def initialize(set, definitions)
        @set = set
        @definitions = definitions
      end

      def [](name)
        virtual_attribute(name) || @set[name]
      end

      def []=(name, attribute)
        # A store accessor is synthesized on lookup and has no slot of its
        # own, so there is nothing to store.
        return attribute if @definitions.key?(name)

        @set[name] = attribute
      end

      def fetch_value(name, &block)
        if virtual = virtual_attribute(name)
          virtual.value(&block)
        else
          @set.fetch_value(name, &block)
        end
      end

      def fetch_value!(name)
        if virtual = virtual_attribute(name)
          virtual.value!
        else
          @set.fetch_value!(name)
        end
      end

      def write_from_database(name, value)
        if virtual = virtual_attribute(name)
          virtual.with_value_from_database(value)
        else
          @set.write_from_database(name, value)
        end
      end

      def write_from_user(name, value)
        if virtual = virtual_attribute(name)
          raise FrozenError, "can't modify frozen attributes" if frozen?
          virtual.with_value_from_user(value)
          value
        else
          @set.write_from_user(name, value)
        end
      end

      def write_cast_value(name, value)
        if virtual = virtual_attribute(name)
          virtual.with_cast_value(value)
        else
          @set.write_cast_value(name, value)
        end
      end

      # Every derivation returns the set itself, so the copy is wrapped again.
      def deep_dup
        self.class.new(@set.deep_dup, @definitions)
      end

      def map(&block)
        self.class.new(@set.map(&block), @definitions)
      end

      def read_only
        self.class.new(@set.read_only, @definitions).freeze
      end

      def writable
        self.class.new(@set.writable, @definitions)
      end

      def freeze
        @set.freeze
        super
      end

      private
        def virtual_attribute(name)
          @definitions[name]&.build_attribute(name, self)
        end
    end

    # Wraps the sets an +AttributeSet::Builder+ makes, which are built from
    # scratch rather than derived from a set that is already wrapped. Every
    # factory the builder has needs one here: one left out hands back a bare
    # set, on which the accessors silently stop resolving.
    class WrappingBuilder # :nodoc:
      delegate_missing_to :@builder

      def initialize(builder, definitions)
        @builder = builder
        @definitions = definitions
      end

      def build_from_database(values = {}, additional_types = {})
        wrap(@builder.build_from_database(values, additional_types))
      end

      def build_from_indexed_row(values)
        wrap(@builder.build_from_indexed_row(values))
      end

      def build_from_row(row, indexes)
        wrap(@builder.build_from_row(row, indexes))
      end

      def build_from_initialize
        wrap(@builder.build_from_initialize)
      end

      def relayout_attributes(attribute_set)
        wrap(@builder.relayout_attributes(attribute_set))
      end

      private
        def wrap(set)
          AttributeSet.new(set, @definitions)
        end
    end

    # Describes how a store accessor maps into the store column backing it.
    Definition = Data.define(:backed_by, :key) do # :nodoc:
      def build_attribute(name, attribute_set)
        Attribute.new(name, self, attribute_set)
      end

      def read(store)
        return nil if store.nil?
        if store.key?(key)
          store[key]
        elsif store.key?(key.to_sym)
          store[key.to_sym]
        end
      end

      def write(store, value)
        store ||= {}
        return store if read(store) == value
        new_store = store.dup
        new_store[key] = value
        new_store
      end

      def validate!(parent)
        return if parent.type.respond_to?(:accessor)
        raise ConfigurationError, "the column '#{backed_by}' has not been configured as a store. Please make sure the column is declared serializable via 'ActiveRecord.store' or, if your database supports it, use a structured column type like hstore or json."
      end
    end

    # Virtual attribute synthesized on lookup from a `Definition`; delegates
    # reads and writes to the store column backing it.
    class Attribute < ActiveModel::Attribute # :nodoc:
      def initialize(name, definition, attribute_set)
        @definition = definition
        @attribute_set = attribute_set
        super(name, nil, ActiveModel::Type.default_value)
      end

      def value(&)
        definition.validate!(parent)
        definition.read(parent_value)
      end

      # Always reads through to the store column, so there is no
      # uninitialized state to raise for, and nothing to memoize.
      def value!
        value
      end

      def value_before_type_cast
        definition.read(parent_value)
      end

      def original_value
        definition.read(parent_original_value)
      end

      def value_for_database
        type.serialize(value)
      end

      def changed?
        return false unless parent.changed?
        definition.read(parent_original_value) != definition.read(parent_value)
      end

      def changed_in_place?
        false
      end

      def initialized?
        true
      end

      def has_been_read?
        true
      end

      def came_from_user?
        parent.came_from_user?
      end

      def type_cast(value)
        type.cast(value)
      end

      def with_value_from_user(value)
        definition.validate!(parent)
        new_parent = definition.write(parent_value, value)
        attribute_set.write_from_user(definition.backed_by, new_parent)
        self
      end

      def with_value_from_database(_value)
        self
      end

      def with_cast_value(_value)
        self
      end

      def with_type(_type)
        self
      end

      def forgetting_assignment
        self
      end

      def ==(other)
        other.is_a?(Store::Attribute) && name == other.name && definition == other.definition
      end
      alias eql? ==

      def hash
        [self.class, name, definition].hash
      end

      protected
        attr_reader :definition, :attribute_set

      private
        def parent
          attribute_set[definition.backed_by]
        end

        def parent_value
          parent.value
        end

        def parent_original_value
          parent.original_value
        end
    end

    private
      def read_store_attribute(store_attribute, key) # :doc:
        accessor = store_accessor_for(store_attribute)
        accessor.read(self, store_attribute, key)
      end

      def write_store_attribute(store_attribute, key, value) # :doc:
        accessor = store_accessor_for(store_attribute)
        accessor.write(self, store_attribute, key, value)
      end

      def store_accessor_for(store_attribute)
        type_for_attribute(store_attribute).tap do |type|
          unless type.respond_to?(:accessor)
            raise ConfigurationError, "the column '#{store_attribute}' has not been configured as a store. Please make sure the column is declared serializable via 'ActiveRecord.store' or, if your database supports it, use a structured column type like hstore or json."
          end
        end.accessor
      end

      class HashAccessor # :nodoc:
        def self.get(store_object, key)
          if store_object
            store_object[key]
          end
        end

        def self.read(object, attribute, key)
          get(object.public_send(attribute), key)
        end

        def self.write(object, attribute, key, value)
          store_object = prepare(object, attribute)
          store_object[key] = value if value != store_object[key]
        end

        def self.prepare(object, attribute)
          store_object = object.public_send(attribute)

          if store_object.nil?
            store_object = {}
            object.public_send(:"#{attribute}=", store_object)
          end

          store_object
        end
      end

      class StringKeyedHashAccessor < HashAccessor # :nodoc:
        def self.get(store_object, key)
          super store_object, key.to_s
        end

        def self.read(object, attribute, key)
          super object, attribute, key.to_s
        end

        def self.write(object, attribute, key, value)
          super object, attribute, key.to_s, value
        end
      end

      class IndifferentHashAccessor < ActiveRecord::Store::HashAccessor # :nodoc:
        def self.get(store_object, key)
          if store_object
            IndifferentCoder.as_indifferent_hash(store_object)[key]
          end
        end

        def self.prepare(object, attribute)
          store_object = object.public_send(attribute)

          unless store_object.is_a?(ActiveSupport::HashWithIndifferentAccess)
            store_object = IndifferentCoder.as_indifferent_hash(store_object)
            object.public_send :"#{attribute}=", store_object
          end

          store_object
        end
      end

      class IndifferentCoder # :nodoc:
        def initialize(attr_name, coder_or_class_name)
          @coder =
            if coder_or_class_name.respond_to?(:load) && coder_or_class_name.respond_to?(:dump)
              coder_or_class_name
            else
              ActiveRecord::Coders::YAMLColumn.new(attr_name, coder_or_class_name || Object)
            end
        end

        def dump(obj)
          @coder.dump as_regular_hash(obj)
        end

        def load(yaml)
          self.class.as_indifferent_hash(@coder.load(yaml || ""))
        end

        def self.as_indifferent_hash(obj)
          case obj
          when ActiveSupport::HashWithIndifferentAccess
            obj
          when Hash
            obj.with_indifferent_access
          else
            ActiveSupport::HashWithIndifferentAccess.new
          end
        end

        private
          def as_regular_hash(obj)
            obj.respond_to?(:to_hash) ? obj.to_hash : {}
          end
      end
  end
end
