require 'media_types/serialization/version'
require 'media_types/serialization/serializers/common_css'
require 'media_types/serialization/serializers/fallback_not_acceptable_serializer'
require 'media_types/serialization/serializers/fallback_unsupported_media_type_serializer'
require 'media_types/serialization/serializers/input_validation_error_serializer'
require 'media_types/serialization/serializers/endpoint_description_serializer'
require 'media_types/serialization/serializers/problem_serializer'
require 'media_types/serialization/serializers/api_viewer'
require 'media_types/problem'

require 'abstract_controller'
require 'action_controller/metal/mime_responds'
require 'action_dispatch/http/mime_type'
require 'active_support/concern'
require 'active_support/core_ext/module/attribute_accessors'
require 'active_support/core_ext/object/blank'

require 'media_types/serialization/utils/accept_header'
require 'media_types/serialization/base'
require 'media_types/serialization/error'
require 'media_types/serialization/serialization_dsl'

require 'delegate'

class SerializationSelectorDsl < SimpleDelegator
  def initialize(controller, selected_serializer)
    @serializer = selected_serializer
    self.value = nil
    self.matched = false
    super controller
  end

  attr_accessor :value, :matched

  def serializer(klazz, obj = nil, &block)
    return if klazz != @serializer

    self.matched = true
    self.value = block.nil? ? obj : yield
  end
end

