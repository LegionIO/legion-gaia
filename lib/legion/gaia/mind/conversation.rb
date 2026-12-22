# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/initiative_claims'
require 'legion/extensions/agentic/language/settings'
require 'legion/gaia/mind/partnership'
require 'legion/gaia/mind/reasoning'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module Conversation
        include Legion::Logging::Helper

        CONCEPT_OUTCOMES = %w[confirmed rejected corrected forgotten kept].freeze

        def prepare_turn(frame:, identity:, conversation:, exchange:, previous_response: nil, **)
          params = frame.metadata
          return unless valid_turn?(identity, conversation, exchange, params[:project])
          return unless valid_event_key?(params[:event_key])

          return unless readable_turn?(frame.content)
          return if @store.observed?(identity: identity, event: ['input', conversation, exchange],
                                     replay_key: params[:event_key])
          return if legacy_input(identity: identity, conversation: conversation, project: params[:project],
                                 submitted: params[:submitted_exchange_id])

          recover_exposures(identity: identity)
          state = @store.read(identity: identity, empty: true)
          return unless state

          profile = experience(state, params[:project])
          partner = profile&.partnership
          return unless partner

          thread = partner.thread(conversation_id: conversation)
          clarification = linked_question(identity: identity, profile: profile, thread: thread,
                                          conversation: conversation, state: state, params: params)
          prior = if clarification
                    [clarification.delete(:prior)]
                  else
                    partner.prior(conversation: thread, content: frame.content)
                  end
          reader = Legion::Extensions::Agentic::Language::PartnerInsights.new(
            content: frame.content, prior: prior, domain: params[:domain], content_type: frame.content_type,
            previous_response: params[:in_reply_to] && previous_response, source_type: :human_direct,
            project_context: !params[:project].nil?, clarification: clarification
          )
          # A linked correction or withdrawal must be resolved before offering
          # the affected context in this reply.
          { reader: reader, revision: partner.revision, conversation: thread, immediate: !prior.empty? }
        end

        def record_concept_feedback(identity:, concept_id:, outcome:, evidence_id:, replacement: nil, project: nil,
                                    confirm: false, **)
          return { recorded: false, reason: :confirmation_required } if outcome.to_s == 'forgotten' && confirm != true

          valid = CONCEPT_OUTCOMES.include?(outcome.to_s) && valid_project?(project) &&
                  Legion::Gaia::Mind::Store.valid_id?(value: concept_id) &&
                  Legion::Gaia::Mind::Store.valid_id?(value: evidence_id)
          return { recorded: false, reason: :invalid_feedback } unless valid

          changed = through = nil
          result = @store.feedback(identity: identity, kind: 'concept', evidence_id: evidence_id,
                                   outcome: outcome, confirm: confirm, project: project) do |state, token|
            profile = experience(state, project)
            next { recorded: false, reason: :project_capacity } unless profile

            epoch = state[:history_epoch]
            status = profile.partnership.revise(id: concept_id, outcome: outcome.to_s, token: token,
                                                replacement: replacement)
            if epoch != state[:history_epoch]
              changed = profile.context.fetch(:key)
              through = state[:observations]
              discard_measurements!(state: state, context_key: changed)
            end
            status
          end
          if result[:recorded] && changed
            discard_turns(identity: identity, context_key: changed, through: through)
            result = result.merge(history_changed: true, context_key: changed)
          end
          message = "action=record_concept_feedback concept_id=#{concept_id} evidence_id=#{evidence_id} " \
                    "outcome=#{outcome} recorded=#{result[:recorded]} reason=#{result[:reason]}"
          result[:recorded] || result[:reason] == :duplicate ? log.info(message) : log.warn(message)
          result
        end

        def reserve_work(**, &) = initiative_claims.reserve_work(**, &)

        def current_work?(claim:, **) = initiative_claims.current_work?(claim: claim, **)

        def current_prompt?(identity:, item:, conversation_id:, exchange_id:, **)
          state = @store.read(identity: identity)
          context = state&.dig(:contexts)&.find { |row| row[:key] == item[:scope] }
          return false unless context

          partner = work_partnership(store: @store, state: state, context: context)
          partner.current_prompt?(item: item, conversation: partner.thread(conversation_id: conversation_id),
                                  input_id: @store.digest(parts: ['input', conversation_id, exchange_id]))
        end

        def recover_exposures(identity: nil, **)
          ledger = Legion::Gaia::ResponseAttribution
          return unless ledger.exposure_pending?(identity: identity)
          return unless Legion::Gaia.private_capability?(capability: :read) &&
                        Legion::Gaia.private_capability?(capability: :learn)

          if ledger.dirty? && !(Legion::Apollo::Local.started? &&
                                Legion::Gaia::TrackerPersistence.flush_tracker(tracker: ledger, store: Legion::Apollo::Local))
            raise IOError, 'GAIA delivery journal is still awaiting storage'
          end

          ledger.apply_exposures(identity: identity) do |owner, receipt|
            next unless Legion::Gaia::Mind::Store.valid_id?(value: owner)
            next if @store.observed?(identity: owner, event: ['exposure', receipt[:advisory_id]])

            outcome = record_exposure(identity: owner, receipt: receipt)
            if outcome&.dig(:recorded)
              log.info("action=exposure advisory_id=#{receipt[:advisory_id]} response_id=#{receipt[:response_id]}",
                       conv_id: receipt[:conversation_id], exchange_id: receipt[:exchange_id])
            end
            !%i[contained learning_paused].include?(outcome&.dig(:reason))
          end
        end

        def record_exposure(identity:, receipt:, **)
          visible = receipt[:visible_adjustment_ids]
          return unless visible&.one? && Legion::Gaia::Mind::Store.valid_id?(value: receipt[:response_id])

          adjustment = Array(receipt.dig(:selected, :adjustments)).find { |row| row[:adjustment_id] == visible.first }
          return unless adjustment && receipt[:identity] == identity && adjustment[:scope] == receipt[:context_key]
          return unless Array(receipt[:adjustment_ids]).include?(adjustment[:adjustment_id])

          if adjustment[:decision] == 'reference'
            references = turn_references(identity: identity, key: receipt[:context_key])
          end
          @store.update(identity: identity, event: ['exposure', receipt[:advisory_id]]) do |state, _token|
            context = state[:contexts].find { |row| row[:key] == receipt[:context_key] }
            next { recorded: false } unless context
            next { recorded: false } unless receipt[:dialogue_scope] == (state[:history_epoch] || state[:generation])

            partner = work_partnership(store: @store, state: state, context: context, references: references)
            thread = partner.thread(conversation_id: receipt[:conversation_id])
            token = @store.digest(parts: ['input', receipt[:conversation_id], receipt[:exchange_id]])
            partner.record_exposure!(item: adjustment, conversation: thread, input_id: token,
                                     reply: receipt[:response_id])
          end
        end

        def finish_work(claim:, response:, now: Time.now.to_i, **, &)
          initiative_claims.finish_work(claim: claim, response: response, now: now, &)
        end

        private

        def linked_question(identity:, profile:, thread:, conversation:, state:, params:)
          question = profile.partnership.clarification_context(conversation: thread, reply: params[:in_reply_to])
          return unless question

          linked = Legion::Gaia::ResponseAttribution.question_delivered?(
            identity: identity, response_id: params[:in_reply_to], context_key: profile.context[:key],
            dialogue_scope: state[:history_epoch] || state[:generation], conversation_id: conversation,
            advisory_id: params[:advisory_id], exchange_id: params[:response_exchange_id], fact_id: question[:fact_id]
          )
          question if linked
        end

        def initiative_claims
          @initiative_claims ||= Legion::Extensions::Agentic::Executive::GoalManagement::InitiativeClaims.new(
            store: @store, partnership: method(:work_partnership)
          )
        end

        def work_partnership(store:, state:, context:, references: method(:references_for), **)
          Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context,
                                              references: references)
        end

        def cache_turn(identity:, key:, turn:, result:, previous:, **)
          entry = ::Ractor.make_shareable(turn.merge(result.slice(:generation, :observations)), copy: true)
          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          @turns.update do |current|
            # Recheck the project if a correction or erasure may have committed first.
            delayed = !previous.equal?(current)
            next current if delayed && !current_turn?(state: @store.read(identity: identity), turn: entry)

            rows = current.dup
            if result[:history_changed]
              rows.delete_if do |id, queued|
                id.first == key.first && queued[:key] == entry[:key] && queued[:observations] < entry[:observations]
              end
            end
            rows[key.freeze] = entry
            discard_domain_counts!(turns: rows, key: key, delayed: delayed)
            (rows.size - limit).times { rows.shift }
            rows.freeze
          end
        end

        def discard_turns(identity:, context_key: nil, through: nil, **)
          owner = @store.owner_key(identity: identity)
          @turns.update do |current|
            current.reject do |key, turn|
              key.first == owner && (!context_key || turn[:key] == context_key) &&
                (!through || turn[:observations] <= through)
            end.freeze
          end
        end

        def readable_turn?(content)
          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          content.is_a?(String) && content.valid_encoding? && content.bytesize <= language[:max_input_bytes]
        end

        def stale_view?(view, partner, thread)
          return false unless view && %i[interpreted partial].include?(view[:status])

          view[:conversation] != thread || partner.revision != view[:revision] ||
            !Legion::Extensions::Extinction::Containment.allowed?(agent_id: @agent_id, capability: :reason,
                                                                  revision: view[:policy])
        end

        def learn_conversation(profile, turn, token, thread, result, delivered)
          partner = profile.partnership
          partner.note_turn(conversation: thread, token: token, result: result)
          if %i[interpreted partial].include?(result&.dig(:status))
            partner.learn(turn: turn, conversation: thread, token: token, imprint: profile.imprint,
                          delivered: delivered)
          elsif turn[:preferences].any?
            partner.refresh(imprint: profile.imprint)
          end
        end

        # An explicit literal instruction wins if two interpreters propose
        # conflicting changes on this same turn. Never count both as evidence.
        def combine(typed, insights)
          return typed unless insights

          parsed = typed.merge(insights.slice(:topic, :concepts, :cues, :relevant_ids, :clarification))
          parsed[:relevant_ids] = [] if parsed[:clarification]
          parsed[:domain] = insights[:domain] if parsed[:domain] == 'general'
          observed = typed[:preferences].map { |item| item.values_at(:domain, :scope, :task) }
          parsed[:preferences] = typed[:preferences] + insights[:preferences].reject do |item|
            observed.include?(item.values_at(:domain, :scope, :task))
          end
          seen = typed[:signals].map { |item| item.values_at(:domain, :focus, :scope) }
          parsed[:signals] = typed[:signals] + insights[:signals].reject do |item|
            # A difficulty in an open subject must not become a standing
            # priority for every other subject classified as "general".
            (item[:domain] == 'general' && item[:scope] != 'turn') ||
              seen.include?(item.values_at(:domain, :focus, :scope))
          end
          parsed
        end
      end
    end
  end
end
