# frozen_string_literal: true

require 'legion/gaia/mind/attachment'
require 'legion/gaia/mind/bond_evidence'
require 'legion/gaia/mind/pending_tick'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Contact, its replay marker and both independent counters commit
      # under the same Data Local transaction. Only the human turn is evidence.
      module Contact
        include Legion::Logging::Helper

        private

        # Old direct project input used the unqualified exchange as its
        # receipt. Accept the same label elsewhere only while the original
        # context can still be established from retained, committed evidence.
        def legacy_input(identity:, conversation:, project:, submitted:, state: nil, **)
          return unless project && submitted

          event = ['input', conversation, submitted]
          return unless @store.observed?(identity: identity, event: event)

          state ||= @store.read(identity: identity)
          token = @store.digest(parts: event)
          keys = legacy_contexts(state: state, token: token)
          return { recorded: false, reason: :ambiguous_legacy_input } unless keys.one?
          return unless keys.first == @store.digest(parts: ['project', project])

          { recorded: false, reason: :duplicate }
        end

        def legacy_contexts(state:, token:)
          return [] unless state

          keys = state.fetch(:pending_ticks, []).filter_map { |row| row[:context_key] if row[:event] == token }
          state.fetch(:contexts).each do |row|
            recent = row.fetch(:last_inputs, []) + Array(row.dig(:knowledge, :episodes))
            seen = row.dig(:attachment, :last_event) == token || Array(row.dig(:knowledge, :seen)).include?(token)
            keys << row[:key] if seen || recent.any? { |entry| entry[:id] == token }
          end
          keys.uniq
        end

        def accept_turn(identity:, state:, profile:, token:, turn:, content:, conversation:, interpretation:, metadata:)
          epoch = state[:history_epoch]
          dialogue = epoch || state[:generation]
          scope = profile.context[:key]
          delivered = prior_artifacts(identity: identity, metadata: metadata, context_key: scope, dialogue: dialogue)
          previous = profile.imprint
          status = profile.accept(turn: turn, token: token, conversation: conversation)
          imprint = profile.imprint
          record_contact!(identity: identity, state: state, profile: profile, token: token, metadata: metadata,
                          imprint: imprint)
          learn_conversation(profile, turn, token, conversation, interpretation, delivered)
          status[:withdrawal] = turn[:hold_capacity] ? :hold_capacity : :pending if turn[:withdrawal]
          answered = profile.partnership.onboard!(turn: turn, token: token, conversation: conversation,
                                                  previous: previous, imprint: imprint, reply: metadata[:in_reply_to])
          status[:clarification_answered] = true if answered == true
          status.merge!(history_changed: true, history_scope: state[:history_epoch]) if state[:history_epoch] != epoch
          record_domain!(context: profile.context, turn: turn, changed: status[:history_changed])
          status[:trace_status] = stage_measurement!(state: state, identity: identity, token: token, content: content,
                                                     context_key: scope, changed: status[:history_changed],
                                                     metadata: metadata)
          turn.merge!(key: scope, conversation: conversation, input_id: token)
          status.merge(imprint: imprint, scope: scope, reaction: turn[:reaction], dialogue_scope: dialogue,
                       generation: state[:generation], event_id: token,
                       interpreted: interpretation&.dig(:status) == :interpreted,
                       target_domains: turn[:preferences].map { |preference| preference[:domain] })
        end

        def record_contact!(identity:, state:, profile:, token:, metadata:, imprint:)
          Legion::Gaia::Mind::BondEvidence.advance!(
            state: state, token: token, channel_id: metadata[:channel_id], direct_address: metadata[:direct_address],
            imprint: imprint
          )
          record_attachment!(identity: identity, state: state, context: profile.context, event_id: token,
                             **metadata.slice(:channel_id, :direct_address))
          return unless @installation

          event_id = @store.digest(parts: ['contact', state[:generation], token])
          result = @installation.accept_observation(event_id: event_id)
          return if result[:success] || result[:reason] == :disabled

          raise IOError, 'installation observation could not be recorded'
        end
      end
    end
  end
end