module MediaTypes
  module Serialization

    HEADER_ACCEPT = 'HTTP_ACCEPT'.freeze
    HEADER_ACCEPT_LANGUAGE = 'HTTP_ACCEPT_LANGUAGE'.freeze

    mattr_accessor :json_encoder, :json_decoder
    if defined?(::Oj)
      self.json_encoder = ->(obj) {
        Oj.dump(obj,
          mode:       :compat,
          indent:     '  ',
          space:      ' ',
          array_nl:   "\n",
          object_nl:  "\n",
          ascii_only: false,
          allow_nan:  false,
          symbol_keys: true,
          allow_nil: false,
          allow_invalid_unicode: false,
          array_class: ::Array,
          create_additions: false,
          hash_class: ::Hash,
          nilnil: false,
          quirks_mode: false
        )
      }
      self.json_decoder = ->(obj) {
        Oj.load(obj,
          mode:       :compat,
          ascii_only: false,
          allow_nan:  false,
          symbol_keys: true,
          allow_nil: false,
          allow_invalid_unicode: false,
          array_class: ::Array,
          create_additions: false,
          hash_class: ::Hash,
          nilnil: false,
          quirks_mode: false
        )
      }
    else
      require 'json'
      self.json_encoder = JSON.method(:pretty_generate)
      self.json_decoder = ->(txt) {
        JSON.parse(txt, {
          symbolize_names: true,
          allow_nan: false,
          create_additions: false,
          object_class: ::Hash,
          array_class: ::Array,
        })
      }
    end

    extend ActiveSupport::Concern

    # rubocop:disable Metrics/BlockLength
    class_methods do
      def on_freeze(&block)
        raise SerializersAlreadyFrozenError if defined?(@serialization_frozen_called)

        @on_freeze_queue ||= []
        @on_freeze_queue << block
      end

      def not_acceptable_serializer(serializer, **filter_opts)
        on_freeze do
          next unless action_passes_options?(**filter_opts)

          @serialization_not_acceptable_serializer = serializer
        end
      end

      def unsupported_media_type_serializer(serializer, **filter_opts)
        on_freeze do
          next unless action_passes_options?(**filter_opts)

          @serialization_unsupported_media_type_serializer ||= []
          @serialization_unsupported_media_type_serializer.append(serializer)
        end
      end

      def clear_unsupported_media_type_serializer!(**filter_opts)
        on_freeze do
          next unless action_passes_options?(**filter_opts)

          @serialization_unsupported_media_type_serializer = []
        end
      end

      def input_validation_failed_serializer(serializer, **filter_opts)
        on_freeze do
          next unless action_passes_options?(**filter_opts)

          @serialization_input_validation_failed_serializer ||= []
          @serialization_input_validation_failed_serializer.append(serializer)
        end
      end

      def clear_input_validation_failed_serializers!(**filter_opts)
        on_freeze do
          next unless action_passes_options?(**filter_opts)

          @serialization_input_validation_failed_serializer = []
        end
      end

      ##
      # Allow output serialization using the passed in +serializer+ for the given +view+
      #
      # @see #freeze_io!
      #
      # @param serializer the serializer to use for serialization.
      # @param [(String | NilClass|)] view the view it should use the serializer for. Use nil for no view
      # @param [(String | NilClass|)[]|NilClass] views the views it should use the serializer for. Use nil for no view
      #
      def allow_output_serializer(serializer, view: nil, views: nil, **filter_opts)
        raise ArrayInViewParameterError, :allow_output_serializer if view.is_a?(Array)

        views = [view] if views.nil?
        raise ViewsNotAnArrayError unless views.is_a?(Array)

        on_freeze do
          @serialization_output_registered = true
          @serialization_available_serializers ||= {}
          @serialization_available_serializers[:output] ||= {}

          actions = filter_opts[:only] || :all_actions
          actions = [actions] unless actions.is_a?(Array)

          actions.each do |action|
            @serialization_available_serializers[:output][action.to_s] ||= []
            views.each do |v|
              @serialization_available_serializers[:output][action.to_s].push({serializer: serializer, view: v})
            end
          end

          next unless action_passes_options?(**filter_opts)

          mergeable_outputs = serializer.outputs_for(views: views)
          raise AddedEmptyOutputSerializer, serializer.name if mergeable_outputs.registrations.empty?

          @serialization_output_registrations = @serialization_output_registrations.merge(mergeable_outputs)
        end
      end

      def allow_output_html(as: nil, view: nil, layout: nil, formats: [:html], variants: nil, **filter_opts)
        on_freeze do
          @serialization_output_registered = true

          next unless action_passes_options?(**filter_opts)

          html_registration = SerializationRegistration.new(:output)
          output_identifier = 'text/html'
          output_identifier += "; variant=#{as}" unless as.nil?

          validator = FakeValidator.new(as.nil? ? 'text/html' : as)

          block = lambda { |victim, _, controller|
            options = {}
            options[:layout] = layout unless layout.nil?
            options[:template] = view unless view.nil?
            options[:formats] = formats unless formats.nil?
            options[:variants] = variants unless variants.nil?
            options[:locals] = victim if victim.is_a?(::Hash)
            options[:assigns] = { media: victim }

            controller.render_to_string(**options)
          }

          html_registration.register_block(nil, validator, nil, block, true, wildcards: true)
          html_registration.registrations[validator.identifier].display_identifier = output_identifier
          html_registration.registrations["#{validator.identifier.split('/')[0]}/*"].display_identifier = output_identifier
          html_registration.registrations['*/*'].display_identifier = output_identifier

          @serialization_output_registrations = @serialization_output_registrations.merge(html_registration)
        end
      end

      def allow_output_docs(description, **filter_opts)
        on_freeze do
          @serialization_output_registered = true

          next unless action_passes_options?(**filter_opts)

          docs_registration = SerializationRegistration.new(:output)
          validator = FakeValidator.new('text/vnd.delftsolutions.docs')

          block = lambda { |_, _, _|
            description
          }

          docs_registration.register_block(nil, validator, nil, block, true, wildcards: true)
          docs_registration.registrations['text/vnd.delftsolutions.docs'].display_identifier = 'text/plain; charset=utf-8'
          docs_registration.registrations['text/*'].display_identifier = 'text/plain; charset=utf-8'
          docs_registration.registrations['*/*'].display_identifier = 'text/plain; charset=utf-8'

          @serialization_output_registrations = @serialization_output_registrations.merge(docs_registration)
        end
      end

      def allow_api_viewer(serializer: MediaTypes::Serialization::Serializers::ApiViewer, **filter_opts)
        on_freeze do
          @serialization_api_viewer_enabled ||= {}
          actions = filter_opts[:only] || :all_actions
          actions = [actions] unless actions.kind_of?(Array)
          actions.each do |action|
            @serialization_api_viewer_enabled[action.to_s] = true
          end

          next unless action_passes_options?(**filter_opts)

          if request.query_parameters['api_viewer']
            @serialization_override_accept = request.query_parameters['api_viewer'].sub ' ', '+'
            @serialization_wrapping_renderer = serializer
          end
        end
      end

      ##
      # Allow input serialization using the passed in +serializer+ for the given +view+
      #
      # @see #freeze_io!
      #
      # @param serializer the serializer to use for deserialization
      # @param [(String | NilClass|)] view the view it should serializer for. Use nil for no view
      # @param [(String | NilClass|)[]|NilClass] views the views it should serializer for. Use nil for no view
      #
      def allow_input_serializer(serializer, view: nil, views: nil, **filter_opts)
        raise ArrayInViewParameterError, :allow_input_serializer if view.is_a?(Array)
        views = [view] if views.nil?
        raise ViewsNotAnArrayError unless views.is_a?(Array)

        on_freeze do
          @serialization_available_serializers ||= {}
          @serialization_available_serializers[:input] ||= {}
          actions = filter_opts[:only] || :all_actions
          actions = [actions] unless actions.is_a?(Array)
          actions.each do |action|
            @serialization_available_serializers[:input][action.to_s] ||= []
            views.each do |v|
              @serialization_available_serializers[:input][action.to_s].push({serializer: serializer, view: v})
            end
          end

          next unless action_passes_options?(**filter_opts)

          mergeable_inputs = serializer.inputs_for(views: views)
          raise AddedEmptyInputSerializer, serializer.name if mergeable_inputs.registrations.empty?

          @serialization_input_registrations = @serialization_input_registrations.merge(mergeable_inputs)
        end
      end

      def allow_all_output(**filter_opts)
        on_freeze do
          @serialization_output_registered = true

          next unless action_passes_options?(**filter_opts)

          @serialization_output_allow_all ||= true
        end
      end

      def allow_all_input(**filter_opts)
        on_freeze do
          next unless action_passes_options?(**filter_opts)

          @serialization_input_allow_all ||= true
        end
      end

      ##
      # Freezes additions to the serializes and notifies the controller what it will be able to respond to.
      #
      # The freeze runs before every other callback of the controller, for all of its actions.
      #
      def freeze_io!(**filter_opts)
        unless filter_opts.empty?
          raise ArgumentError,
                "freeze_io! no longer accepts filters (#{filter_opts.keys.join(', ')}): it applies to every action. " \
                'Use allow_all_output only: [...] for actions that render no media.'
        end

        raise UnableToRefreezeError if defined?(@serialization_frozen_called)

        @serialization_frozen_called = true

        prepend_before_action :serializer_freeze_io_internal

        output_error MediaTypes::Serialization::NoInputReceivedError do |p, _error|
          p.title 'Providing input is mandatory. Please set a Content-Type', lang: 'en'

          p.status_code :bad_request
        end
      end

      def output_error(klazz, serializers: [])
        rescue_from klazz do |error|
          problem = Problem.new(error)
          instance_exec { yield problem, error, self } if block_given?

          serializer = MediaTypes::Serialization::Serializers::ProblemSerializer
          registrations = serializer.outputs_for(views: [:html, nil])

          render_media(
            problem,
            serializers: [registrations] + serializers.map { |s| s.outputs_for(views: [nil])},
            status: problem.response_status_code
          )
        end
      end
    end
    # rubocop:enable Metrics/BlockLength

    ##
    # The Rack response of the action (ActionController::Metal#dispatch ends with it), after Rails committed it.
    #
    # When Rails commits a response it rebuilds Cache-Control, and drops directives such as no-transform when the
    # response also has no-store (see merge_and_normalize_cache_control! in action_dispatch/http/cache.rb). A streaming
    # body gets no-transform back here, so Rack::Deflater still leaves it alone.
    #
    def to_a
      rack_response = super
      return rack_response unless defined?(@serialization_streaming) && @serialization_streaming

      headers = rack_response[1]
      name = headers.keys.find { |key| key.to_s.casecmp?('Cache-Control') } || 'Cache-Control'
      directives = headers[name].to_s.split(',').map(&:strip).reject(&:empty?)

      unless directives.any? { |directive| directive.casecmp?('no-transform') }
        headers[name] = (directives << 'no-transform').join(', ')
      end

      rack_response
    end

    protected

    # Inside MediaTypes, Object is MediaTypes::Object (a SimpleDelegator), hence ::Object.
    def serialize(victim, media_type, serializer: ::Object.new, links: [], vary: ['Accept'])
      context = SerializationDSL.new(serializer, links, vary, context: self)
      @serialization_output_registrations.call(victim, media_type, self, dsl: context)
    end

    MEDIA_TYPES_SERIALIZATION_OBJ_IS_UNDEFINED = ::Object.new

    def render_media(obj = MEDIA_TYPES_SERIALIZATION_OBJ_IS_UNDEFINED, **options, &block)
      serializers = options.delete(:serializers)
      not_acceptable_serializer = options.delete(:not_acceptable_serializer)

      if obj == MEDIA_TYPES_SERIALIZATION_OBJ_IS_UNDEFINED && options.keys.any? && !block
        # options is too greedy :(
        obj = options
        options = {}
      end

      if obj == MEDIA_TYPES_SERIALIZATION_OBJ_IS_UNDEFINED && block.nil?
        raise 'render_media was called without an object. Please provide one or supply a block to match the serializer.'
      end

      obj = nil if obj == MEDIA_TYPES_SERIALIZATION_OBJ_IS_UNDEFINED

      # Explicit serializers (such as from output_error) have their own registrations.
      # This makes it so that an error before freeze_io! can still be rendered.
      raise SerializersNotFrozenError unless serializers || defined?(@serialization_frozen)

      if defined? @serialization_not_acceptable_serializer
        not_acceptable_serializer ||= @serialization_not_acceptable_serializer
      end

      @serialization_output_registrations ||= SerializationRegistration.new(:output)
      registration = @serialization_output_registrations
      unless serializers.nil?
        registration = SerializationRegistration.new(:output)
        serializers.each do |s|
          registration = registration.merge(s)
        end
      end

      identifier = resolve_media_type(request, registration, explicit_format: serializers.nil?)

      if identifier.nil?
        serialization_render_not_acceptable(registration, not_acceptable_serializer)
        return
      end

      serializer = resolve_serializer(request, identifier, registration)

      unless block.nil?
        selector = SerializationSelectorDsl.new(self, serializer)
        selector.instance_exec(&block)

        raise UnmatchedSerializerError, serializer unless selector.matched

        obj = selector.value
      end

      serialization_render_resolved(
        obj: obj,
        serializer: serializer,
        identifier: identifier,
        registrations: registration,
        options: options
      )
    end

    def deserialize(request)
      raise SerializersNotFrozenError unless defined?(@serialization_frozen)

      result = nil
      begin
        result = deserialize!(request)
      rescue NoInputReceivedError
        return nil
      end
      result
    end

    def deserialize!(request)
      raise SerializersNotFrozenError unless defined?(@serialization_frozen)

      input_media_type = serialization_input_media_type(request)
      raise NoInputReceivedError if input_media_type.nil?
      raise InputNotAcceptableError unless @serialization_input_registrations.has?(input_media_type)

      @serialization_input_registrations.call(@serialization_decoded_input, input_media_type, self)
    end

    def resolve_serializer(request, identifier = nil, registration = @serialization_output_registrations)
      identifier = resolve_media_type(request, registration) if identifier.nil?
      return nil if identifier.nil?

      registration = registration.registrations[identifier]

      raise 'Assertion failed, inconsistent answer from resolve_media_type' if registration.nil?

      registration.serializer
    end

    # The routes in which the API viewer and the endpoint description look up what else the URL of the request
    # accepts. They call recognize_path(path) and recognize_path(path, method: 'POST') on it, which returns the
    # :controller and :action of the route, or raises ActionController::RoutingError when none matches.
    #
    # Defaults to the routes of the Rails application, or none (nil) without one. Override it to use other routes.
    def serialization_routes
      return nil unless defined?(::Rails) && ::Rails.respond_to?(:application)

      ::Rails.application&.routes
    end

    private

    def resolve_media_type(request, registration, allow_last: true, explicit_format: true)
      if defined? @serialization_override_accept
        if allow_last && @serialization_override_accept == 'last'
          @serialization_override_accept = registration.registrations.keys.last
        end

        return @serialization_override_accept if registration.has?(@serialization_override_accept)

        # Always render problems in api viewer if we can't show chosen override
        return 'application/problem+json' if registration.has?('application/problem+json')

        return nil
      end

      # An explicit format replaces the Accept header for the action's own registrations.
      # https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/Content_negotiation#agent-driven_negotiation
      # Errors (explicit serializers) still use the Accept header.
      if explicit_format && defined?(@serialization_explicit_media_type)
        return @serialization_explicit_media_type if @serialization_explicit_media_type.present? &&
                                                     registration.has?(@serialization_explicit_media_type)

        return nil
      end

      # Ruby negotiation
      #
      # This is similar to the respond_to logic. It sorts the accept values and tries to match against each option.
      #

      accept_header = Utils::AcceptHeader.new(request.get_header(HEADER_ACCEPT)) || ''
      accept_header.each do |mime_type|
        stripped = mime_type.to_s.split(';')[0]
        next unless registration.has? stripped

        return stripped
      end

      nil
    end

    def serialization_render_not_acceptable(registrations, override = nil)
      serializer = override
      serializer ||= MediaTypes::Serialization::Serializers::FallbackNotAcceptableSerializer
      identifier = serializer.validator.identifier
      obj = { request: request, registrations: registrations }
      new_registrations = serializer.outputs_for(views: [nil])

      serialization_render_resolved(
        obj: obj,
        serializer: serializer,
        identifier: identifier,
        registrations: new_registrations,
        options: {}
      )

      response.status = :not_acceptable
    end

    # Evaluates the only:, except:, if: and unless: options of a registration the way before_action does,
    # including a list of conditions for if: (all must hold) and unless: (none may hold).
    def action_passes_options?(**filter_opts)
      return false if filter_opts[:only] && !Array(filter_opts[:only]).map(&:to_s).include?(action_name)
      return false if filter_opts[:except] && Array(filter_opts[:except]).map(&:to_s).include?(action_name)
      return false if filter_opts[:if] && !Array(filter_opts[:if]).all? { |c| action_filter_option_call(c) }
      return false if filter_opts[:unless] && Array(filter_opts[:unless]).any? { |c| action_filter_option_call(c) }

      true
    end

    def action_filter_option_call(callable)
      return action_filter_option_call(method(callable)) if callable.is_a?(Symbol)
      raise ArgumentError, "Expected #{callable.class} to be callable" unless callable.respond_to?(:call)

      case callable.arity
      when -1, 0
        instance_exec(&callable)
      when 1
        instance_exec(self, &callable)
      else
        raise ArgumentError, 'Expected 0 or 1 argument for action filter'
      end
    end

    # The request's Content-Type without its parameters (such as a charset or a multipart boundary), so that it
    # matches the identifier it was registered with. Nil when the request has no Content-Type.
    def serialization_input_media_type(req = request)
      content_type = req.content_type
      return nil if content_type.blank?

      content_type.split(';', 2).first.strip.presence
    end

    # A result that responds to each (such as an Enumerator) is a streaming body. A Hash also responds to each,
    # but rack cannot send its pairs, so it is rendered as before.
    def serialization_streaming_body?(result)
      result.respond_to?(:each) && !result.is_a?(::Hash)
    end

    # The names a header is set under, in any case. Rails 6.1 keeps the headers in a case-sensitive Hash.
    def serialization_header_names(name)
      response.headers.keys.select { |key| key.to_s.casecmp?(name) }
    end

    ##
    # Sets the headers that keep middleware and proxies from collecting a streaming body before sending it, without
    # changing what the serializer or the controller already set.
    #
    def serialization_prepare_streaming_headers!
      @serialization_streaming = true

      serialization_header_names('Content-Length').each { |name| response.headers.delete(name) }

      # Rack::ETag reads the whole body to compute an ETag (and on Rack 3 the server then reads it a second time),
      # unless the response already has an ETag or a Last-Modified.
      if serialization_header_names('ETag').empty? && serialization_header_names('Last-Modified').empty?
        response.headers['Last-Modified'] = Time.now.httpdate
      end

      # no-transform keeps Rack::Deflater (and compressing proxies) from buffering the body. Rails only rebuilds
      # Cache-Control under that name, so a value set under another case is moved there.
      names = serialization_header_names('Cache-Control')
      directives = names.flat_map { |name| response.headers[name].to_s.split(',') }.map(&:strip).reject(&:empty?)
      names.each { |name| response.headers.delete(name) }

      # Cache settings made through Rails (such as expires_in) are only added when the response is committed.
      directives << 'no-cache' if directives.empty? && response.cache_control.empty?
      directives << 'no-transform' unless directives.any? { |directive| directive.casecmp?('no-transform') }
      response.headers['Cache-Control'] = directives.join(', ')

      # nginx and the Google Cloud load balancer buffer a response unless it says not to.
      response.headers['X-Accel-Buffering'] = 'no' if serialization_header_names('X-Accel-Buffering').empty?
    end

    def serializer_freeze_io_internal
      @serialization_output_registrations = SerializationRegistration.new(:output)
      @serialization_input_registrations = SerializationRegistration.new(:input)

      # Run the registrations of the ancestors first, so a subclass can add to or override them.
      self.class.ancestors.reverse_each do |ancestor|
        next unless ancestor < MediaTypes::Serialization

        queue = ancestor.instance_variable_get(:@on_freeze_queue)
        next if queue.nil?

        queue.each { |callback| instance_exec(&callback) }
      end

      raise NoOutputSerializersDefinedError unless defined?(@serialization_output_registered)
      @serialization_frozen = true

      # Every response using this gem depends on Accept including those that render without a
      # serializer such as a redirect. Vary MUST include Accept or caching won't work properly.
      vary = String(response.headers['Vary']).split(',').map(&:strip).reject(&:empty?)
      response.set_header('Vary', vary.push('Accept').uniq.join(', '))

      # Input content-type negotiation and validation
      all_allowed = false
      all_allowed ||= @serialization_input_allow_all if defined?(@serialization_input_allow_all)

      input_media_type = serialization_input_media_type

      input_is_allowed = true
      input_is_allowed = @serialization_input_registrations.has?(input_media_type) unless input_media_type.nil?

      unless input_is_allowed || all_allowed
        serializers = @serialization_unsupported_media_type_serializer || [
          MediaTypes::Serialization::Serializers::ProblemSerializer,
          MediaTypes::Serialization::Serializers::FallbackUnsupportedMediaTypeSerializer
        ]
        registrations = SerializationRegistration.new(:output)
        serializers.each do |s|
          registrations = registrations.merge(s.outputs_for(views: [nil, :html]))
        end

        input = {
          registrations: @serialization_input_registrations
        }

        render_media nil, serializers: [registrations], status: :unsupported_media_type do
          serializer MediaTypes::Serialization::Serializers::FallbackUnsupportedMediaTypeSerializer, input
          serializer MediaTypes::Serialization::Serializers::ProblemSerializer do
            error = UnsupportedMediaTypeError.new(input[:registrations].registrations.keys)
            problem = Problem.new(error)
            problem.title 'Unable to process your body Content-Type.', lang: 'en'

            problem
          end
        end
        return
      end

      if input_is_allowed && !input_media_type.nil?
        begin
          input_data = request.body.read
          @serialization_decoded_input = @serialization_input_registrations.decode(
            input_data,
            input_media_type,
            self
          )
        rescue InputValidationFailedError => e
          serializers = if defined?(@serialization_input_validation_failed_serializer)
            @serialization_input_validation_failed_serializer
          else
            [
              MediaTypes::Serialization::Serializers::ProblemSerializer,
              MediaTypes::Serialization::Serializers::InputValidationErrorSerializer
            ]
          end
          registrations = SerializationRegistration.new(:output)
          serializers.each do |s|
            registrations = registrations.merge(s.outputs_for(views: [nil, :html]))
          end

          input = {
            identifier: request.content_type,
            input: input_data,
            error: e
          }

          render_media nil, serializers: [registrations], status: :bad_request do
            serializer MediaTypes::Serialization::Serializers::InputValidationErrorSerializer, input
            serializer MediaTypes::Serialization::Serializers::ProblemSerializer do
              problem = Problem.new(e)
              problem.title 'Input failed to validate.', lang: 'en'

              problem
            end
          end
          return
        end
      end

      # An explicit format (a path extension or ?format=) does not take part in server-side
      # content negotiation.
      # https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/Content_negotiation#agent-driven_negotiation
      explicit_format = request.path_parameters[:format].presence || request.query_parameters['format'].presence
      unless explicit_format.nil?
        @serialization_explicit_media_type = Mime::Type.lookup_by_extension(explicit_format).to_s

        # Check if the explicitly chosen format can be served by the current controller
        servable = @serialization_explicit_media_type.present? &&
                   @serialization_output_registrations.has?(@serialization_explicit_media_type)
        servable ||= defined?(@serialization_output_allow_all) && @serialization_output_allow_all
        return if servable

        not_acceptable = @serialization_not_acceptable_serializer if defined?(@serialization_not_acceptable_serializer)
        serialization_render_not_acceptable(@serialization_output_registrations, not_acceptable)
        return
      end

      # Endpoint description media type

      description_serializer = MediaTypes::Serialization::Serializers::EndpointDescriptionSerializer

      # All endpoints have endpoint description.
      # Placed in front of the list to make sure the api viewer doesn't pick it.
      @serialization_output_registrations =
        description_serializer
        .outputs_for(views: [nil])
        .merge(@serialization_output_registrations)

      endpoint_matched_identifier = resolve_media_type(
        request,
        description_serializer.serializer_output_registrations[nil],
        allow_last: false
      )

      if endpoint_matched_identifier
        # We picked an endpoint description media type
        #
        @serialization_available_serializers ||= {}
        @serialization_available_serializers[:output] ||= {}
        @serialization_api_viewer_enabled ||= {}

        input = {
          api_viewer: @serialization_api_viewer_enabled,
          actions: @serialization_available_serializers
        }

        serialization_render_resolved(
          obj: input,
          serializer: description_serializer,
          identifier: endpoint_matched_identifier,
          registrations: @serialization_output_registrations,
          options: {}
        )
        return
      end

      # Output content negotiation
      resolved_identifier = resolve_media_type(request, @serialization_output_registrations)

      not_acceptable_serializer = nil

      if defined? @serialization_not_acceptable_serializer
        not_acceptable_serializer = @serialization_not_acceptable_serializer
      end

      not_acceptable_serializer ||= MediaTypes::Serialization::Serializers::FallbackNotAcceptableSerializer

      can_satisfy_allow = !resolved_identifier.nil?
      can_satisfy_allow ||= @serialization_output_allow_all if defined?(@serialization_output_allow_all)

      unless can_satisfy_allow
        serialization_render_not_acceptable(@serialization_output_registrations, not_acceptable_serializer)
      end
    end

    def serialization_render_resolved(obj:, identifier:, serializer:, registrations:, options:)
      links = []
      # The media type was negotiated (or could have been), so the response varies on Accept.
      vary = ['Accept']
      context = SerializationDSL.new(serializer, links, vary, context: self)
      result = registrations.call(obj, identifier, self, dsl: context)

      if links.any?
        items = links.map do |l|
          href_part = "<#{l[:href]}>"
          tags = l.except(:href).map { |k, v| "#{k}=#{v}" }
          ([href_part] + tags).join('; ')
        end
        response.set_header('Link', items.join(', '))
      end

      # The list always holds Accept, so the header is always set.
      current_vary =
        (response.headers['Vary'] || '')
        .split(',')
        .map(&:strip)
        .reject(&:empty?)
        .sort
      merged_vary = (vary.sort + current_vary).uniq

      response.set_header('Vary', merged_vary.join(', '))

      # Set before every kind of render, so the API viewer keeps it too. A custom render (such as a
      # redirect) runs later and may still set its own.
      status = options.delete(:status)
      response.status = status if status

      if defined? @serialization_wrapping_renderer
        if serialization_streaming_body?(result)
          # Show the start of the stream. Reading stops at the limit, which also stops generating the rest.
          result = StreamingBody.preview(result)

          # The viewer is a page to look at, not a file to download.
          serialization_header_names('Content-Disposition').each { |name| response.headers.delete(name) }
        end

        input = {
          identifier: identifier,
          registrations: registrations,
          output: result,
          links: links,
          etag: response.get_header('ETag'),
          actions: @serialization_available_serializers
        }
        wrapped = @serialization_wrapping_renderer.serialize input, '*/*', context: self
        render body: wrapped

        response.content_type = 'text/html'
        return
      end

      if context.serialization_custom_render.nil?
        if serialization_streaming_body?(result)
          serialization_prepare_streaming_headers!

          # Rails sends each part as it comes instead of joining them first. Wrapped, any body stops generating
          # when the client disconnects, also when its own code rescues the error.
          self.response_body = StreamingBody.wrap(result)
        else
          render body: result, **options
        end

        response.content_type = registrations.identifier_for(identifier)
      else
        context.serialization_custom_render.call(result)
      end
    end
  end
end
