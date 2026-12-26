# frozen_string_literal: true

require 'legion/gaia/mind/attachment'
require 'legion/gaia/mind/bond_evidence'
require 'legion/gaia/mind/pending_tick'
require 'legion/gaia/mind/reviewed_choice'
require 'legion/gaia/mind/turn_learning'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Contact, its replay marker and both independent counters commit
      # under the same Data Local transaction. Only the human turn is evidence.
      module Contact
        include Legion::Logging::Helper

        private

        def valid_turn?(identity, conversation, exchange, project)
          valid_project?(project) &&
            [identity, conversation, exchange].all? { |id| Legion::Gaia::Mind::Store.valid_id?(value: id) }
        end

        def valid_event_key?(key)
          key.nil? || (key.is_a?(String) && key.ascii_only? && key.match?(/\A[0-9a-f]{64}\z/))
        end

        def contact_rejection(identity:, conversation_id:, exchange_id:, project:, replay_key:)
          return :invalid_scope unless valid_turn?(identity, conversation_id, exchange_id, project)
          return :invalid_event_key unless valid_event_key?(replay_key)
          return :contained unless @store.authorized?(identity: identity, capability: :learn)

          nil
        end

        def turn_key(identity, conversation, exchange)
          [@store.owner_key(identity: identity), @store.digest(parts: [conversation, exchange])]
        end

        def parse_turn(content, content_type, metadata, project, insights)
          parsed = Legion::Extensions::Agentic::Language.partner_signals(
            content: content, content_type: content_type, source_type: :human_direct, include_task_source: true,
            **metadata.slice(:domain, :role, :quoted, :forwarded, :document, :tool_call_id, :tool_result, :replayed)
          )
          parsed[:observed_domain] = parsed[:domain]
          if insights&.dig(:reviewed_choice)
            Legion::Gaia::Mind::ReviewedChoice.reconcile!(typed: parsed, revision: insights[:reviewed_choice], project:)
          end
          parsed = combine(typed: parsed, insights: insights, project_context: !project.nil?)
          Legion::Gaia::Mind::TurnLearning.resolve_task!(turn: parsed, insights:, project:)
          limits = Legion::Settings[:extensions][:agentic][:language][:partner]
          size = limits.values_at(:max_signal_bytes, :max_input_bytes).min
          ordinary = content.is_a?(String) && content.bytesize <= size && !content.include?('`')
          parsed[:delimited] = ordinary && content.match?(/[\r\n:]/)
          parsed[:routing_only] = !ordinary || parsed[:delimited]
          separate_reaction!(turn: parsed, metadata: metadata)
          log.debug do
            "[gaia] action=parse_turn task=#{parsed[:domain]} interpreted=#{!insights.nil?} " \
              "preferences=#{parsed[:preferences].size} signals=#{parsed[:signals].size} " \
              "routing_only=#{parsed[:routing_only]} reaction=#{!parsed[:reaction].nil?}"
          end
          parsed
        end

        def separate_reaction!(turn:, metadata:)
          references = metadata.values_at(:in_reply_to, :advisory_id, :response_exchange_id)
          return unless references.any? { |ref| !ref.to_s.strip.empty? }

          paired, standalone = turn[:signals].partition do |signal|
            !signal[:veto] && %w[accepted rejected].include?(signal[:kind])
          end
          turn[:signals] = standalone
          turn[:reaction] = paired.first if paired.one?
        end

        def queued_interpretation?(interpretation:, profile:, conversation:)
          return false unless interpretation&.dig(:status) == :queued

          current = interpretation[:conversation] == conversation && interpretation[:policy] &&
                    interpretation[:revision] == profile.partnership.revision(conversation:)
          log.warn('[gaia] action=stage_interpretation status=rejected reason=stale_view') unless current
          current
        end

        # Retain the fields needed to recognize a repeated choice.
        # Only the local reader retains the prompt and the previous answer.
        def interpretation_receipt(state:, profile:, token:, turn:, interpretation:, metadata:)
          key = interpretation.slice(:policy, :revision, :conversation, :amendment_digest).merge(
            domain: turn[:domain],
            forecast: profile.pending_forecast,
            preferences: turn[:preferences].map { |item| item.slice(:domain, :scope, :task) },
            signals: turn[:signals].map { |item| item.slice(:domain, :focus, :scope, :kind) }
          )
          key[:contact_clock] = contact_clock if clock_contact?(turn:, metadata:)
          revision = interpretation_revision(state:, profile:, key:, token:, observations: state[:observations])
          key = ::Ractor.make_shareable(key, copy: true)
          key = key.merge(boot: Legion::Gaia.memory_snapshot_scope&.fetch(:generation)).freeze if @installation
          { interpretation_key: key, interpretation_revision: revision.freeze }
        end

        # Partnership covers edits to knowledge and preferences. Executive records
        # each new decision, including reversals, in recent_ids. Other evidence
        # can arrive before it earns an agenda entry, so bind its latest IDs too.
        def interpretation_revision(state:, profile:, key:, token:, observations:,
                                    revision: profile.partnership.revision(conversation: key[:conversation]))
          context = profile.context
          events = %i[choices episodes outcomes release_measurements].map { |field| context.dig(field, -1, :id) }
          @store.digest(parts: [state[:owner], state[:generation], context[:key], context[:work_epoch],
                                state[:history_epoch], revision, key.except(:boot), token, observations,
                                context.dig(:agenda, :recent_ids, -1), events])
        end

        # An asynchronous result can refine only the original, still retained
        # contact. Never recreate a forgotten turn or add a second observation.
        def cache_reviewed_prose(identity:, conversation_id:, exchange_id:, input:, details:)
          return unless details

          key = turn_key(identity, conversation_id, exchange_id)
          @turns.update do |current|
            row = current[key]
            next current unless row && (row[:delimited] || details.keys == [:direction] || details[:confirmed_neutral])
            next current unless row.values_at(:generation, :key, :input_id, :interpretation_revision) ==
                                input.values_at(:generation, :scope, :event_id, :interpretation_revision)

            rows = current.merge(key => ::Ractor.make_shareable(row.merge(details), copy: true))
            discard_domain_counts!(turns: rows, key: key, delayed: true) if details.key?(:domain)
            rows.freeze
          end
        end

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
          unless keys.one?
            log.warn("[gaia] action=check_contact status=rejected reason=ambiguous_legacy_input matches=#{keys.size}")
            return { recorded: false, reason: :ambiguous_legacy_input }
          end
          return unless keys.first == @store.digest(parts: ['project', project])

          log.debug { "[gaia] action=check_contact status=duplicate scope=#{keys.first} event_id=#{token}" }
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

        def commit_contact(origin:, event:, retry_digest:, references:, content:, content_type:, metadata:,
                           interpretation:)
          identity, conversation_id, project = origin.values_at(:identity, :conversation, :project)
          turn = nil
          ratings = linked_ratings(identity:, project:, metadata:, content:, interpretation:)
          # Only the local job receives the digest of the actual admitted input.
          interpretation = interpretation.merge(amendment_digest: retry_digest) if interpretation&.dig(:match)
          result = @store.update(identity:, event:, replay_key: metadata[:event_key], retry_digest:) do |state, token|
            prior = legacy_input(**origin, state: state)
            next prior if prior

            profile = experience(state, project, references: references)
            next { recorded: false, reason: :project_capacity } unless profile

            partner = profile.partnership
            conversation = partner.thread(conversation_id: conversation_id)
            if stale_view?(interpretation, partner, conversation)
              next { recorded: false, reason: :stale_interpretation }
            end

            turn = parse_turn(content, content_type, metadata, project, interpretation&.dig(:turn))
            turn[:bond] = @standing_profile.before_contact(store: @store, state: state)
            evidence = profile.partner_evidence
            receipt = accept_turn(identity:, state:, profile:, token:, turn:, content:, conversation:, interpretation:,
                                  metadata:, ratings:)
            remember_human!(profile:, state:, turn:, metadata:, retry_digest:, interpretation:, receipt:, token:)
            changes = profile.evidence_changes(previous: evidence)
            remember_contact_clock!(state:, turn:, metadata:, changes:)
            receipt.merge(evidence_changes: changes)
          end
          [result, turn]
        end

        def accept_turn(identity:, state:, profile:, token:, turn:, content:, conversation:, interpretation:, metadata:,
                        ratings:)
          epoch = state[:history_epoch]
          dialogue = epoch || state[:generation]
          context = profile.context
          scope = context[:key]
          queued = queued_interpretation?(interpretation: interpretation, profile: profile, conversation: conversation)
          delivered = delivered_ratings(ratings:, identity:, metadata:, context_key: scope, dialogue:, comment: content)
          previous = Legion::Gaia::Mind::Experience.imprint_for(state:)
          status = profile.accept(turn: turn, token: token, conversation: conversation, awaiting_review: queued,
                                  received_at: metadata[:received_at])
          imprint = Legion::Gaia::Mind::Experience.imprint_for(state:)
          record_contact!(identity:, state:, profile:, token:, metadata:, imprint:)
          learn_conversation(profile, turn, token, conversation, interpretation, delivered, imprint:)
          review_contact!(status: status, profile: profile, turn: turn, token: token, interpretation: interpretation)
          answered = profile.partnership.onboard!(identity:, turn:, token:, conversation:, previous:, imprint:,
                                                  reply: metadata[:in_reply_to])
          status[:clarification_answered] = true if answered == true
          status.merge!(history_changed: true, history_scope: state[:history_epoch]) if state[:history_epoch] != epoch
          record_domain!(context: context, turn: turn, changed: status[:history_changed])
          status[:trace_status] = stage_measurement!(state: state, identity: identity, token: token, content: content,
                                                     context_key: scope, changed: status[:history_changed],
                                                     metadata: metadata)
          turn.merge!(key: scope, conversation: conversation, input_id: token, work_epoch: context[:work_epoch])
          turn[:question_need] = interpretation[:question_need] if queued
          status.merge!(interpretation_receipt(state:, profile:, token:, turn:, interpretation:, metadata:)) if queued
          status.merge(imprint: imprint, scope: scope, reaction: turn[:reaction], dialogue_scope: dialogue,
                       generation: state[:generation], event_id: token,
                       interpreted: interpretation&.dig(:status) == :interpreted,
                       target_domains: turn[:preferences].map { |preference| preference[:domain] })
        end

        def review_contact!(status:, profile:, turn:, token:, interpretation:)
          status[:withdrawal] = turn[:hold_capacity] ? :hold_capacity : :pending if turn[:withdrawal]
          return unless turn[:delimited]

          pending = profile.pending_forecast if interpretation&.dig(:status) == :interpreted
          Legion::Gaia::Mind::FollowUp.reviewed_prose!(profile:, turn:, token:, pending:)
          # A proposed domain without supporting evidence cannot replace
          # the original route in either the retained turn or its signal.
          turn[:domain] = turn[:observed_domain]
          status[:task] = turn[:domain]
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

          log.warn("[gaia] action=record_contact status=failed event_id=#{event_id} reason=#{result[:reason]}")
          raise IOError, 'installation observation could not be recorded'
        end
      end
    end
  end
end
