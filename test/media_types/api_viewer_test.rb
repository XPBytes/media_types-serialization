require 'test_helper'

require 'action_controller'
require 'action_dispatch/http/request'
require 'action_dispatch/http/response'

require 'media_types'

require 'minitest/mock'
require 'oj'

class MediaTypes::ApiViewerTest < Minitest::Test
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

  class BaseController < ActionController::Metal
    include AbstractController::Callbacks
    include AbstractController::Logger
    include AbstractController::Rendering
    include ActionController::Rendering
    include ActionController::Renderers
    include ActionController::Rescue

    include MediaTypes::Serialization

    allow_api_viewer
    allow_output_serializer ThingSerializer
    allow_input_serializer ThingSerializer, only: %i[create]
    freeze_io!

    def show
      render_media(name: 'thing')
    end

    def create
      render_media(deserialize!(request), status: :created)
    end
  end

  # Uses the default routes: those of the Rails application.
  class RailsRoutesController < BaseController
  end

  # Checks no CSRF token, like ActionController::API.
  class UnprotectedController < BaseController
    protected

    def serialization_routes
      ROUTES
    end
  end

  # Checks a CSRF token like ActionController::Base, where form_authenticity_token is a private
  # method.
  class ProtectedController < UnprotectedController
    include ActionController::RequestForgeryProtection

    protect_from_forgery with: :exception
  end

  # Like a Rails application in its test environment.
  class ProtectionOffController < ProtectedController
    self.allow_forgery_protection = false
  end

  # Its URL takes no other methods.
  class ReadOnlyController < ProtectedController
  end

  # Routes as a controller outside a Rails application can give them. Like those of Rails (an
  # {ActionDispatch::Routing::RouteSet}, which also works here but warns on Rails 6.1 with newer uri
  # gems), recognize_path returns the controller and action of the route, or raises
  # {ActionController::RoutingError}.
  class Routes
    def initialize(routes)
      @routes = routes
    end

    def recognize_path(path, environment = {})
      method = environment.fetch(:method, 'GET')
      @routes.fetch([method, path]) { raise ActionController::RoutingError, "No route matches [#{method}] #{path}" }
    end
  end

  ROUTES = Routes.new(
    ['GET', '/unprotected/1'] => { controller: 'unprotected', action: 'show' },
    ['POST', '/unprotected/1'] => { controller: 'unprotected', action: 'create' },
    ['GET', '/protected/1'] => { controller: 'protected', action: 'show' },
    ['POST', '/protected/1'] => { controller: 'protected', action: 'create' },
    ['GET', '/protection_off/1'] => { controller: 'protection_off', action: 'show' },
    ['POST', '/protection_off/1'] => { controller: 'protection_off', action: 'create' },
    ['GET', '/read_only/1'] => { controller: 'read_only', action: 'show' }
  )

  THING_V1 = ThingMediaType.version(1).identifier
  ENDPOINT_DESCRIPTION = 'application/vnd.delftsolutions.endpoint_description.v1+json'

  def setup
    @session = {}
  end

  # Routes

  def test_routes_default_to_those_of_the_rails_application
    body = with_rails_routes { view(RailsRoutesController) }

    assert_includes body, 'id="reply-form"'
    assert_includes body, '<input type="hidden" name="method" value="POST">'
  end

  def test_viewer_without_a_rails_application_has_no_reply_form
    body = without_rails_application { view(RailsRoutesController) }

    assert_includes body, 'id="output"'
    refute_includes body, 'id="reply-form"'
  end

  def test_endpoint_description_uses_the_routes_of_the_controller
    description = Oj.load(dispatch(ProtectedController, :show, { 'HTTP_ACCEPT' => ENDPOINT_DESCRIPTION }))

    assert_equal %w[GET POST], description.keys
    assert_equal [THING_V1], description['POST']['input']
  end

  def test_endpoint_description_without_a_rails_application_is_empty
    body = without_rails_application do
      dispatch(RailsRoutesController, :show, { 'HTTP_ACCEPT' => ENDPOINT_DESCRIPTION })
    end

    assert_equal({}, Oj.load(body))
  end

  # CSRF token

  def test_reply_form_sends_the_token_a_protected_controller_accepts
    body = view(ProtectedController)

    token = token_in(body)
    refute_nil token, 'the reply form has no authenticity token'

    # As the reply form sends it.
    status, _headers, response_body = reply(ProtectedController, 'HTTP_X_CSRF_TOKEN' => token)

    assert_equal 201, status
    assert_equal({ 'name' => 'replied' }, Oj.load(read(response_body)))
  end

  def test_protected_controller_rejects_a_reply_without_the_token
    view(ProtectedController)

    assert_raises(ActionController::InvalidAuthenticityToken) { reply(ProtectedController) }
  end

  def test_reply_form_has_no_token_without_csrf_protection
    body = view(UnprotectedController)

    assert_includes body, 'id="reply-form"'
    assert_nil token_in(body)
    assert_empty @session, 'the viewer stored a token nobody checks'

    status, = reply(UnprotectedController)
    assert_equal 201, status
  end

  def test_reply_form_has_no_token_when_csrf_protection_is_off
    body = view(ProtectionOffController)

    assert_includes body, 'id="reply-form"'
    assert_nil token_in(body)
  end

  def test_viewer_without_reply_form_stores_no_token
    body = view(ReadOnlyController)

    refute_includes body, 'id="reply-form"'
    assert_empty @session
  end

  def test_token_of_a_controller_with_its_own_csrf_check
    controller = Object.new
    controller.define_singleton_method(:form_authenticity_token) { 'their-token' }

    assert_equal 'their-token', MediaTypes::Serialization::Serializers::ApiViewer.authenticity_token(controller)
    assert_nil MediaTypes::Serialization::Serializers::ApiViewer.authenticity_token(Object.new)
  end

  private

  # The API viewer of the show action.
  def view(controller)
    dispatch(controller, :show, { 'QUERY_STRING' => 'api_viewer=last' })
  end

  def reply(controller, headers = {})
    body = '{"name":"replied"}'

    dispatch(
      controller,
      :create,
      {
        'REQUEST_METHOD' => 'POST',
        'HTTP_ACCEPT' => THING_V1,
        'CONTENT_TYPE' => THING_V1,
        'CONTENT_LENGTH' => body.bytesize.to_s,
        'HTTP_X_REQUESTED_WITH' => 'XMLHttpRequest',
        Rack::RACK_INPUT => StringIO.new(body)
      }.merge(headers),
      raw: true
    )
  end

  # Dispatches to the URL of the controller in ROUTES, with the session of the test, which contains
  # the token from one request to the next.
  def dispatch(controller, action, env = {}, raw: false)
    env = {
      Rack::RACK_INPUT => StringIO.new(''),
      Rack::RACK_SESSION => @session,
      'REQUEST_METHOD' => 'GET',
      'PATH_INFO' => "/#{controller.controller_name}/1",
      'QUERY_STRING' => '',
      'HTTP_HOST' => 'example.org',
      'rack.url_scheme' => 'https',
      'HTTP_ACCEPT' => 'text/html'
    }.merge(env)

    request = ActionDispatch::Request.new(env)
    result = controller.new.dispatch(action, request, ActionDispatch::Response.new)

    # From Rails 7.1 the session middleware stores the token at the end of the request.
    request.commit_csrf_token if request.respond_to?(:commit_csrf_token)

    raw ? result : read(result[2])
  end

  def token_in(body)
    body[/name="authenticity_token" value="([^"]*)"/, 1]
  end

  def read(body)
    chunks = []
    body.each { |chunk| chunks << chunk }
    chunks.join
  ensure
    body.close if body.respond_to?(:close)
  end

  # A Rails application whose routes send GET to show and POST to create, for any path.
  # Rails itself may be loaded (the minitest plugin of railties defines it), so only
  # {Rails.application} is faked.
  def with_rails_routes(&block)
    routes = Object.new
    routes.define_singleton_method(:recognize_path) do |_path, method: nil|
      next { controller: 'things', action: 'show' } if method.nil?
      raise ActionController::RoutingError, 'No route matches' unless method == 'POST'

      { controller: 'things', action: 'create' }
    end
    application = Struct.new(:routes).new(routes)

    created_rails = !defined?(::Rails)
    Object.const_set(:Rails, Module.new) if created_rails

    if ::Rails.respond_to?(:application)
      ::Rails.stub(:application, application, &block)
    else
      ::Rails.define_singleton_method(:application) { application }
      begin
        yield
      ensure
        ::Rails.singleton_class.send(:remove_method, :application)
      end
    end
  ensure
    Object.send(:remove_const, :Rails) if created_rails
  end

  # As outside a Rails application. Rails may be loaded (see above), but then has no application.
  def without_rails_application(&block)
    return yield unless defined?(::Rails) && ::Rails.respond_to?(:application)

    ::Rails.stub(:application, nil, &block)
  end
end
