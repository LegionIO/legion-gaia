# frozen_string_literal: true

require 'legion/json'
require 'legion/gaia/correction'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # These transitions run under the owner's mutex; the owner acknowledges the journal write.
      module Receipts
        include Legion::Logging::Helper

        private

        def prepare_receipt(advisory_id:, identity:, applied:, policy:, **)
          state = @states[identity.to_s]
          id = advisory_id.to_s
          reason = receipt_rejection(identity: identity, state: state, advisory_id: id, applied: applied)
          return { recorded: false, reason: reason } if reason

          proposal = state[:proposals][id]
          ids = Legion::Gaia::ResponseAttribution::ID_FIELDS.to_h do |field|
            [field, Array(applied[field]).map(&:to_s).reject(&:empty?).uniq]
          end
          unless visible_selection?(proposal: proposal, applied: applied, ids: ids)
            return { recorded: false, reason: :unselected_ids }
          end

          reason = applied_rejection(proposal: proposal, applied: applied, ids: ids)
          return { recorded: false, reason: reason } if reason

          receipt = delivered_receipt(proposal: proposal, applied: applied, ids: ids)
          unless exposure_accepted?(state: state, receipt: receipt, applied: applied)
            return { recorded: false, reason: :stale_prompt }
          end

          state[:receipts][id] = copy(value: receipt)
          state[:proposals].delete(id)
          compact_receipts(identity: identity, state: state, policy: policy)
          changed!(state: state)
          { recorded: true, advisory_id: id, receipt: receipt }
        end

        # Never turn an interrupted claim back into a creditable response.
        # Retain corrections separately from the ordinary response window.
        def compact_receipts(identity:, state:, policy:, **)
          records = state[:receipts]
          return if records.size <= policy[:max_recent_receipts]

          corrections = records.select { |_, row| row.dig(:feedback_evidence, :source).to_s == 'explicit' }
          count = [policy[:max_corrections], corrections.size].min
          keep = records.keys.last(policy[:max_recent_receipts]) | corrections.keys.last(count)
          return if keep.size == records.size

          state[:compacted] = true
          live = keep.to_set
          records.delete_if do |id, row|
            next false if live.include?(id) || row[:status] == 'claimed'

            retire_receipt!(identity: identity, state: state, receipt: row)
            true
          end
          # A smaller window can retire a correction previously indexed under a larger one.
          @correction_receipts[identity.to_s]&.select! { |row| records.key?(row[:advisory_id]) }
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

        def prepare_claim(identity:, observation:)
          feedback_id = identifier(value: observation[:feedback_id])
          state = @states[identity.to_s]
          reason = feedback_rejection(identity: identity, observation: observation,
                                      feedback_id: feedback_id, state: state)
          return { claimed: false, reason: reason } if reason

          match = feedback_match(identity: identity, state: state, observation: observation)
          return { claimed: false, reason: match[:reason] } if match[:reason]

          receipt = match[:receipt]
          if receipt.fetch(:context_key, 'global') != observation.fetch(:context_key, 'global')
            return { claimed: false, reason: :context_mismatch }
          end
          if observation[:reaction] && !applied_priority?(receipt: receipt, reaction: observation[:reaction])
            return { claimed: false, reason: :unapplied_priority }
          end

          screened = Legion::Gaia::Correction.screened(payload: observation)
          if observation[:corrected_constraint] && !screened[:corrected_constraint] &&
             observation[:explicit_feedback].to_s != 'negative'
            return { claimed: false, reason: :invalid_constraint }
          end

          receipt[:status] = 'claimed'
          receipt[:feedback_id] = feedback_id
          receipt[:feedback_evidence] = feedback_evidence(receipt: receipt, observation: screened)
          receipt[:effects] = yield(receipt, state[:revision] + 1) if block_given?
          changed!(state: state)
          { claimed: true, receipt: copy(value: receipt), feedback_id: feedback_id }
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
