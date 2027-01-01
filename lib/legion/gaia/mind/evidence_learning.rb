# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module EvidenceLearning
        include Legion::Logging::Helper

        private

        # Executive consumes its existing decision fields. Full original
        # evidence stays in Memory and the ordinary owner report.
        def executive_knowledge(**)
          knowledge.transform_values { |rows| rows.map { |row| row.except(:evidence) } }
        end

        def feedback_knowledge(current:, id:, outcome:, token:, replacement:, evidence_ref:, **)
          if !evidence_ref.nil? && evidence_ref != token
            raise ArgumentError, 'feedback evidence does not match admitted event'
          end

          Legion::Extensions::Agentic::Memory::PartnerKnowledge.feedback(
            state: current, scope: @scope, id:, outcome:, evidence_id: token, replacement:,
            held_ids: held_knowledge_ids, schema: (2 if evidence_ref),
            basis: (evidence_ref ? [['human_feedback', evidence_ref, evidence_ref]] : nil),
            occurred_at: nil, speaker: (evidence_ref ? @state[:owner] : nil)
          )
        end

        def observe_claims!(claims:, turn:, conversation:, token:, evidence_ref: nil, occurred_at: nil, speaker: nil,
                            **)
          if !evidence_ref.nil? && evidence_ref != token
            raise ArgumentError, 'input evidence does not match admitted event'
          end

          changed = claims.any? { |item| %w[correct reject resolved].include?(item[:action]) }
          # The original proposal count includes other goals, holds and
          # out-of-scope records that Memory will never see.
          single = Array(turn[:concepts]).size == 1
          turn[:concepts] = claims
          @context[:knowledge] = Legion::Extensions::Agentic::Memory::PartnerKnowledge.observe(
            state: @context[:knowledge], scope: @scope, conversation:, turn:, evidence_id: token,
            held_ids: held_knowledge_ids, schema: (2 if evidence_ref),
            basis: (evidence_ref ? [['human_direct', evidence_ref, evidence_ref]] : nil),
            occurred_at: occurred_at, speaker: speaker
          ) do |unchanged_work_id:, **|
            changed = false if single && claims.first[:ref] == unchanged_work_id
          end
          changed
        end
      end
    end
  end
end
