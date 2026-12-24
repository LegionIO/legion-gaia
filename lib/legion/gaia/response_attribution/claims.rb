# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/correction'
require 'legion/gaia/settings'
require 'legion/gaia/bond_registry'

module Legion
  module Gaia
    module ResponseAttribution
      module Claims
        include Legion::Logging::Helper

        # Reserve the receipt and feedback ID together. An unfinished plan is
        # never part of a snapshot, even if another delivery flushes this owner.
        def claim_feedback(identity:, observation:, store: nil, **)
          return { claimed: false, reason: :invalid_feedback } unless observation.is_a?(Hash) && !identity.to_s.empty?

          owner = identity.to_s
          return { claimed: false, reason: :identity_blocked } if Legion::Gaia::BondRegistry.blocked?(identity: owner)

          policy = Legion::Settings[:gaia][:learning][:attribution]
          Legion::Gaia::Settings.validate_attribution!(policy: policy)
          claim = reserve_claim(identity: owner, observation: observation)
          unless claim[:claimed]
            log.debug("Feedback not claimed reason=#{claim[:reason]}", reason: claim[:reason])
            return claim
          end

          receipt = feedback_receipt(claim: claim, observation: observation)
          return { claimed: false, reason: :invalid_constraint } unless receipt

          receipt[:effects] = yield(copy(value: receipt), claim[:sequence]) if block_given?
          # An unassigned comment must leave the receipt available for a
          # later, specific judgment. Preserve non-comment ledger operations.
          if receipt.dig(:effects, :remaining) == [] &&
             (observation[:content] || artifact_ids(receipt:, context_key: receipt[:context_key]).any?)
            return { claimed: false, reason: :no_applicable_feedback }
          end

          if missing_reply_comparison?(receipt: claim[:receipt], observation:)
            return { claimed: false, reason: :missing_reply_comparison }
          end

          change = commit_claim(identity: owner, claim: claim, receipt: receipt, observation: observation,
                                limit: policy[:max_corrections])
          return { claimed: false, reason: :unmatched } unless change

          with_log_context(:claim_feedback) do
            persist_claim(receipt: receipt, change: change, sequence: claim[:sequence], store: store)
          end
        ensure
          release_claim(identity: owner, claim: claim) if claim&.dig(:claimed) && !change
        end

        private

        # An old wire ID can correlate a comment without establishing its
        # independence. Keep the receipt open and preserve explicit corrections.
        def missing_reply_comparison?(receipt:, observation:)
          return false unless observation[:host_reply] && observation[:in_reply_to] && observation[:assistant_echo].nil?
          return false if receipt.key?(:assistant_spans) || observation[:corrected_constraint]
          return false if observation[:explicit_feedback] == :correction && Array(observation[:target_domains]).any?

          artifact_ids(receipt:, context_key: receipt[:context_key]).empty?
        end

        def feedback_receipt(claim:, observation:)
          receipt = copy(value: claim[:receipt].except(:assistant_spans))
          receipt.merge!(status: 'claimed', feedback_id: claim[:feedback_id])
          log.debug do
            "[gaia] action=claim_feedback advisory_id=#{receipt[:advisory_id]} feedback_id=#{claim[:feedback_id]} " \
              "conversation_id=#{receipt[:conversation_id]} response_id=#{receipt[:response_id]} " \
              "exchange_id=#{receipt[:exchange_id]} observed_exchange_id=#{observation[:observed_exchange_id]}"
          end
          screened = Legion::Gaia::Correction.screened(payload: observation)
          if observation[:corrected_constraint] && !screened[:corrected_constraint] &&
             observation[:explicit_feedback].to_s != 'negative'
            return
          end

          # A general objection to a reply containing both work and a
          # personal adjustment cannot identify which one was wrong.
          # Leave unrelated parts of the delivery available for later use.
          target = receipt
          if mixed_delivery?(receipt:) && !(screened[:corrected_constraint] && screened[:domain])
            target = receipt.except(:selected, :domain, :domains)
            screened = screened.except(:explicit_feedback, :domain)
          end
          receipt[:feedback_evidence] = feedback_evidence(receipt: target, observation: screened)
          receipt
        end

        def mixed_delivery?(receipt:, **)
          return false if Array(receipt.dig(:selected, :sources)).empty?

          artifact_ids(receipt:, context_key: receipt[:context_key]).any?
        end

        def persist_claim(receipt:, change:, sequence:, store:)
          links = receipt.slice(:advisory_id, :conversation_id, :exchange_id, :response_id, :feedback_id)
          links[:observed_exchange_id] = receipt.dig(:effects, :exchange)
          unless persist(store: store, identity: receipt.fetch(:identity), change: change)
            log.warn("Feedback awaiting durable claim feedback_id=#{receipt[:feedback_id]}",
                     sequence: sequence, **links)
            return { claimed: false, reason: :persistence_unavailable, uncertain: true }
          end

          log.info("[gaia] action=claim_feedback status=claimed sequence=#{sequence} " \
                   "conversation_id=#{receipt[:conversation_id]} exchange_id=#{receipt[:exchange_id]} " \
                   "response_id=#{receipt[:response_id]} observed_exchange_id=#{links[:observed_exchange_id]} " \
                   "feedback_id=#{receipt[:feedback_id]}", sequence: sequence, **links)
          { claimed: true, receipt: receipt, feedback_id: receipt[:feedback_id] }
        end

        def reserve_claim(identity:, observation:)
          generation = @journal.get.generation
          claim = nil
          @journal.update do |current|
            if current.loading || !current.generation.equal?(generation)
              return { claimed: false, reason: :hydration_failed }
            end

            state = current.owners[identity]
            claim = prepare_claim(identity: identity, observation: observation, state: state)
            return claim unless claim[:claimed]

            plans = state[:planning].merge(claim.dig(:receipt, :advisory_id) => claim.freeze)
            current.publish(identity: identity, state: state.merge(planning: plans))
          end
          claim
        end

        def feedback_rejection(identity:, observation:, feedback_id:, state:)
          return :missing_feedback_id unless feedback_id
          return :identity_mismatch if observation[:identity] && observation[:identity].to_s != identity.to_s
          return :unmatched unless state && !state[:erased]
          return :duplicate_feedback if state[:receipts].values.any? { |receipt| receipt[:feedback_id] == feedback_id }
          if retired_match(identity: identity, state: state, correlation: { feedback_id: feedback_id })
            return :duplicate_feedback
          end

          references = observation.values_at(:advisory_id, :in_reply_to, :exchange_id, :response_id)
          return :missing_correlation if state[:compacted] && references.none? { |ref| identifier(value: ref) }

          nil
        end

        def prepare_claim(identity:, observation:, state:)
          feedback_id = identifier(value: observation[:feedback_id])
          reason = feedback_rejection(identity: identity, observation: observation,
                                      feedback_id: feedback_id, state: state)
          return { claimed: false, reason: reason } if reason

          match = feedback_match(identity: identity, state: state, observation: observation)
          return { claimed: false, reason: match[:reason] } if match[:reason]

          receipt = match[:receipt]
          if receipt.fetch(:context_key, 'global') != observation.fetch(:context_key, 'global')
            return { claimed: false, reason: :context_mismatch }
          end

          # A copied sentence cannot supply a correction or grade.
          comment = observation[:content]
          if comment && !observation[:corrected_constraint] && !independent_comment?(receipt:, comment:)
            return { claimed: false, reason: :unconfirmed_comment }
          end
          if observation[:reaction] && !applied_priority?(receipt: receipt, reaction: observation[:reaction])
            return { claimed: false, reason: :unapplied_priority }
          end

          plans = state[:planning]
          if plans.each_value.any? { |claim| claim[:feedback_id] == feedback_id }
            return { claimed: false, reason: :duplicate_feedback }
          end
          return { claimed: false, reason: :uncertain } if plans.key?(receipt[:advisory_id])

          # Concurrent preparations can finish out of order. Each destination
          # uses this increasing sequence to recognize an older replay.
          sequence = [state[:revision], plans.values.last&.dig(:sequence).to_i].max + 1
          { claimed: true, feedback_id: feedback_id.dup, receipt: receipt, sequence: sequence }
        end

        def commit_claim(identity:, claim:, receipt:, observation:, limit:)
          id = receipt.fetch(:advisory_id)
          row = copy(value: receipt).freeze
          @journal.update do |current|
            return nil if current.loading || Legion::Gaia::BondRegistry.blocked?(identity: identity)

            state = current.owners[identity]
            return nil unless state&.dig(:planning, id).equal?(claim)

            match = feedback_match(identity: identity, state: state, observation: observation)
            return nil unless match[:receipt].equal?(claim[:receipt])

            index = state[:corrections]
            if row.dig(:feedback_evidence, :source) == 'explicit'
              index += [id]
              index = index.last(limit) if index.size > limit
            end
            updated = state.merge(receipts: state[:receipts].merge(id => row), corrections: index,
                                  planning: state[:planning].except(id))
            current.publish(identity: identity, state: updated, changed: true, sequence: claim[:sequence])
          end
        end

        def release_claim(identity:, claim:)
          id = claim.dig(:receipt, :advisory_id)
          @journal.update do |current|
            state = current.owners[identity]
            return nil unless state&.dig(:planning, id).equal?(claim)

            current.publish(identity: identity, state: state.merge(planning: state[:planning].except(id)))
          end
        end
      end
    end
  end
end
