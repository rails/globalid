# frozen_string_literal: true
require 'uri/generic'
require 'cgi/escape'
require 'active_support/core_ext/module/aliasing'
require 'active_support/core_ext/object/blank'
require 'active_support/core_ext/hash/indifferent_access'

module URI
  class GID < Generic
    # URI::GID encodes an app unique reference to a specific model as an URI.
    # It has the components: app name, model class name, model id and params.
    # All components except params are required.
    #
    # The URI format looks like "gid://app/model_name/model_id".
    #
    # Simple metadata can be stored in params. Useful if your app has multiple databases,
    # for instance, and you need to find out which one to look up the model in.
    #
    # Params will be encoded as query parameters like so
    # "gid://app/model_name/model_id?key=value&another_key=another_value".
    #
    # Params won't be typecast, they're always strings.
    # For convenience params can be accessed using both strings and symbol keys.
    #
    # Multi value params aren't supported. Any params encoding multiple values under
    # the same key will return only the last value. For example, when decoding
    # params like "key=first_value&key=last_value" key will only be last_value.
    #
    # Read the documentation for +parse+, +create+ and +build+ for more.
    alias :app :host
    attr_reader :model_name, :model_id, :params

    # Raised when creating a Global ID for a model without an id
    class MissingModelIdError < URI::InvalidComponentError; end
    class InvalidModelIdError < URI::InvalidComponentError; end

    # Maximum size of a model id segment
    COMPOSITE_MODEL_ID_MAX_SIZE = 20
    COMPOSITE_MODEL_ID_DELIMITER = "/"

    URI_PARSER = URI::RFC3986_Parser.new # :nodoc:

    SAFE_HOST_RE = /\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\z/
    SAFE_MODEL_NAME_RE = /\A[A-Za-z0-9_.:-]+\z/
    SAFE_MODEL_ID_RE = /\A[A-Za-z0-9_.-]+\z/
    SAFE_PATH_RE = /\A\/[A-Za-z0-9_.:-]+\/[A-Za-z0-9_.-]+\z/
    BUILD_HASH_KEYS = { app: true, model_name: true, model_id: true, params: true }.freeze
    private_constant :SAFE_HOST_RE, :SAFE_MODEL_NAME_RE, :SAFE_MODEL_ID_RE, :SAFE_PATH_RE, :BUILD_HASH_KEYS

    class << self
      # Validates +app+'s as URI hostnames containing only alphanumeric characters,
      # hyphens and dashes. An ArgumentError is raised if +app+ is invalid.
      #
      #   URI::GID.validate_app('bcx')     # => 'bcx'
      #   URI::GID.validate_app('foo-bar') # => 'foo-bar'
      #   URI::GID.validate_app('foo_bar') # => 'foo_bar'
      #
      #   URI::GID.validate_app(nil)       # => ArgumentError
      #   URI::GID.validate_app('foo/bar') # => ArgumentError
      def validate_app(app)
        parse("gid://#{app}/Model/1").app
      rescue URI::Error
        raise ArgumentError, 'Invalid app name. ' \
          'App names must be valid URI hostnames: alphanumeric, hyphen and underscore characters only.'
      end

      # Create a new URI::GID by parsing a gid string with argument check.
      #
      #   URI::GID.parse 'gid://bcx/Person/1?key=value'
      #
      # This differs from URI() and URI.parse which do not check arguments.
      #
      #   URI('gid://bcx')             # => URI::GID instance
      #   URI.parse('gid://bcx')       # => URI::GID instance
      #   URI::GID.parse('gid://bcx/') # => raises URI::InvalidComponentError
      def parse(uri)
        if uri.is_a?(String) && uri.ascii_only? && uri.start_with?("gid://") &&
            !uri.include?("?") && !uri.include?("#")
          slash = uri.index("/", 6)
          if slash && slash > 6
            host = uri.byteslice(6, slash - 6)
            path = uri.byteslice(slash, uri.bytesize - slash)
            if SAFE_HOST_RE.match?(host) && SAFE_PATH_RE.match?(path)
              return new("gid", nil, host, nil, nil, path, nil, nil, nil, URI_PARSER, false)
            end
          end
        end

        generic_components = URI.split(uri) << URI_PARSER << true # RFC3986 parser, true arg_check
        new(*generic_components)
      end

      # Shorthand to build a URI::GID from an app, a model and optional params.
      #
      #   URI::GID.create('bcx', Person.find(5), database: 'superhumans')
      def create(app, model, params = nil)
        build_from_components(app, model_name_for(model.class), model.id, params)
      end

      # Subclasses keep their class name, since their +polymorphic_name+ is the base class's.
      def model_name_for(model_class) # :nodoc:
        if GlobalID.use_polymorphic_name && model_class.respond_to?(:polymorphic_name) && base_class?(model_class)
          model_class.polymorphic_name
        else
          model_class.name
        end
      end

      # Create a new URI::GID from components with argument check.
      #
      # The allowed components are app, model_name, model_id and params, which can be
      # either a hash or an array.
      #
      # Using a hash:
      #
      #   URI::GID.build(app: 'bcx', model_name: 'Person', model_id: '1', params: { key: 'value' })
      #
      # Using an array, the arguments must be in order [app, model_name, model_id, params]:
      #
      #   URI::GID.build(['bcx', 'Person', '1', key: 'value'])
      def build(args)
        if args.is_a?(Hash) && valid_build_hash?(args)
          return build_from_components(args[:app], args[:model_name], args[:model_id], args[:params])
        elsif args.is_a?(Array) && args.size == COMPONENT.size - 1
          return build_from_components(args[0], args[1], args[2], args[3])
        end

        parts = Util.make_components_hash(self, args)
        parts[:host] = parts[:app]
        parts[:path] = "/#{parts[:model_name]}/#{encode_model_id(parts[:model_id])}"

        if parts[:params] && !parts[:params].empty?
          parts[:query] = URI.encode_www_form(parts[:params])
        end

        super parts
      end

      private
        def valid_build_hash?(hash)
          hash.each_key { |k| return false unless BUILD_HASH_KEYS.key?(k) }
          true
        end

        def build_from_components(app, model_name, model_id, params)
          model_id_segment = encode_model_id(model_id)
          path = "/#{model_name}/#{model_id_segment}"
          query = URI.encode_www_form(params) if params && !params.empty?

          if app.is_a?(String) && app.ascii_only? && SAFE_HOST_RE.match?(app) &&
              model_name.is_a?(String) && model_name.ascii_only? && SAFE_MODEL_NAME_RE.match?(model_name) &&
              !model_id_segment.empty? && model_id_segment.ascii_only? && SAFE_MODEL_ID_RE.match?(model_id_segment)
            host = app.frozen? ? app : app.dup
            new("gid", nil, host, nil, nil, path, nil, query, nil, URI::DEFAULT_PARSER, false)
          else
            host = app.is_a?(String) && !app.frozen? ? app.dup : app
            new("gid", nil, host, nil, nil, path, nil, query, nil, URI::DEFAULT_PARSER, true)
          end
        end

        def encode_model_id(model_id)
          case model_id
          when Integer
            model_id.to_s
          when String
            model_id.ascii_only? && SAFE_MODEL_ID_RE.match?(model_id) ? model_id : CGI.escape(model_id)
          when Array
            model_id.map { |p| encode_model_id_part(p) }.join(COMPOSITE_MODEL_ID_DELIMITER)
          when nil
            ""
          else
            Array(model_id).map { |p| encode_model_id_part(p) }.join(COMPOSITE_MODEL_ID_DELIMITER)
          end
        end

        def encode_model_id_part(part)
          return part.to_s if part.is_a?(Integer)

          str = part.to_s
          if str.ascii_only? && SAFE_MODEL_ID_RE.match?(str)
            str
          else
            CGI.escape(str)
          end
        end

        def base_class?(model_class)
          !model_class.respond_to?(:base_class) || model_class.base_class == model_class
        end
    end

    def to_s
      # Implement #to_s to avoid no implicit conversion of nil into string when path is nil
      query ? "gid://#{app}#{path}?#{query}" : "gid://#{app}#{path}"
    end

    def deconstruct_keys(_keys)
      {app: app, model_name: model_name, model_id: model_id, params: params}
    end

    protected
      def set_path(path)
        set_model_components(path) unless defined?(@model_name) && @model_id
        super
      end

      # Ruby 2.2 uses #query= instead of #set_query
      def query=(query)
        set_params parse_query_params(query)
        super
      end

      # Ruby 2.1 or less uses #set_query to assign the query
      def set_query(query)
        set_params parse_query_params(query)
        super
      end

      def set_params(params)
        @params = params
      end

    private
      COMPONENT = [ :scheme, :app, :model_name, :model_id, :params ].freeze

      def check_host(host)
        validate_component(host)
        super
      end

      def check_path(path)
        validate_component(path)
        set_model_components(path, true)
      end

      def check_scheme(scheme)
        if scheme == 'gid'
          true
        else
          raise URI::BadURIError, "Not a gid:// URI scheme: #{inspect}"
        end
      end

      def set_model_components(path, validate = false)
        if path.start_with?("/")
          slash = path.index("/", 1)
          if slash
            model_name = path[1, slash - 1]
            model_id = path[slash + 1, path.length - slash - 1]
          else
            model_name = path[1, path.length - 1]
            model_id = nil
          end
        else
          _, model_name, model_id = path.split('/', 3)
        end

        validate_component(model_name) && validate_model_id_section(model_id, model_name) if validate
        @model_name = model_name

        if model_id
          if !model_id.include?(COMPOSITE_MODEL_ID_DELIMITER)
            if model_id.blank?
              @model_id = []
            elsif model_id.include?("%") || model_id.include?("+")
              @model_id = CGI.unescape(model_id)
            else
              @model_id = model_id
            end
          else
            model_id_parts = model_id
              .split(COMPOSITE_MODEL_ID_DELIMITER, COMPOSITE_MODEL_ID_MAX_SIZE)
              .reject(&:blank?)

            model_id_parts.map! do |id|
              validate_model_id(id)
              (id.include?("%") || id.include?("+")) ? CGI.unescape(id) : id
            end

            @model_id = model_id_parts.length == 1 ? model_id_parts.first : model_id_parts
          end
        end
      end

      def validate_component(component)
        return component unless component.blank?

        raise URI::InvalidComponentError,
          "Expected a URI like gid://app/Person/1234: #{inspect}"
      end

      def validate_model_id_section(model_id, model_name)
        return model_id unless model_id.blank?

        raise MissingModelIdError, "Unable to create a Global ID for " \
          "#{model_name} without a model id."
      end

      def validate_model_id(model_id_part)
        return unless model_id_part.include?('/')

        raise InvalidModelIdError, "Unable to create a Global ID for " \
          "#{model_name} with a malformed model id."
      end

      def parse_query_params(query)
        return unless query

        params = ActiveSupport::HashWithIndifferentAccess.new
        URI.decode_www_form(query).each { |k, v| params[k] = v }
        params
      end
  end

  if respond_to?(:register_scheme)
    register_scheme('GID', GID)
  else
    @@schemes['GID'] = GID
  end
end
