# frozen_string_literal: true

require 'legion/gaia/mind/goal_context'
require 'legion/gaia/mind/partnership'
require 'legion/gaia/mind/reasoning'
require 'legion/gaia/mind/reviewed_choice'
require 'legion/gaia/mind/turn_preparation'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module Conversation
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::TurnPreparation

        CONCEPT_OUTCOMES = %w[confirmed rejected corrected forgotten kept].freeze
        INSIGHTS = %i[topic concepts cues relevant_ids clarification direction requested_goal_id work_revision].freeze
        WORK_REQUIREMENTS = %i[research_need technical_question technical_target technical_revision
                               verification verification_revision].freeze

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
                                                replacement: replacement, evidence_ref: token)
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

        def reserve_work(operation: nil, **, &authorized)
          sources = work_sources(operation: operation, authorized: authorized)
          claim = initiative_claims(sources).reserve_work(operation: operation, **, &authorized)
          return claim unless claim && operation

          requirements = Legion::Gaia::Mind::GoalContext.work_requirements(
            store: @store, claim: claim, research: operation[:research]
          )
          if requirements[:research_need]
            log.debug("[gaia] action=goal_research operation_id=#{claim[:operation_id]} " \
                      "stage=#{claim.dig(:step, :stage)} need=#{requirements[:research_need]}")
          elsif requirements[:technical_question]
            source = requirements[:technical_target] ? :mind_growth : :detect
            log.debug { "[gaia] action=goal_question operation_id=#{claim[:operation_id]} source=#{source}" }
          end
          if requirements[:verification]
            log.info do
              "[gaia] action=goal_verification operation_id=#{claim[:operation_id]} source=apollo " \
                "stage=#{claim.dig(:step, :stage)} requirement=#{requirements[:verification]}"
            end
          end
          claim.merge(requirements, file_sources: sources)
        end

        def current_work?(claim:, **)
          sources = claim[:file_sources] if claim.is_a?(Hash)
          current_sources?(sources) && initiative_claims(sources).current_work?(claim: claim, **)
        end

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

        def exposed_adjustment(identity:, receipt:, **)
          visible = receipt[:visible_adjustment_ids]
          return unless visible&.one? && Legion::Gaia::Mind::Store.valid_id?(value: receipt[:response_id])

          adjustment = Array(receipt.dig(:selected, :adjustments)).find { |row| row[:adjustment_id] == visible.first }
          return unless adjustment && receipt[:identity] == identity && adjustment[:scope] == receipt[:context_key]
          return unless Array(receipt[:adjustment_ids]).include?(adjustment[:adjustment_id])

          adjustment.merge(advisory_id: receipt[:advisory_id])
        end
        private :exposed_adjustment

        def record_exposure(identity:, receipt:, **)
          adjustment = exposed_adjustment(identity: identity, receipt: receipt)
          return unless adjustment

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
          if claim.is_a?(Hash)
            sources = claim[:file_sources]
            return unless current_sources?(sources)

            research = claim.key?(:technical_question) || claim.key?(:research_need)
            current = Legion::Gaia::Mind::GoalContext.work_requirements(store: @store, claim: claim, research: research)
            unless current == claim.slice(*WORK_REQUIREMENTS)
              log.debug { "[gaia] action=goal_requirements operation_id=#{claim[:operation_id]} status=stale" }
              return
            end
          end
          initiative_claims(sources).finish_work(claim: claim, response: response, now: now, &)
        end

        private

        def work_partnership(store:, state:, context:, references: method(:references_for), **)
          Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context,
                                              references: references)
        end

        def cache_turn(identity:, key:, turn:, result:, previous:, digest: nil, **)
          scope = result.slice(:generation, :observations, :dialogue_scope, :interpretation_revision)
          entry = ::Ractor.make_shareable(turn.merge(scope, input_digest: digest), copy: true)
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

        def stale_view?(view, partner, thread)
          anchor = view && view[:dialogue_anchor]
          return true if anchor && anchor != partner.dialogue_anchor(conversation: thread)
          return false unless view && %i[interpreted partial].include?(view[:status])

          view[:conversation] != thread || partner.revision(conversation: thread) != view[:revision] ||
            !Legion::Extensions::Extinction::Containment.allowed?(agent_id: @agent_id, capability: :reason,
                                                                  revision: view[:policy])
        end

        def learn_conversation(profile, turn, token, thread, result, delivered, imprint:,
                               evidence_ref: nil, **source)
          partner = profile.partnership
          partner.note_turn(conversation: thread, token: token, result: result, evidence_ref: evidence_ref,
                            occurred_at: source[:occurred_at], speaker: source[:speaker])
          if %i[interpreted partial].include?(result&.dig(:status))
            partner.learn(turn:, conversation: thread, token:, imprint:, delivered:, evidence_ref: evidence_ref,
                          occurred_at: source[:occurred_at], speaker: source[:speaker])
          elsif turn[:preferences].any?
            partner.refresh(imprint:)
          end
        end

        # An explicit literal instruction wins if two interpreters propose
        # conflicting changes on this same turn. Never count both as evidence.
        def combine(typed:, insights:, project_context:, **)
          return typed unless insights

          parsed = typed.merge(insights.slice(*INSIGHTS))
          parsed[:relevant_ids] = [] if parsed[:clarification]
          parsed[:domain] = insights[:domain] if parsed[:domain] == 'general'
          # Language narrows standing claims to the verified project. Compare
          # their effective scope without rewriting the original instruction.
          choice_key = lambda do |item, qualifier|
            scope = project_context && item[:scope] == 'standing' ? 'project' : item[:scope]
            [item[:domain], item[qualifier], scope]
          end
          observed = typed[:preferences].map { |item| choice_key.call(item, :task) }
          parsed[:preferences] = typed[:preferences] + insights[:preferences].reject do |item|
            observed.include?(choice_key.call(item, :task))
          end
          parsed[:signals] = Legion::Gaia::Mind::ReviewedChoice.signals(literal: typed[:signals],
                                                                        reviewed: insights[:signals], key: choice_key)
          parsed
        end
      end
    end
  end
end
