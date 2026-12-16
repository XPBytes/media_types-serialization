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
require 'action_view'

require 'media_types'

require 'minitest/mock'
require 'oj'

# Explicit formats, Vary, streaming bodies and Content-Type parameters (3.0.0).
class MediaTypes::NegotiationTest < Minitest::Test
  class ThingMediaType
    include ::MediaTypes::Dsl

    def self.organisation
      'acme'
    end

    use_name 'thing'

    validations do
      attribute :name, String

      version 1 do
        attribute :name, String
      end
    end
  end

  class ThingSerializer < ::MediaTypes::Serialization::Base
    validator ThingMediaType

    output versions: [nil, 1] do |obj, _version, _context|
      attribute :name, obj[:name]
    end
    output_alias 'application/json'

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

  class StreamSerializer < ::MediaTypes::Serialization::Base
    unvalidated 'text/csv'

    output_raw do |obj, _version, _context|
      consumed = obj[:consumed]

      Enumerator.new do |parts|
        consumed << 1
        parts << "a,b\n"
        consumed << 2
        parts << "c,d\n"
      end
    end
  end

  # Writes the rows of the object to io, and notes every row it generates (and its end) in the trail.
  class StreamExportSerializer < ::MediaTypes::Serialization::Base
    unvalidated 'text/csv'

    # A buffer the size of a row, so every row is sent as it is written.
    output_raw_stream buffer_size: 4 do |obj, _version, _context, io:|
      obj[:rows].each do |row|
        obj[:trail] << row
        io << row
      rescue StandardError
        raise unless obj[:rescue_errors]

        obj[:trail] << :rescued
      end
    ensure
      obj[:trail] << :ensure
    end
  end

  # Sets headers first, which a serializer can only do before the body is sent, then streams the rows.
  class PreludeStreamSerializer < ::MediaTypes::Serialization::Base
    unvalidated 'text/csv'

    output_raw do |obj, _version, context|
      obj[:headers].each { |name, value| context.headers[name] = value }

      stream do |io|
        obj[:rows].each do |row|
          obj[:trail] << row
          io << row
        end
      end
    end
  end

  # Stands in for the API viewer, which needs a Rails application; keeps the output it was asked to show.
  class RecordingViewer
    class << self
      attr_accessor :output

      def serialize(input, _media_type, context:)
        self.output = input[:output]
        'viewer'
      end
    end
  end

  class NotFound < StandardError
  end

  class Rejected < StandardError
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

  class ThingController < BaseController
    allow_output_serializer ThingSerializer
    allow_output_serializer CsvSerializer, only: %i[show missing]
    allow_input_serializer ThingSerializer, only: %i[create]

    output_error NotFound do |p, _error|
      p.title 'No such thing', lang: 'en'
      p.status_code :not_found
    end

    output_error Rejected do |p, _error|
      p.title 'Thing rejected', lang: 'en'
      p.status_code :unprocessable_entity
    end

    freeze_io!

    def show
      render_media(name: 'thing')
    end

    def rejected
      raise Rejected, 'Thing rejected'
    end

    def json_only
      render_media(name: 'json only')
    end

    def missing
      raise NotFound, 'No such thing'
    end

    def create
      render_media(deserialize!(request), status: :created)
    end

    def not_modified
      head :not_modified
    end
  end

  class StreamController < BaseController
    class << self
      attr_accessor :consumed
    end

    allow_output_serializer StreamSerializer
    allow_api_viewer serializer: RecordingViewer
    freeze_io!

    def index
      render_media(consumed: self.class.consumed)
    end
  end

  class StreamExportController < BaseController
    class << self
      attr_accessor :state
    end

    allow_output_serializer StreamExportSerializer, only: %i[export]
    allow_output_serializer PreludeStreamSerializer, only: %i[prelude]
    allow_api_viewer serializer: RecordingViewer
    freeze_io!

    def export
      render_media(self.class.state)
    end

    def prelude
      render_media(self.class.state)
    end
  end

  # Renders through ActionView, like ActionController::Base, where `render body:` turns an Enumerator into its #to_s.
  class ViewStreamController < ActionController::Metal
    include AbstractController::Callbacks
    include AbstractController::Rendering
    include ActionView::Layouts
    include ActionController::Rendering
    include ActionController::Renderers
    include ActionController::Rescue

    include MediaTypes::Serialization

    allow_output_serializer StreamSerializer
    freeze_io!

    def index
      render_media(consumed: [])
    end
  end

  class ViewerErrorController < BaseController
    allow_output_serializer ThingSerializer
    allow_api_viewer serializer: RecordingViewer

    output_error NotFound do |p, _error|
      p.title 'No such thing', lang: 'en'
      p.status_code :not_found
    end

    freeze_io!

    def missing
      raise NotFound, 'No such thing'
    end
  end

  THING_V1 = ThingMediaType.version(1).identifier

  def setup
    @response = ActionDispatch::Response.new
  end

  # Explicit format

  def test_path_format_serves_that_format_for_any_accept
    dispatch ThingController, :show, accept: '*/*', format: 'csv'
    assert_equal 'text/csv', media_type
    assert_equal "name\nthing\n", @response.body

    @response = ActionDispatch::Response.new
    dispatch ThingController, :show, accept: 'application/json', format: 'csv'
    assert_equal 200, @response.status
    assert_equal 'text/csv', media_type
  end

  def test_query_format_serves_that_format
    dispatch ThingController, :show, accept: 'application/json', query: 'format=csv'

    assert_equal 'text/csv', media_type
  end

  def test_explicit_json_format_wins_over_accept
    dispatch ThingController, :show, accept: 'text/csv', format: 'json'

    assert_equal 'application/json', media_type
    assert_equal({ 'name' => 'thing' }, Oj.load(@response.body))
  end

  def test_format_the_action_cannot_serve_is_not_acceptable
    dispatch ThingController, :json_only, accept: '*/*', format: 'csv'

    assert_equal 406, @response.status
  end

  def test_unknown_format_is_not_acceptable
    dispatch ThingController, :show, accept: '*/*', format: 'unknown'

    assert_equal 406, @response.status
  end

  def test_error_with_explicit_format_keeps_its_status
    dispatch ThingController, :missing, accept: 'application/problem+json', format: 'csv'

    assert_equal 404, @response.status
    assert_equal 'application/problem+json', media_type
  end

  # Problem status

  def test_problem_with_status_symbol_renamed_by_rack_keeps_its_status
    # https://github.com/XPBytes/media_types-serialization/issues/319
    dispatch ThingController, :rejected, accept: "#{THING_V1}, application/problem+json; q=0.5"

    assert_equal 422, @response.status
    assert_equal 'application/problem+json', media_type
  end

  def test_problem_in_api_viewer_keeps_its_status
    RecordingViewer.output = nil
    dispatch ViewerErrorController, :missing, accept: 'text/html', query: 'api_viewer=last'

    assert_equal 404, @response.status
    assert_equal 'viewer', @response.body
  end

  # Vary

  def test_vary_accept_on_render
    dispatch ThingController, :show, accept: THING_V1

    assert_equal 200, @response.status
    assert_includes vary, 'Accept'
  end

  def test_vary_accept_on_not_acceptable
    dispatch ThingController, :show, accept: 'application/xml'

    assert_equal 406, @response.status
    assert_includes vary, 'Accept'
  end

  def test_vary_accept_on_unsupported_media_type
    dispatch ThingController, :create, accept: 'application/problem+json', method: 'POST',
                                       content_type: 'application/xml', body: '<thing/>'

    assert_equal 415, @response.status
    assert_includes vary, 'Accept'
  end

  def test_vary_accept_on_endpoint_description
    with_rails_routes do
      dispatch ThingController, :show, accept: 'application/vnd.delftsolutions.endpoint_description.v1+json'
    end

    assert_equal 'application/vnd.delftsolutions.endpoint_description.v1+json', media_type
    assert_includes vary, 'Accept'
  end

  def test_vary_accept_on_problem
    # The action itself must be acceptable, or the freeze answers 406 before the error is raised.
    dispatch ThingController, :missing, accept: "#{THING_V1}, application/problem+json; q=0.5"

    assert_equal 404, @response.status
    assert_includes vary, 'Accept'
    assert_includes vary, 'Accept-Language'
  end

  def test_vary_accept_on_not_modified
    dispatch ThingController, :not_modified, accept: THING_V1

    assert_equal 304, @response.status
    assert_includes vary, 'Accept'
  end

  # Streaming

  def test_enumerator_result_is_streamed
    StreamController.consumed = []
    dispatch StreamController, :index, accept: 'text/csv'

    assert_equal 200, @response.status
    assert_equal 'text/csv', media_type
    assert_empty StreamController.consumed, 'the body was joined before it was sent'

    assert_equal "a,b\nc,d\n", @response.body
    assert_equal [1, 2], StreamController.consumed
  end

  def test_enumerator_streams_when_rendering_through_action_view
    _status, _headers, body = dispatch ViewStreamController, :index, accept: 'text/csv'

    assert_equal ["a,b\n", "c,d\n"], read(body)
  end

  def test_output_raw_stream_writes_while_the_body_is_read
    state = stream_state
    _status, _headers, body = dispatch StreamExportController, :export, accept: 'text/csv'

    assert_equal 200, @response.status
    assert_equal 'text/csv', media_type
    assert_empty state[:trail], 'the body was generated before it was sent'

    assert_equal ["a,b\n", "c,d\n", "e,f\n"], read(body)
    assert_equal ["a,b\n", "c,d\n", "e,f\n", :ensure], state[:trail]
  end

  def test_to_ary_does_not_generate_a_streaming_body
    state = stream_state
    _status, _headers, body = dispatch StreamExportController, :export, accept: 'text/csv'

    # Puma and Rack::ETag (Rack 3) call it. Rails 7.2 answers with an Enumerator over the body, Rails 6.1 with nil.
    body.to_ary if body.respond_to?(:to_ary)

    assert_empty state[:trail]
  end

  def test_streaming_sets_the_headers_that_keep_middleware_from_buffering
    stream_state
    _status, headers, _body = dispatch StreamExportController, :export, accept: 'text/csv'

    refute_nil header(headers, 'Last-Modified')
    assert_equal 'no-cache, no-transform', header(headers, 'Cache-Control')
    assert_equal 'no', header(headers, 'X-Accel-Buffering')
    assert_nil header(headers, 'Content-Length')
  end

  def test_streaming_keeps_the_headers_set_before_it
    stream_state(headers: { 'ETag' => '"export-1"', 'Cache-Control' => 'private', 'X-Accel-Buffering' => 'yes' })
    _status, headers, _body = dispatch StreamExportController, :prelude, accept: 'text/csv'

    assert_equal '"export-1"', header(headers, 'ETag')
    assert_nil header(headers, 'Last-Modified')
    assert_equal 'private, no-transform', header(headers, 'Cache-Control')
    assert_equal 'yes', header(headers, 'X-Accel-Buffering')
  end

  def test_stream_sends_the_headers_set_before_it
    state = stream_state(headers: { 'Content-Disposition' => 'attachment; filename="export.csv"' })
    _status, headers, body = dispatch StreamExportController, :prelude, accept: 'text/csv'

    assert_equal 'attachment; filename="export.csv"', header(headers, 'Content-Disposition')
    assert_empty state[:trail]
    assert_equal "a,b\nc,d\ne,f\n", read(body).join
  end

  def test_streaming_stops_when_the_client_disconnects
    state = stream_state(rescue_errors: true)
    _status, _headers, body = dispatch StreamExportController, :export, accept: 'text/csv'

    received = []
    assert_raises(IOError) do
      body.each do |chunk|
        # Stands in for the server failing to write to a client that went away.
        raise IOError, 'closed stream' unless received.empty?

        received << chunk
      end
    end

    assert_equal ["a,b\n"], received
    assert_equal ["a,b\n", "c,d\n", :ensure], state[:trail], 'the export went on generating rows nobody receives'
  end

  def test_rails_middleware_neither_buffers_nor_compresses_a_stream
    {
      'no headers' => {},
      'an ETag' => { 'ETag' => '"export-1"' },
      'a lowercase etag' => { 'etag' => '"export-1"' },
      # Rails drops no-transform from a Cache-Control with no-store when it commits the response.
      'no-store' => { 'Cache-Control' => 'no-store' }
    }.each do |description, prelude_headers|
      state = stream_state(headers: prelude_headers)
      env = Rack::MockRequest.env_for('/things/1', 'HTTP_ACCEPT' => 'text/csv', 'HTTP_ACCEPT_ENCODING' => 'gzip')

      _status, headers, body = rails_middleware.call(env)

      assert_empty state[:trail], "#{description}: the middleware read the body before it was sent"
      refute header(headers, 'ETag').to_s.start_with?('W/'), "#{description}: Rack::ETag computed an ETag"
      assert_nil header(headers, 'Content-Encoding'), "#{description}: Rack::Deflater compressed the stream"
      assert_includes header(headers, 'Cache-Control').to_s, 'no-transform', description

      assert_equal "a,b\nc,d\ne,f\n", read(body).join, description
      assert_equal ["a,b\n", "c,d\n", "e,f\n"], state[:trail], "#{description}: the body was generated more than once"
    end
  end

  def test_api_viewer_shows_a_streaming_body
    StreamController.consumed = []
    RecordingViewer.output = nil
    dispatch StreamController, :index, accept: 'text/html', query: 'api_viewer=last'

    assert_equal "a,b\nc,d\n", RecordingViewer.output
    assert_equal 'viewer', @response.body
    assert_equal [1, 2], StreamController.consumed
  end

  def test_api_viewer_stops_a_long_stream_and_drops_content_disposition
    rows = Array.new(200) { "#{'x' * 1023}\n" }
    state = stream_state(rows: rows, headers: { 'Content-Disposition' => 'attachment; filename="export.csv"' })
    RecordingViewer.output = nil

    _status, headers, _body = dispatch StreamExportController, :prelude, accept: 'text/html', query: 'api_viewer=last'

    assert_includes RecordingViewer.output, 'truncated'
    assert_operator state[:trail].size, :<, rows.size, 'the whole stream was generated for the preview'
    assert_nil header(headers, 'Content-Disposition')
  end

  def test_only_each_able_results_other_than_hash_stream
    controller = ThingController.new

    assert controller.send(:serialization_streaming_body?, [1, 2].each)
    refute controller.send(:serialization_streaming_body?, 'name')
    refute controller.send(:serialization_streaming_body?, { name: 'thing' })
    refute controller.send(:serialization_streaming_body?, nil)
  end

  # Content-Type parameters

  def test_content_type_with_parameters_matches_its_registration
    dispatch ThingController, :create, accept: THING_V1, method: 'POST',
                                       content_type: "#{THING_V1}; charset=utf-8", body: '{"name":"posted"}'

    assert_equal 201, @response.status
    assert_equal({ 'name' => 'posted' }, Oj.load(@response.body))
  end

  def test_unregistered_content_type_with_parameters_is_unsupported
    dispatch ThingController, :create, accept: 'application/problem+json', method: 'POST',
                                       content_type: 'application/xml; charset=utf-8', body: '<thing/>'

    assert_equal 415, @response.status
  end

  private

  def dispatch(controller, action, accept:, format: nil, query: '', method: 'GET', content_type: nil, body: '')
    env = {
      Rack::RACK_INPUT => StringIO.new(body),
      'REQUEST_METHOD' => method,
      'PATH_INFO' => '/things/1',
      'QUERY_STRING' => query,
      'HTTP_HOST' => 'example.org',
      'rack.url_scheme' => 'https',
      'HTTP_ACCEPT' => accept
    }
    env['CONTENT_TYPE'] = content_type unless content_type.nil?
    env['CONTENT_LENGTH'] = body.bytesize.to_s unless body.empty?
    env[ActionDispatch::Http::Parameters::PARAMETERS_KEY] = { format: format } unless format.nil?

    controller.new.dispatch(action, ActionDispatch::Request.new(env), @response)
  end

  def stream_state(rows: ["a,b\n", "c,d\n", "e,f\n"], headers: {}, rescue_errors: false)
    StreamExportController.state = { rows: rows, trail: [], headers: headers, rescue_errors: rescue_errors }
  end

  # The middleware of a Rails application that act on a response body, in the order Rails adds them (see
  # Rails::Application::DefaultMiddlewareStack), and Rack::Deflater where config.middleware.use puts it.
  def rails_middleware
    endpoint = lambda do |env|
      StreamExportController.new.dispatch(:prelude, ActionDispatch::Request.new(env), ActionDispatch::Response.new)
    end

    Rack::Builder.new do
      use Rack::Head
      use Rack::ConditionalGet
      use Rack::ETag, 'no-cache'
      use Rack::Deflater, sync: false
      run endpoint
    end
  end

  def read(body)
    chunks = []
    body.each { |chunk| chunks << chunk.dup }
    chunks
  ensure
    body.close if body.respond_to?(:close)
  end

  # Rails 6.1 keeps header names as they were set, Rack 3 in lower case.
  def header(headers, name)
    headers.find { |key, _value| key.to_s.casecmp?(name) }&.last
  end

  # The endpoint description looks up the routes of the Rails application, which these tests do not boot.
  # Rails itself may be loaded (the minitest plugin of railties defines it), so only Rails.application is faked.
  def with_rails_routes(&block)
    routes = Object.new
    routes.define_singleton_method(:recognize_path) { |_path, **_options| { controller: 'things', action: 'show' } }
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

  def media_type
    @response.content_type.to_s.split(';').first
  end

  def vary
    @response.headers['Vary'].to_s.split(',').map(&:strip)
  end
end
