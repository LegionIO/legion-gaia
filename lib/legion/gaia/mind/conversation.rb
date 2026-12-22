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

          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          limit = language[:max_input_bytes]
          return unless frame.content.is_a?(String) && frame.content.valid_encoding? && frame.content.bytesize <= limit
          return if @store.observed?(identity: identity, event: ['input', conversation, exchange],
                                     replay_key: params[:event_key])

          state = @store.read(identity: identity, empty: true)
          return unless state

          partner = experience(state, params[:project])&.partnership
          return unless partner

          thread = partner.thread(conversation_id: conversation)
          prior = partner.prior(conversation: thread, content: frame.content)
          reader = Legion::Extensions::Agentic::Language::PartnerInsights.new(
            content: frame.content, prior: prior, domain: params[:domain], content_type: frame.content_type,
            previous_response: params[:in_reply_to] && previous_response, source_type: :human_direct,
            project_context: !params[:project].nil?
          )
          { reader: reader, revision: partner.revision, conversation: thread }
        end

        def record_concept_feedback(identity:, concept_id:, outcome:, evidence_id:, replacement: nil, project: nil,
                                    confirm: false, **)
          return { recorded: false, reason: :confirmation_required } if outcome.to_s == 'forgotten' && confirm != true

          valid = CONCEPT_OUTCOMES.include?(outcome.to_s) && valid_project?(project) &&
                  Legion::Gaia::Mind::Store.valid_id?(value: concept_id) &&
                  Legion::Gaia::Mind::Store.valid_id?(value: evidence_id)
          return { recorded: false, reason: :invalid_feedback } unless valid

          result = @store.update(identity: identity, event: ['concept', evidence_id]) do |state, token|
            profile = experience(state, project)
            next { recorded: false, reason: :project_capacity } unless profile

            profile.partnership.revise(id: concept_id, outcome: outcome.to_s, token: token, replacement: replacement)
          end
          discard_turns(identity) if result[:recorded]
          result
        end

        def reserve_work(now: Time.now.to_i, **, &)
          initiative_claims.reserve_work(now: now, &)
        end

        def current_work?(claim:, now: Time.now.to_i, **)
          initiative_claims.current_work?(claim: claim, now: now)
        end

        def record_exposure(identity:, receipt:, **)
          adjustment = Array(receipt.dig(:selected, :adjustments)).find { |row| row[:kind] == 'clarification' }
          return unless adjustment && receipt[:identity] == identity && adjustment[:scope] == receipt[:context_key]
          return unless Array(receipt[:adjustment_ids]).include?(adjustment[:adjustment_id])

          @store.update(identity: identity, event: ['clarification', receipt[:advisory_id]]) do |state, _token|
            context = state[:contexts].find { |row| row[:key] == receipt[:context_key] }
            next { recorded: false } unless context

            partner = Legion::Gaia::Mind::Partnership.new(store: @store, state: state, context: context)
            partner.record_exposure!(item: adjustment)
          end
        end

        def finish_work(claim:, response:, now: Time.now.to_i, **, &)
          initiative_claims.finish_work(claim: claim, response: response, now: now, &)
        end

        private

        def initiative_claims
          @initiative_claims ||= Legion::Extensions::Agentic::Executive::GoalManagement::InitiativeClaims.new(
            store: @store, partnership: method(:work_partnership)
          )
        end

        def work_partnership(store:, state:, context:, **)
          Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context,
                                              references: method(:references_for))
        end

        def discard_turns(identity)
          owner = @store.owner_key(identity: identity)
          @turns.delete_if { |key, _| key.first == owner }
        end

        def valid_event_key?(key)
          key.nil? || (key.is_a?(String) && key.ascii_only? && key.match?(/\A[0-9a-f]{64}\z/))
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

          parsed = typed.merge(insights.slice(:topic, :concepts, :cues, :relevant_ids))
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
