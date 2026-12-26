# frozen_string_literal: true

require 'legion/extensions/coldstart/runners/coldstart'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/extensions/knowledge/helpers/approval_file'
require 'legion/extensions/privatecore/helpers/private_text'
require 'legion/gaia/advisory'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The host binds an installation to a live agent. Only a trusted local
      # operator or an authenticated contact can choose a personal scope.
      module Bootstrap
        include Legion::Logging::Helper

        def current_mind_store?(store:, **)
          !@mind_store.nil? && @mind_store.equal?(store) && store.current?
        end

        def refresh_bootstrap(**)
          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
          unavailable = { success: false, reason: :unavailable }
          result = with_active_operation(fallback: unavailable) do
            next unavailable if router_mode?

            store = @mind_store
            failure = { success: false, reason: :storage_unavailable }
            next failure unless bootstrap_ready?(store: store)

            # Store binding survives a temporary learning pause. Reading any
            # contact still requires the current private read grant.
            next failure unless Legion::Gaia::BondRegistry.restore_familiarity!(store: store)
            next failure unless bootstrap_ready?(store: store)

            if mind && private_capability?(capability: :read)
              Legion::Gaia::BondRegistry.all_bonds.each { |entry| calibration_runner_for(identity: entry[:identity]) }
            end
            progress = Legion::Extensions::Coldstart::Runners::Coldstart.begin_imprint
            if progress[:success] && bootstrap_ready?(store: store) && mind && private_capability?(capability: :read)
              progress = progress.merge(restored: restore_owners)
              restore_idle_clocks if @registry.tick_host
              @mind.recover_exposures
              recover_feedback
            end
            bootstrap_ready?(store: store) ? progress : failure
          end
          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
          log.info do
            "[gaia] action=refresh_bootstrap success=#{result[:success]} firmware_loaded=#{result[:firmware_loaded]} " \
              "reason=#{result[:reason]} duration_ms=#{elapsed}"
          end
          result
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: :refresh_bootstrap)
          { success: false, reason: :storage_unavailable }
        end

        def bootstrap_owner(identity:, project: nil, **)
          with_mind(identity, { success: false }, :learn) do |active|
            next { success: false, reason: :contained } unless private_capability?(capability: :read)
            next { success: false, reason: :firmware_unavailable } unless installation_progress[:firmware_loaded]

            result = active.bootstrap_owner(identity:, project:)
            # Only the trusted personal host binds its operator. An ordinary
            # contact on a shared listener cannot claim the local inventory.
            @installation_owner = @mind_store.owner_key(identity:) if result[:success] && project.nil?
            result
          end
        end

        def bootstrap_scope(identity:, project: nil, allow_paused: false, **)
          revoking = allow_paused == true
          with_mind(identity, {}, revoking ? :read : :learn, allow_paused: revoking) do |active|
            next {} unless revoking || installation_progress[:firmware_loaded]

            { token: active.bootstrap_scope(identity: identity, project: project) }
          end[:token]
        end

        # Called only after the durable erasure barrier. No private snapshot
        # needs to be reopened to derive the exact operator grant owner.
        def erase_source_approvals!(identity:, **)
          store = @mind_store
          failure = { erased: false, durable: false }
          return failure.merge(reason: :private_storage_unavailable) unless current_mind_store?(store: store)

          registry = Legion::Gaia::BondRegistry
          return failure.merge(reason: :unconfirmed) unless registry.terminating?(identity: identity) ||
                                                            registry.terminated?(identity: identity)

          key = store.generation_for_erasure(identity: identity)
          erased = Legion::Extensions::Knowledge::Helpers::ApprovalFile.new.erase_owner!(
            agent_id: store.agent_id, owner: key
          )
          log.debug { "[gaia] action=erase_source_approvals erased=#{erased == true}" }
          { erased: erased == true, durable: erased == true }
        end

        # A local operator receives a proposed settings row. Building it does
        # not activate a file, send its path or bypass current owner consent.
        def source_approval(identity:, path:, project: nil, approved: false, purpose: :reference,
                            sha256: nil, expires_at: nil, **)
          return unless approved == true

          agent = @agent_id
          scope = bootstrap_scope(identity: identity, project: project)
          return unless scope && agent && installation_progress[:firmware_loaded]

          row = Legion::Extensions::Knowledge::Helpers::ApprovedSources.approval(
            agent_id: agent, scope: scope, path: path, approved: true, purpose: purpose, sha256: sha256,
            expires_at: expires_at
          )
          candidate = row if agent == @agent_id && scope == bootstrap_scope(identity: identity, project: project)
          if candidate
            log.info do
              "[gaia] action=source_approval status=prepared purpose=#{purpose} document_id=#{row[:document_id]}"
            end
          else
            log.warn("[gaia] action=source_approval status=unavailable purpose=#{purpose}")
          end
          candidate
        end

        private

        def configured_agent_id(explicit)
          return explicit unless explicit.nil?

          # The optional host agent ID has no GAIA default. With neither ID,
          # the local store supplies its durable installation identity.
          configured = Legion::Settings[:gaia][:agent_id] || Legion::Settings[:agent]&.[](:id)
          configured&.to_s unless configured.to_s == 'default'
        end

        def initialize_mind(configured_id)
          @idle_clocks_restored = false
          @mind = nil
          @agent_id = configured_id
          @mind_store = Legion::Gaia::Mind::Store.open(agent_id: @agent_id) do |store:, identity:, capability:|
            started? && @persistence_ready && current_mind_store?(store: store) &&
              private_capability?(capability: capability) && !identity_lifecycle_blocked?(identity: identity)
          end
          # Bind once per boot. Concurrent refreshes must not replace the proof
          # of an in-flight imprint or reinstall a verifier during shutdown.
          installation_store = @mind_store
          Legion::Extensions::Coldstart::Helpers::Bootstrap.verify_with do
            installation_checks(store: installation_store)
          end
          unless @mind_store
            log.warn('[gaia] action=initialize_mind status=unavailable reason=no_store')
            return
          end

          @agent_id = @mind_store.agent_id
          @containment_ready = Legion::Extensions::Extinction::Containment.prepare!
          unless @containment_ready
            log.warn('[gaia] action=initialize_mind status=unavailable reason=containment_not_ready')
            return
          end

          # A live pause hides the working mind without losing its grants,
          # owner or history. Erasure must still be able to reach the store.
          installation = Legion::Extensions::Coldstart::Helpers::Bootstrap.instance
          @mind = Legion::Gaia::Mind.new(store: @mind_store, registry: Legion::Gaia::Registry.instance,
                                         installation: installation) do |owner:|
            @persistence_ready && work_owner?(owner: owner)
          end
        rescue Sequel::Error, IOError => e
          handle_exception(e, level: :warn, operation: 'gaia.mind.start')
        end

        def installation_progress
          unless @mind_store&.current? && !router_mode?
            return { scope: :installation, firmware_loaded: false,
                     reason: :unavailable }
          end

          Legion::Extensions::Coldstart::Runners::Coldstart.coldstart_progress
        rescue Sequel::Error, IOError => e
          handle_exception(e, level: :warn, operation: :coldstart_progress)
          { scope: :installation, firmware_loaded: false, reason: :storage_unavailable }
        end

        def bootstrap_ready?(store:)
          started? && !router_mode? && @persistence_ready && current_mind_store?(store: store) &&
            Legion::Gaia::BondRegistry.lifecycle_ready?
        end

        def installation_checks(store:)
          return unless bootstrap_ready?(store: store) && mind

          containment = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          safe = containment[:available] && containment[:level].zero? && private_capability?(capability: :learn)
          { containment: safe, authority: verified_owner_boundary?, privacy: privacy_enforced? }
        end

        def verified_owner_boundary?
          human = { requested_by: { type: :human, principal_id: @agent_id } }
          service = { requested_by: { type: :service, principal_id: @agent_id } }
          alias_only = { requested_by: { type: :human, identity: @agent_id } }
          Legion::Gaia::Advisory.human_identity(caller: human) == @agent_id &&
            Legion::Gaia::Advisory.human_identity(caller: service).nil? &&
            Legion::Gaia::Advisory.human_identity(caller: alias_only).nil?
        end

        def privacy_enforced?
          excluded_turn?(metadata: { gaia_private: true }) && excluded_turn?(metadata: { generated: true }) &&
            !Legion::Extensions::Privatecore::Helpers::PrivateText.eligible?(text: 'a' * 64)
        end

        def restore_owners
          totals = { profiles: 0, preferences: 0, references: 0 }
          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          bonds = Legion::Gaia::BondRegistry.all_bonds.max_by(limit) { |bond| bond[:last_reinforced].to_f }
          bonds.each do |bond|
            identity = bond[:identity]
            next unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
            next if identity_lifecycle_blocked?(identity: identity)

            summary = mind&.restore_owner(identity: identity)
            totals.merge!(summary) { |_key, previous, count| previous + count } if summary
          rescue Legion::Gaia::Mind::Store::InvalidSnapshot => e
            handle_exception(e, level: :warn, operation: :restore_owner)
          end
          log.debug do
            "[gaia] action=restore_owners candidates=#{bonds.size} profiles=#{totals[:profiles]} " \
              "preferences=#{totals[:preferences]} references=#{totals[:references]}"
          end
          totals
        end
      end
    end
  end
end
