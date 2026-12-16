require 'test_helper'

require 'active_support/callbacks'
require 'abstract_controller/callbacks'
require 'abstract_controller/rendering'
require 'action_controller'
require 'action_controller/metal'
require 'action_controller/metal/head'
require 'action_controller/metal/mime_responds'
require 'action_controller/metal/rendering'
require 'action_controller/metal/renderers'
require 'action_controller/metal/rescue'
require 'action_dispatch/http/request'
require 'action_dispatch/http/response'

require 'media_types'

require 'oj'

# The freeze runs first and registrations queue up until it runs (3.0.0).
class MediaTypes::FreezeTest < Minitest::Test
  class ThingMediaType
    include ::MediaTypes::Dsl

    def self.organisation
      'acme'
    end

    use_name 'thing'

    validations do
      version 1 do
        attribute :name, String
      end
    end
  end

  class ThingSerializer < ::MediaTypes::Serialization::Base
    validator ThingMediaType

    output version: 1 do |obj, _version, _context|
      attribute :name, obj[:name]
    end

    input version: 1 do |obj, _version, _context|
      obj
    end
  end

  class CsvSerializer < ::MediaTypes::Serialization::Base
    unvalidated 'text/csv'

    output_raw do |obj, _version, _context|
      "name\n#{obj[:name]}\n"
    end
  end

  class Forbidden < StandardError
  end

  class BaseController < ActionController::Metal
    include AbstractController::Callbacks
    include AbstractController::Rendering
    include ActionController::Head
    include ActionController::MimeResponds
    include ActionController::Rendering
    include ActionController::Renderers
    include ActionController::Rescue

    include MediaTypes::Serialization
  end

  # Declared before freeze_io!, so in 2.x it ran before the freeze and could not render media.
  class EarlyRenderController < BaseController
    before_action :short_circuit

    allow_output_serializer ThingSerializer
    freeze_io!

    def show
      render_media(name: 'action')
    end

    private

    def short_circuit
      render_media(name: 'early') if request.query_parameters['early']
    end
  end

  # Prepended after freeze_io!, so it runs before the freeze (like a CSRF check declared with prepend: true).
  class PreFreezeErrorController < BaseController
    allow_output_serializer ThingSerializer

    output_error Forbidden do |p, _error|
      p.title 'Not allowed', lang: 'en'
      p.status_code :forbidden
    end

    freeze_io!

    prepend_before_action :reject

    def show
      render_media(name: 'action')
    end

    private

    def reject
      raise Forbidden, 'Rejected before the freeze'
    end
  end

  class ParentController < BaseController
    allow_output_serializer ThingSerializer
    freeze_io!

    def show
      render_media(name: 'parent')
    end
  end

  # Registers after its parent froze, and freezes again itself.
  class ChildController < ParentController
    allow_output_serializer CsvSerializer
    freeze_io!
  end

  class FilteredController < BaseController
    allow_output_serializer ThingSerializer
    allow_output_serializer CsvSerializer, if: %i[csv_requested? csv_enabled?], unless: [:csv_disabled?, -> { false }]
    freeze_io!

    def show
      render_media(name: 'filtered')
    end

    private

    def csv_requested?
      request.query_parameters.key?('csv')
    end

    def csv_enabled?
      request.query_parameters['csv'] != 'off'
    end

    def csv_disabled?
      request.query_parameters['csv'] == 'disabled'
    end
  end

  REGISTRATIONS = {
    allow_output_serializer: [ThingSerializer],
    allow_input_serializer: [ThingSerializer],
    allow_output_html: [],
    allow_output_docs: ['docs'],
    allow_api_viewer: [],
    allow_all_output: [],
    allow_all_input: [],
    not_acceptable_serializer: [CsvSerializer],
    unsupported_media_type_serializer: [CsvSerializer],
    clear_unsupported_media_type_serializer!: [],
    input_validation_failed_serializer: [CsvSerializer],
    clear_input_validation_failed_serializers!: []
  }.freeze

  def setup
    @response = ActionDispatch::Response.new
  end

  def test_before_action_declared_before_freeze_can_render_media
    dispatch EarlyRenderController, :show, query: 'early=1'

    assert_equal 200, @response.status
    assert_equal({ 'name' => 'early' }, Oj.load(@response.body))
  end

  def test_action_still_renders_when_before_action_does_not
    dispatch EarlyRenderController, :show

    assert_equal({ 'name' => 'action' }, Oj.load(@response.body))
  end

  def test_error_before_freeze_renders_through_output_error
    dispatch PreFreezeErrorController, :show, accept: 'application/problem+json'

    assert_equal 403, @response.status
    assert_equal 'application/problem+json', @response.content_type.split(';').first
    assert_equal 'Not allowed', Oj.load(@response.body)['title']
  end

  def test_every_registration_after_freeze_raises
    REGISTRATIONS.each do |name, args|
      klazz = Class.new(BaseController) { freeze_io! }

      assert_raises(MediaTypes::Serialization::SerializersAlreadyFrozenError, "#{name} after freeze_io!") do
        klazz.public_send(name, *args)
      end
    end
  end

  def test_every_registration_in_subclass_of_frozen_controller_is_allowed
    REGISTRATIONS.each do |name, args|
      parent = Class.new(BaseController) { freeze_io! }

      Class.new(parent).public_send(name, *args)
    end
  end

  def test_freeze_twice_raises
    klazz = Class.new(BaseController) { freeze_io! }

    assert_raises(MediaTypes::Serialization::UnableToRefreezeError) { klazz.freeze_io! }
  end

  def test_freeze_with_filters_raises
    error = assert_raises(ArgumentError) do
      Class.new(BaseController) { freeze_io!(only: %i[show]) }
    end

    assert_includes error.message, 'allow_all_output'
  end

  def test_freeze_runs_once_and_first_when_parent_and_child_freeze
    filters = ChildController._process_action_callbacks.map(&:filter)

    assert_equal 1, filters.count(:serializer_freeze_io_internal)
    assert_equal :serializer_freeze_io_internal, filters.first
  end

  def test_child_has_parent_and_own_registrations
    dispatch ChildController, :show, accept: 'text/csv'
    assert_equal 'text/csv', @response.content_type.split(';').first
    assert_equal "name\nparent\n", @response.body

    @response = ActionDispatch::Response.new
    dispatch ChildController, :show, accept: ThingMediaType.version(1).identifier
    assert_equal({ 'name' => 'parent' }, Oj.load(@response.body))
  end

  def test_parent_does_not_get_child_registrations
    dispatch ParentController, :show, accept: 'text/csv'

    assert_equal 406, @response.status
  end

  def test_if_and_unless_take_a_list_of_conditions
    dispatch FilteredController, :show, accept: 'text/csv', query: 'csv=on'
    assert_equal 200, @response.status
    assert_equal "name\nfiltered\n", @response.body

    # One if: condition fails
    @response = ActionDispatch::Response.new
    dispatch FilteredController, :show, accept: 'text/csv', query: 'csv=off'
    assert_equal 406, @response.status

    # One unless: condition holds
    @response = ActionDispatch::Response.new
    dispatch FilteredController, :show, accept: 'text/csv', query: 'csv=disabled'
    assert_equal 406, @response.status
  end

  def test_no_output_serializers_defined_error_has_a_message
    message = MediaTypes::Serialization::NoOutputSerializersDefinedError.new.message

    assert_includes message, 'without any allowed output serializers'
  end

  def test_identifier_for_unregistered_media_type_raises_unregistered_error
    registration = MediaTypes::Serialization::SerializationRegistration.new(:output)

    assert_raises(MediaTypes::Serialization::UnregisteredMediaTypeUsageError) do
      registration.identifier_for('text/csv')
    end
  end

  private

  def dispatch(controller, action, accept: '*/*', query: '')
    request = ActionDispatch::Request.new(
      Rack::RACK_INPUT => StringIO.new(''),
      'REQUEST_METHOD' => 'GET',
      'QUERY_STRING' => query,
      'HTTP_ACCEPT' => accept
    )

    controller.new.dispatch(action, request, @response)
  end
end
