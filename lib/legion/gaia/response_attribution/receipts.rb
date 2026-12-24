# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/gaia/correction'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # Only detached tables and rows are edited before publication.
      module Receipts
        include Legion::Logging::Helper

        # Reuse only the profile on an exact retry of a delivered exchange.
        # The proof binds its current bytes and owner. It is never registered
        # as a fresh proposal and cannot be acknowledged as a second answer.
        def delivered_profile(identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope:, prompt:, **)
          scope = { identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope: }
          return unless prompt && scope.values.all? { |value| Legion::Gaia::Mind::Store.valid_id?(value: value) }

          with_pending_delivery(**scope) do |receipt|
            next if receipt[:teams_confirmation]
            next unless Legion::Gaia::ResponseAttribution::DELIVERED_OUTCOMES.include?(receipt[:delivery_status])
            next unless receipt.slice(*scope.keys) == scope && receipt[:response_id]

            applied = Array(receipt.dig(:selected, :adjustments)).any? do |item|
              item[:field].to_s == 'system_prompt' && item[:lifetime].to_s == 'profile' &&
                receipt[:adjustment_ids].include?(item[:adjustment_id])
            end
            next unless applied

            fields = ['delivered_profile', Legion::Gaia.agent_id, scope, receipt[:advisory_id], prompt]
            Digest::SHA256.hexdigest(Legion::JSON.dump(fields))
          end
        end

        private

        # A concurrent change to another turn must not replay the renderer.
        # Reapply the receipt only while its original proposal is still live.
        def recheck_delivery(request:, original:, current:, next_state:)
          delivery = prepare_receipt(**request, state: current)
          return delivery unless delivery[:recorded]

          id = request[:advisory_id]
          unless current[:proposals][id].equal?(original[:proposals][id])
            return { recorded: false, reason: :unknown_advisory }
          end

          delivery[:state][:receipts][id] = next_state[:receipts].fetch(id)
          delivery
        end

        def prepare_receipt(advisory_id:, identity:, state:, applied:, policy:, **)
          id = advisory_id.to_s
          reason = receipt_rejection(identity: identity, state: state, advisory_id: id, applied: applied)
          return { recorded: false, reason: reason } if reason

          proposal = state[:proposals][id]
          ids = Legion::Gaia::ResponseAttribution::ID_FIELDS.to_h do |field|
            [field, Array(applied[field]).map(&:to_s).reject(&:empty?).uniq]
          end
          return { recorded: false, reason: :unselected_ids } unless visible_selection?(proposal:, applied:, ids:)

          reason = applied_rejection(proposal: proposal, applied: applied, ids: ids)
          return { recorded: false, reason: reason } if reason

          receipt = delivered_receipt(proposal: proposal, applied: applied, ids: ids)
          state = state.merge(receipts: state[:receipts].dup, proposals: state[:proposals].except(id))
          return { recorded: false, reason: :stale_prompt } unless exposure_accepted?(state:, receipt:, applied:)

          state[:receipts][id] = copy(value: receipt).freeze
          compact_receipts(identity: identity, state: state, policy: policy)
          { recorded: true, state: state }
        end

        # Never turn an interrupted claim back into a creditable response.
        # Retain corrections separately from the ordinary response window.
        def compact_receipts(identity:, state:, policy:, **)
          records = state[:receipts]
          return if records.size <= policy[:max_recent_receipts]

          keep = retained_receipt_ids(records: records, policy: policy)
          return if keep.size == records.size

          state[:compacted] = true
          state[:tombstones] = state[:tombstones].dup
          live = keep.to_set
          records.delete_if do |id, row|
            next false if live.include?(id) || row[:status] == 'claimed' || state[:planning].key?(id)
            next false if state[:exposures][id] && state[:exposures][id] != :queued

            retire_receipt!(identity: identity, state: state, receipt: row)
            true
          end
          # A smaller window can retire a correction previously indexed under a larger one.
          state[:corrections] = state[:corrections].select { |id| records.key?(id) }
          state[:exposures] = state[:exposures].select { |id, _| records.key?(id) }
        end

        def retained_receipt_ids(records:, policy:)
          corrections = correction_ids(receipts: records, limit: policy[:max_corrections])
          records.keys.last(policy[:max_recent_receipts]) | corrections
        end

        def receipt_rejection(identity:, state:, advisory_id:, applied:)
          return :unknown_advisory unless state
          return :identity_erased if state[:erased]
          return :duplicate_receipt if recorded_advisory?(identity: identity, state: state, advisory_id: advisory_id)

          proposal = state[:proposals][advisory_id]
          return :unknown_advisory unless proposal
          return :correlation_mismatch unless matching_scope?(proposal: proposal, applied: applied)
          return :duplicate_receipt if delivered_turn?(identity: identity, state: state, proposal: proposal)

          nil
        end

        def applied_rejection(proposal:, applied:, ids:)
          return :correlation_mismatch unless delivery_bound?(proposal: proposal, applied: applied)
          return :missing_applied_ids if ids.values.all?(&:empty?)
          return :unselected_ids unless ids.all? do |field, values|
            (values - Array(proposal[:selected][field]).map(&:to_s)).empty?
          end

          return :not_delivered if applied[:error] || applied.values_at(:success, :delivered).include?(false)

          outcomes = applied.values_at(:delivery_status, :outcome).compact.map(&:to_s)
          if outcomes.empty? || (outcomes - Legion::Gaia::ResponseAttribution::DELIVERED_OUTCOMES).any?
            return :not_delivered
          end

          nil
        end

        # Dispatch checks the proposal before a reply exists. Only the final
        # receipt can bind its wire ID and all three matching turn references.
        def delivery_bound?(proposal:, applied:)
          return true unless proposal[:dialogue_scope] && proposal[:selection]

          issuer = proposal[:selection][:agent_id]
          return false unless issuer && issuer == Legion::Gaia.agent_id

          %i[conversation_id exchange_id context_key response_id].all? do |field|
            Legion::Gaia::Mind::Store.valid_id?(value: applied[field])
          end
        end

        def delivered_receipt(proposal:, applied:, ids:)
          receipt = proposal.except(:selection).merge(ids).merge(
            status: 'pending', delivery_status: (applied[:delivery_status] || applied[:outcome]).to_s,
            response_id: identifier(value: applied[:response_id])
          )
          receipt[:selected] = applied_provenance(selected: proposal[:selected], ids: ids)
          receipt[:domains] = receipt[:selected][:sources].filter_map { |source| source[:domain]&.to_s }.uniq
          receipt[:domain] = receipt[:domains].first if receipt[:domains].one?
          receipt
        end

        # Keep only the adjustments and sources eligible for a later reaction.
        def applied_provenance(selected:, ids:)
          adjustments = Array(selected[:adjustments]).select do |entry|
            ids[:adjustment_ids].include?(entry[:adjustment_id].to_s)
          end
          rendered = adjustments.any? { |entry| entry[:field].to_s == 'system_prompt' }
          sources = Array(selected[:sources]).select do |source|
            case source[:type].to_s
            when 'synapse' then ids[:behavioral_synapse_ids].include?(source[:source_id].to_s)
            when 'trace' then ids[:trace_ids].include?(source[:source_id].to_s)
            when 'preference' then rendered
            end
          end
          { adjustments: adjustments, sources: sources }
        end

        def with_pending_delivery(identity:, context_key:, dialogue_scope:, conversation_id: nil, **links)
          references = links.slice(:response_id, :advisory_id, :in_reply_to, :exchange_id).compact
          return unless context_key && dialogue_scope && references.any?
          return unless references.values.all? { |id| id.is_a?(String) && !id.strip.empty? }
          return if Legion::Gaia::BondRegistry.blocked?(identity: identity)

          state = @journal.get.durable_owner(identity: identity.to_s)
          return unless state

          observation = references.merge(context_key: context_key, conversation_id: conversation_id,
                                         dialogue_scope: dialogue_scope)
          receipt = feedback_match(identity: identity, state: state, observation: observation)[:receipt]
          yield copy(value: receipt) if receipt
        end

        def applied_priority?(receipt:, reaction:)
          Array(receipt.dig(:selected, :adjustments)).any? do |item|
            item[:field].to_s == 'partner_priority' && !item[:temporary] &&
              item[:task] == reaction[:domain] && item[:focus] == reaction[:focus] &&
              receipt[:adjustment_ids].include?(item[:adjustment_id])
          end
        end

        def feedback_match(identity:, state:, observation:)
          correlation = observation.slice(:advisory_id, :in_reply_to, :exchange_id, :conversation_id, :response_id)
                                   .transform_values { |value| identifier(value: value) }.compact
          return { reason: :missing_correlation } if correlation.empty?

          correlation[:context_key] = observation[:context_key] if observation[:context_key]
          # Completed tombstones still count toward ambiguity. Delayed feedback cannot jump receipts.
          matching = state[:receipts].values.select { |row| correlated?(receipt: row, correlation: correlation) }
          retired = retired_match(identity: identity, state: state, correlation: correlation)
          return { reason: retired&.dig(:feedback_id) ? :completed : :unmatched } if matching.empty?
          return { reason: :ambiguous } if retired || !matching.one?

          receipt = matching.first
          if receipt[:teams_confirmation]
            replies = correlation.values_at(:in_reply_to, :response_id).compact
            return { reason: :unmatched } unless replies.uniq == [receipt[:response_id]]
          end
          return { reason: :uncertain } if receipt[:status] == 'claimed'
          return { reason: :completed } unless receipt[:status] == 'pending'
          return { reason: :stale_dialogue } if receipt[:dialogue_scope] != observation[:dialogue_scope]

          { receipt: receipt }
        end

        def feedback_evidence(receipt:, observation:)
          constraint = observation[:corrected_constraint]
          explicit_negative = observation[:explicit_feedback].to_s == 'negative'
          domain = Legion::Gaia::Correction.label(value: observation[:domain] || receipt[:domain])
          sources = Array(receipt.dig(:selected, :sources))
          sources = sources.select { |source| source[:domain].to_s == domain.to_s } if domain
          sources = [] unless domain || sources.one?
          {
            feedback_id: receipt[:feedback_id],
            advisory_id: receipt[:advisory_id], exchange_id: receipt[:exchange_id], response_id: receipt[:response_id],
            context_key: receipt.fetch(:context_key, 'global'),
            conversation_id: receipt[:conversation_id], domain: domain,
            corrected_constraint: copy(value: constraint),
            correction_type: explicit_negative ? 'explicit_negative_feedback' : 'explicit_correction',
            source: explicit_negative || constraint ? 'explicit' : 'unassigned',
            applied_synapse_ids: sources.filter_map { |row| row[:source_id] if row[:type].to_s == 'synapse' },
            applied_trace_ids: sources.filter_map { |row| row[:source_id] if row[:type].to_s == 'trace' },
            applied_adjustment_ids: Array(receipt[:adjustment_ids]),
            blocked_domains: explicit_negative ? Array(receipt[:domains]) & [domain] : []
          }
        end

        def correlated?(receipt:, correlation:)
          correlation.all? do |key, value|
            if key == :in_reply_to
              [receipt[:advisory_id], receipt[:exchange_id], receipt[:response_id]].include?(value)
            else
              receipt[key] == value
            end
          end
        end

        def matching_scope?(proposal:, applied:)
          return false if applied[:agent_id] && applied[:agent_id].to_s != Legion::Gaia.agent_id
          return false if proposal[:dialogue_scope] && applied[:dialogue_scope] != proposal[:dialogue_scope]

          %i[advisory_id identity conversation_id exchange_id context_key].all? do |key|
            !applied.key?(key) || proposal[key] == identifier(value: applied[key])
          end
        end

        def identifier(value:)
          value.to_s unless value.nil? || value.to_s.empty?
        end
      end
    end
  end
end
