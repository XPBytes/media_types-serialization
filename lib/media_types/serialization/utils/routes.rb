# frozen_string_literal: true

require 'action_controller/metal/exceptions'

module MediaTypes
  module Serialization
    module Utils
      # Url builders, looked up in the routes of its controller (serialization_routes).
      module Routes
        module_function

        # The actions of the controller of the request that the routes send its URL to with each of
        # +methods+, as { 'POST' => 'create' }. Empty when the context has no routes.
        def actions(context, methods)
          routes = context.send(:serialization_routes) if context.respond_to?(:serialization_routes, true)
          return {} if routes.nil?

          path = context.request.original_fullpath.split('?')[0]
          path = path.sub(ENV.fetch('RAILS_RELATIVE_URL_ROOT', ''), '')

          own = recognize(routes, path)
          return {} if own.nil?

          methods.each_with_object({}) do |method, result|
            found = recognize(routes, path, method: method)
            result[method] = found[:action] if found && found[:controller] == own[:controller]
          end
        end

        def recognize(routes, path, **environment)
          routes.recognize_path(path, **environment)
        rescue ::ActionController::RoutingError
          nil
        end
      end
    end
  end
end
