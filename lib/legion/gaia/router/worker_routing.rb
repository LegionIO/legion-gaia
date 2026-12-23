# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'concurrent/map'
require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/gaia/mind/store'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    module Router
      class WorkerRouting
        include Legion::Logging::Helper

        attr_reader :allowed_worker_ids

        def initialize(allowed_worker_ids: [], **)
          raise ArgumentError, 'invalid worker allowlist' unless valid_allowlist?(allowed_worker_ids)

          @routes = Concurrent::AtomicReference.new(Concurrent::Map.new)
          @allowed_worker_ids = allowed_worker_ids.map { |id| id.dup.freeze }.freeze
        end

        def register(identity:, worker_id:, **)
          unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
            return { registered: false, reason: :invalid_identity }
          end
          return { registered: false, reason: :not_allowed } unless worker_allowed?(worker_id: worker_id)

          @routes.get[identity] = binding_for(worker_id: worker_id)
          { registered: true, identity: identity, worker_id: worker_id }
        end

        def resolve(owner = nil, identity: owner, tenant_id: nil, discover: false, **)
          return unless Legion::Gaia::Mind::Store.valid_id?(value: identity)

          routes = @routes.get
          route = routes[identity]
          return route if route && !route[:database]
          return unless discover || route

          worker = database_worker(identity, tenant_id)
          unless worker
            routes.delete_pair(identity, route) if route && route[:tenant_id] == tenant_id
            return
          end

          # A lookup may only update the exact binding it originally observed.
          unless same_worker?(route, worker, tenant_id)
            replacement = binding_for(worker_id: worker.worker_id, record_id: worker.id, tenant_id: tenant_id)
            changed = if route
                        routes.replace_pair(identity, route, replacement)
                      else
                        routes.put_if_absent(identity, replacement).nil?
                      end
            return unless changed

            route = replacement
          end
          route if current?(identity: identity, binding: route)
        end

        def current?(identity:, binding:, **)
          !binding.nil? && @routes.get[identity].equal?(binding)
        end

        def resolve_worker_id(owner = nil, identity: owner, tenant_id: nil, **)
          resolve(identity: identity, tenant_id: tenant_id)&.fetch(:worker_id)
        end

        def unregister(owner = nil, identity: owner, **)
          @routes.get.delete(identity)
        end

        def registered_identities(**)
          @routes.get.keys
        end

        def size(**)
          @routes.get.size
        end

        def clear!(**)
          # In-flight lookups must not repopulate a new attachment, even when
          # they started before this identity had a route.
          @routes.set(Concurrent::Map.new)
        end
        alias clear clear!

        def worker_allowed?(worker = nil, worker_id: worker, **)
          Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: worker_id) &&
            (allowed_worker_ids.empty? || allowed_worker_ids.include?(worker_id))
        end

        def resolve_from_db(owner = nil, identity: owner, tenant_id: nil, **)
          resolve(identity: identity, tenant_id: tenant_id, discover: true)&.fetch(:worker_id)
        end

        private

        def valid_allowlist?(ids)
          ids.is_a?(Array) && ids.all? do |id|
            Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: id)
          end
        end

        def binding_for(worker_id:, record_id: nil, tenant_id: nil)
          { worker_id: worker_id.dup.freeze, registered_at: Time.now.utc.freeze, database: !record_id.nil?,
            record_id: record_id, tenant_id: tenant_id&.dup&.freeze }.freeze
        end

        def same_worker?(route, worker, tenant_id)
          route && route[:worker_id] == worker.worker_id && route[:record_id] == worker.id &&
            route[:tenant_id] == tenant_id
        end

        # The worker's Entra application is not a human identity. Match only
        # the complete authenticated owner key, retaining tenant prefixes.
        def database_worker(identity, tenant_id)
          data = Legion::Settings[:data]
          return unless data[:connected] && data[:models][:loaded]

          workers = Legion::Data::Model::DigitalWorker.where(owner_msid: identity, lifecycle_state: 'active')
          workers = workers.where(worker_id: allowed_worker_ids) unless allowed_worker_ids.empty?
          rows = workers.limit(2).all
          return unless rows.one?

          worker = rows.first
          return unless worker.owner_msid == identity && worker.lifecycle_state == 'active'
          return if worker[:tenant_id] && worker[:tenant_id] != tenant_id

          worker if worker_allowed?(worker_id: worker.worker_id)
        end
      end
    end
  end
end
