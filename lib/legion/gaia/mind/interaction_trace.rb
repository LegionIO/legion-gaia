# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/logging/helper'
require 'legion/gaia/mind/bond_evidence'

module Legion
  module Gaia
    class Mind
      # A failed private Memory write cannot undo an accepted lesson. The
      # pending measurement holds the receipt until Memory acknowledges it.
      module InteractionTrace
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        # Only protocol-generated IDs can be retried unattended. Free-form
        # client labels require an authenticated retry of the original event.
        OPAQUE_ID = /\A(?:(?:conv_|msg_|req_|turn_)?[a-f0-9]{16,64}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\z/i
        private_constant :OPAQUE_ID

        def self.descriptor(metadata:, **)
          channel = metadata[:channel_id].to_s
          return unless Legion::Gaia::Mind::BondEvidence.known_channel?(channel: channel)

          trace = { channel: channel, direct_address: metadata[:direct_address] == true }
          ids = metadata.values_at(:conversation_id, :exchange_id)
          trace[:correlation] = ids if opaque?(ids: ids)
          trace
        end

        def self.valid?(row:, **)
          trace = row[:trace]
          return false unless trace.is_a?(Hash) && [true, false].include?(trace[:direct_address])
          return false unless Legion::Gaia::Mind::BondEvidence.known_channel?(channel: trace[:channel])
          return true if trace.keys.sort == %i[channel direct_address]
          return false unless (trace.keys - [:retry_at]).sort == %i[channel correlation direct_address]
          return false if trace.key?(:retry_at) && !(trace[:retry_at].is_a?(Integer) && trace[:retry_at].positive?)

          ids = trace[:correlation]
          opaque?(ids: ids) && Legion::Gaia::KeyEncoding.digests(parts: ['input', *ids]).include?(row[:event])
        end

        def self.opaque?(ids:)
          ids.is_a?(Array) && ids.size == 2 && ids.all? { |id| id.is_a?(String) && OPAQUE_ID.match?(id) }
        end
        private_class_method :opaque?

        def commit_contact_trace(identity:, conversation_id:, exchange_id:, context_key:, bond_role: nil, **)
          return unless trace_allowed?(identity: identity)

          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
          ids = [conversation_id, exchange_id]
          event = @store.digest(parts: ['input', *ids])
          result = @store.update(identity: identity) do |state, _token|
            row = state.fetch(:pending_ticks, []).find do |item|
              item[:trace] && item[:event] == event && item[:context_key] == context_key
            end
            next { recorded: false } unless row && trace_allowed?(identity: identity)

            receipt = store_contact!(state: state, row: row, identity: identity, ids: ids, bond_role: bond_role)
            { recorded: receipt[:stored], trace: receipt }
          end
          trace = result[:trace]
          return unless trace

          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
          message = "action=commit_contact_trace conversation_id=#{conversation_id} exchange_id=#{exchange_id} " \
                    "event_id=#{event} stored=#{trace[:stored]} pending=#{trace[:pending]} duration_ms=#{elapsed}"
          if trace[:stored]
            log.info(message, conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
          else
            log.warn("#{message} reason=#{trace[:reason]}", conv_id: conversation_id, exchange_id: exchange_id,
                                                            duration_ms: elapsed)
          end
          trace
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: :commit_contact_trace,
                              conv_id: conversation_id, exchange_id: exchange_id)
          { stored: false, durable: false, pending: true, reason: :storage_unavailable }
        end

        private

        def trace_allowed?(identity:)
          Legion::Gaia.started? && Legion::Gaia.mind.equal?(self) && Legion::Gaia.current_mind_store?(store: @store) &&
            Legion::Gaia.private_capability?(capability: :read) &&
            Legion::Gaia.private_capability?(capability: :learn) &&
            !Legion::Gaia::BondRegistry.blocked?(identity: identity)
        end

        # When every slot belongs to an unacknowledged trace, keep those
        # receipts. A healthy local writer can still commit this event inside
        # the admission transaction without allocating another pending slot.
        def immediate_contact!(state:, row:, identity:, metadata:)
          return :trace_capacity unless row[:trace] && trace_allowed?(identity: identity)
          return :trace_capacity unless state[:owner] == @store.owner_key(identity: identity)

          ids = metadata.values_at(:conversation_id, :exchange_id)
          receipt = store_contact!(state: state, row: row, identity: identity, ids: ids)
          receipt[:stored] ? :stored : :trace_capacity
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: :immediate_contact)
          :trace_capacity
        end

        def due_contact(state:, now: Time.now.to_i)
          state.fetch(:pending_ticks).find do |row|
            next false unless row.dig(:trace, :correlation)

            deadline = row.dig(:trace, :retry_at)
            next true if !deadline || now >= deadline

            @trace_retry_at = [@trace_retry_at, deadline].compact.min
            false
          end
        end

        def retry_contact!(state:)
          pending = due_contact(state: state)
          return unless pending

          contact = Legion::Gaia::BondRegistry.all_bonds.find { |item| item[:observation_generation] == state[:generation] }
          identity = contact&.dig(:identity)
          unless identity && trace_allowed?(identity: identity) && @store.owner_key(identity: identity) == state[:owner]
            return
          end

          receipt = store_contact!(state: state, row: pending, identity: identity,
                                   ids: pending.dig(:trace, :correlation))
          unless receipt[:stored]
            pending[:trace][:retry_at] = Time.now.to_i + Legion::Settings[:gaia][:persistence][:flush_interval]
          end
          @measurement_rescan = true if due_contact(state: state)
          receipt[:stored] ? :stored : :deferred
        end

        def store_contact!(state:, row:, identity:, ids:, bond_role: nil)
          runner = @registry.runner_instances_for(identity: identity)&.dig(:Memory_Traces)
          result = write_contact(runner: runner, row: row, identity: identity, ids: ids, bond_role: bond_role) if runner
          unless result && result[:stored] == true && result[:durable] == true && result[:success] == true
            return { stored: false, durable: false, pending: true,
                     reason: result&.dig(:reason) || :memory_unavailable }
          end

          row.delete(:trace)
          state[:pending_ticks].delete(row) if row[:stage] == 'measured'
          { stored: true, durable: true, pending: false }
        end

        def write_contact(runner:, row:, identity:, ids:, bond_role:)
          trace = row.fetch(:trace)
          payload = {
            interaction_type: :text, channel: trace[:channel], direct_address: trace[:direct_address],
            identity: identity, conversation_id: ids.first, exchange_id: ids.last,
            context_key: row[:context_key], event_id: row[:event], generation: row[:generation]
          }
          if bond_role && bond_role == Legion::Gaia::BondRegistry.bond(identity: identity)
            payload[:bond_role] = bond_role
          end
          runner.store_trace(
            type: :episodic, identity: identity, agent_id: @agent_id, content_payload: payload,
            domain_tags: ['partner_interaction', trace[:channel], "partner:#{identity}"],
            origin: :direct_experience, receipt_id: row[:event], occurred_at: row[:received_at]
          )
        end
      end
    end
  end
end
