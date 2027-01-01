# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/logging/helper'
require 'legion/extensions/agentic/memory/trace/client'
require 'legion/extensions/agentic/social/attachment'
require 'legion/extensions/agentic/social/task_evidence'

module Legion
  module Gaia
    class Mind
      # The accepted input, replay marker and compact model commit together.
      # Every read reconstructs the model from that same scoped snapshot.
      module Attachment
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        def self.scope(state:, context:, **)
          keys = Legion::Gaia::KeyEncoding.digests(parts: ['attachment', state[:owner], state[:generation],
                                                           context[:key]])
          prior = context.dig(:attachment, :scope)
          keys.include?(prior) ? prior : keys.first
        end

        def self.valid?(state:, **)
          total = 0
          state[:contexts].each do |context|
            unless context.key?(:attachment)
              return false if context.key?(:absence_candidate)

              next
            end
            key = scope(state: state, context: context)
            snapshot = context[:attachment]
            return false unless Legion::Extensions::Agentic::Social::Attachment::Subject.valid_snapshot?(
              snapshot: snapshot, scope: key
            )

            total += snapshot[:model][:interaction_count]
            next unless context.key?(:absence_candidate)

            mark = context[:absence_candidate]
            return false unless mark.is_a?(Hash) && mark.keys.sort == %i[at contact_id scope]
            return false unless mark[:scope] == key && mark[:at].is_a?(Integer) && !mark[:at].negative?
            unless Legion::Extensions::Agentic::Social::Attachment::Subject.digest?(value: mark[:contact_id])
              return false
            end
          end
          total <= state[:observations]
        end

        # Read only the exact accepted turn and its task. This method neither
        # consumes a receipt nor creates an additional observation.
        def task_evidence(identity:, context_key:, conversation_id:, exchange_id:, **)
          turn = @turns.get[turn_key(identity, conversation_id, exchange_id)]
          return {} unless turn && turn[:key] == context_key

          state = @store.read(identity: identity)
          return {} unless current_turn?(state: state, turn: turn)

          context = state[:contexts].find { |row| row[:key] == context_key }
          snapshot = context&.dig(:attachment)
          return {} unless snapshot && snapshot[:last_event] == turn[:input_id]

          policy = Legion::Settings[:gaia][:learning][:evidence]
          evidence = Legion::Extensions::Agentic::Social::TaskEvidence.new(
            subject: attachment_subject(identity: identity, context: context, state: state), snapshot: snapshot,
            context_key: context_key, generation: state[:generation], task: turn[:domain],
            choices: task_choices(task: turn[:domain], context: context, limit: policy[:max_choices]),
            outcomes: context[:outcomes].last(policy[:max_outcomes])
          )
          { task_evidence: evidence, agent_id: @agent_id, generation: state[:generation],
            context_key: context_key, event_id: snapshot[:last_event] }
        end

        def attachment_reflection(identity:, context_key:, conversation_id: nil, exchange_id: nil, **)
          state = @store.read(identity: identity)
          context = state && state[:contexts].find { |row| row[:key] == context_key }
          return { status: :skipped, reason: :no_contact } unless context&.dig(:attachment)

          if conversation_id || exchange_id
            event = @store.digest(parts: ['input', conversation_id, exchange_id])
            return { status: :skipped, reason: :stale_contact } unless context[:attachment][:last_event] == event
          end

          result = reflect_attachment(identity: identity, state: state, context: context)
          return result unless context[:pursuit] && result[:success] && result[:bonds_reflected] == 1
          return result unless result[:partner_bond]

          partner = work_partnership(store: @store, state: state, context: context)
          feedback = partner.approach_feedback
          return result unless feedback&.any?

          result.merge(partner_bond: result[:partner_bond].merge(approach_feedback: feedback))
        end

        # Only a local review candidate is persisted. No notification, intent,
        # human observation or pending execution is created by this operation.
        def review_contact_gaps(identity:, now:, authorized:, **)
          return { candidates: 0 } unless authorized.call

          state = @store.read(identity: identity)
          return { candidates: 0 } unless state

          count = state[:contexts].count do |context|
            next false unless context[:attachment] && authorized.call

            key = context[:key]
            contact = contact_id(identity: identity, context: context, state: state)
            next false unless gap_eligible?(context: context, contact: contact, now: now)

            next false unless current_gap?(identity: identity, state: state, context: context, contact: contact,
                                           now: now)

            reserve_gap?(identity: identity, key: key, contact: contact, now: now, authorized: authorized)
          end
          { candidates: count }
        end

        private

        def task_choices(task:, context:, limit:)
          Legion::Extensions::Agentic::Social::TaskEvidence.choices(
            task: task, records: context[:choices]
          ).last(limit)
        end

        def attachment_subject(identity:, state:, context:)
          key = Legion::Gaia::Mind::Attachment.scope(state: state, context: context)
          Legion::Extensions::Agentic::Social::Attachment::Subject.new(
            identity: identity, agent_id: @agent_id, scope: key
          )
        end

        def attachment_runner(identity:)
          return @registry.attachment_for(identity: identity) if @registry

          # A standalone Mind has no discovery host. Its scoped state still
          # belongs solely to the transactional record, never a global runner.
          Legion::Extensions::Agentic::Social::Attachment::Client.new
        end

        def record_attachment!(identity:, state:, context:, event_id:, channel_id: nil, direct_address: nil, **)
          subject = attachment_subject(identity: identity, state: state, context: context)
          result = attachment_runner(identity: identity).update_attachment(
            identity: identity, agent_id: @agent_id, subject: subject, snapshot: context[:attachment],
            event_id: event_id, channel_id: channel_id, direct_address: direct_address
          )
          unless result[:success] && result[:agents_updated] == 1
            raise Legion::Gaia::Mind::Store::InvalidUpdate, 'attachment update rejected'
          end

          context[:attachment] = result.fetch(:snapshot)
        end

        def reflect_attachment(identity:, state:, context:, pattern: nil, now: Time.now.utc)
          subject = attachment_subject(identity: identity, state: state, context: context)
          attachment_runner(identity: identity).reflect_on_bonds(
            identity: identity, agent_id: @agent_id, subject: subject, snapshot: context[:attachment],
            pattern: pattern, min_intervals: Legion::Settings[:gaia][:absence][:min_intervals], now: now
          )
        end

        def contact_id(identity:, context:, state:)
          @store.digest(parts: [@agent_id, identity, context[:key], state[:generation],
                                context[:attachment][:last_event]])
        end

        def gap_eligible?(context:, contact:, now:)
          options = Legion::Settings[:gaia][:absence]
          return false unless options[:enabled] == true
          return false unless context.dig(:attachment, :model, :interaction_count) > options[:min_intervals]

          mark = context[:absence_candidate]
          !mark || (mark[:contact_id] != contact && now.to_i - mark[:at] >= options[:cooldown])
        end

        def current_gap?(identity:, state:, context:, contact:, now:)
          pattern = Legion::Extensions::Agentic::Memory::Trace::Client.new.contact_pattern(
            identity: identity, agent_id: @agent_id, context_key: context[:key], generation: state[:generation]
          )
          return false unless pattern[:success] == true && pattern[:contact_id] == contact

          reflection = reflect_attachment(identity: identity, context: context, state: state,
                                          pattern: pattern, now: now)
          reflection.dig(:partner_bond, :absence_exceeds_pattern) == true
        end

        def reserve_gap?(identity:, key:, contact:, now:, authorized:)
          result = @store.update(identity: identity) do |current, _|
            context = current[:contexts].find { |row| row[:key] == key }
            next { recorded: false } unless context&.dig(:attachment) && authorized.call
            next { recorded: false } unless contact_id(identity: identity, context: context, state: current) == contact
            next { recorded: false } unless gap_eligible?(context: context, contact: contact, now: now)

            # A trace can be withdrawn after the initial projection. Recheck
            # it inside the same local transaction that reserves the gap.
            next { recorded: false } unless current_gap?(identity: identity, state: current, context: context,
                                                         contact: contact, now: now) && authorized.call

            context[:absence_candidate] = { scope: context[:attachment][:scope], at: now.to_i, contact_id: contact }
            { recorded: true }
          end
          result[:recorded] == true
        end
      end
    end
  end
end
