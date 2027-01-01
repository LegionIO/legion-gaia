# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/agentic/attention/helpers/references'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/social/helpers/settings_validation'
require 'legion/extensions/agentic/social/settings'
require 'legion/gaia/mind/inquiry_record'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Learn whether one tentative observation holds. A question is an
      # experiment, never corroboration or permission to start a pursuit.
      module LearningGoal
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        # A delivered question has its own lifetime. Until the person answers,
        # only the line linked to this delivery can outlive its narration.
        def self.pending_inquiry(context:, **)
          question = context[:question]
          delivery = context[:question_receipt]
          journal = context[:dream_narrations]
          return unless question && journal.is_a?(Hash) && delivery.is_a?(Hash) && delivery[:inquiry_digest]

          item = journal[:inquiry]
          return unless item.is_a?(Hash) && item[:fact_id] == question[:fact_id] && item[:body].is_a?(Hash)

          line = item[:body][:question]
          item if line.is_a?(String) && delivery[:inquiry_digest] == Digest::SHA256.hexdigest(line)
        end

        def dream_hypothesis(row:, **)
          return if row[:forget_pending] || row[:paused]

          label = row[:source] == 'explicit' ? "stated #{row[:kind]}, scope unconfirmed" : "unconfirmed #{row[:kind]}"
          "#{row[:topic]} (#{label}) #{row[:value]}"
        end

        # The source token stays with the host. Language receives the same
        # tentative observation that was already admitted to the dream.
        def dream_inquiry(report:, wonder: nil, **)
          reason = inquiry_block
          if reason
            log.debug { "[gaia] action=select_inquiry status=skipped reason=#{reason}" }
            return
          end

          # Memory returns newest first. Keep that order for tied confidence
          # and never lend the winning question to another interpretation.
          eligible = report[:hypotheses].select do |item|
            inquiry_candidate?(row: item, report: report) && !asked_about?(row: item)
          end
          row = eligible.max_by { |item| item[:confidence] }
          log.debug do
            "[gaia] action=select_inquiry hypotheses=#{report[:hypotheses].size} eligible=#{eligible.size} " \
              "source=#{row&.fetch(:source) || 'none'} kind=#{row&.fetch(:kind) || 'none'}"
          end
          return selected_hypothesis_inquiry(row: row) if row

          selected_wonder_inquiry(wonder: wonder)
        end

        def learning_goal(report:, **)
          return unless stored_inquiry?

          row = inquiry_subject(report: report)
          return unless row

          inquiry = current_inquiry(row: row)
          return unless inquiry

          if @context.dig(:question, :fact_id) == row[:id]
            status = :asked
            action = :await_reply
          elsif @context.dig(:clarification_interest, :fact_id) == row[:id]
            return unless @context.dig(:clarification_interest, :interested)

            status = :awaiting_evidence
            action = :check_independent_observation
          else
            return if asked_about?(row: row) || @context[:question]

            status = :prepared
            action = :ask_on_relevant_turn
          end
          inquiry.merge(concept_id: row[:id], evidence_count: row[:evidence_ids].size,
                        method: :clarification, status: status, next_action: action)
        end

        # Recheck the current Memory review and the exact category receipt.
        # A mechanical fallback or a truncated hypothesis cannot earn a goal.
        def reviewed_inquiry(target:, receipt:, proposal:, **)
          return unless receipt[:source] == 'llm'

          snapshot = report
          current = dream_inquiry(report: snapshot)
          return unless target && current && target == current[:target]

          row = snapshot[:hypotheses].find { |item| item[:id] == current[:fact_id] }
          return unless row && valid_inquiry?(inquiry: proposal, row: row)

          cue = current[:cue]
          return unless cue && receipt.dig(:fingerprints, :hypotheses) == @store.digest(parts: [cue])

          { body: proposal, review: receipt[:revision], fact_id: current[:fact_id],
            digest: @store.digest(parts: [target, receipt[:revision], proposal]) }
        end

        private

        def selected_hypothesis_inquiry(row:)
          target = inquiry_revision(row: row) unless current_inquiry(row: row)
          cue = dream_hypothesis(row: row)
          selected = { fact_id: row[:id], cue: cue, target: target }
          if target
            origins = Array(row[:evidence]).filter_map do |item|
              Array(item[:basis]) if item.is_a?(Hash) && Array(row[:evidence_ids]).include?(item[:id])
            end.flatten(1).uniq
            selected[:conversation] = native_conversation(cue: cue, revision: target, origins: origins,
                                                          trace_ids: [])
          end
          selected.compact
        end

        def selected_wonder_inquiry(wonder:)
          return unless wonder.is_a?(Hash) && wonder[:status] == :current

          selected = native_conversation(cue: wonder[:question], revision: wonder[:revision],
                                         origins: [['wonder', wonder.dig(:source, :wonder_id), wonder[:revision]]],
                                         trace_ids: wonder[:trace_ids])
          return unless selected

          { cue: wonder[:question], source: wonder[:source], revision: wonder[:revision], conversation: selected }
        end

        def native_conversation(cue:, revision:, origins:, trace_ids:)
          config = Legion::Settings[:gaia][:learning][:conversation]
          return unless config.is_a?(Hash) && config.keys == [:participants]

          participants = config[:participants]
          return unless participants.is_a?(Array) && participants.size >= 2
          return unless Legion::Gaia::Mind::InquiryRecord.origins?(origins: origins)

          { seed: cue, seed_revision: @store.digest(parts: [cue, revision]), seed_origins: origins,
            source_trace_ids: trace_ids, participants: participants }
        end

        def inquiry_block
          return :disabled unless questions_enabled?
          return :confirmation_required if withdrawal_pending?
          return :awaiting_reply if @context[:question]
          return :pending_work if @context[:pending] || @context[:work_due] || @context[:pending_release_check]

          policy = Legion::Settings[:extensions][:agentic][:language][:narrator]
          limits = policy.values_at(:max_journal_size, :dream_history_limit, :dream_inquiry_bytes)
          :disabled unless limits.all?(&:positive?)
        end

        def stored_inquiry?
          journal = @context[:dream_narrations]
          journal.is_a?(Hash) && journal[:inquiry].is_a?(Hash)
        end

        def inquiry_subject(report:, **)
          return unless questions_enabled? && !withdrawal_pending?

          id = @context.dig(:dream_narrations, :inquiry, :fact_id)
          row = report[:hypotheses].find { |item| item[:id] == id }
          row if row && inquiry_candidate?(row: row, report: report)
        end

        def inquiry_candidate?(row:, report:, **)
          return false unless %w[need opportunity preference].include?(row[:kind]) && !held?(row[:id])
          return false unless row[:reason] == 'needs_confirmation' && row[:evidence_ids].any?
          return false if report[:pursuits].any? do |goal|
            goal[:need_id] == row[:id] && %w[active ready].include?(goal[:status])
          end

          return open_statement?(row: row) if row[:source] == 'explicit'

          policy = Legion::Settings[:extensions][:agentic][:memory][:partner_knowledge]
          row[:source] == 'inferred' && row[:confidence] >= policy[:support_threshold]
        end

        # Memory has already excluded direct claims meeting its threshold.
        # The separate support threshold counts independent inferences only.
        # Social still requires a relevant turn and checks all cooldowns then.
        def open_statement?(row:, **)
          policy = Legion::Settings[:extensions][:agentic][:social][:initiative]
          Legion::Extensions::Agentic::Social::Helpers::SettingsValidation.initiative!(policy: policy)
          row[:evidence_ids].size >= policy[:min_evidence] &&
            row[:confidence] >= policy[:min_confidence] && row[:confidence] < policy[:settled_confidence]
        end

        def asked_about?(row:, **)
          @context.fetch(:clarifications, []).any? { |item| item[:id] == row[:id] && item[:event] == 'asked' }
        end

        def inquiry_revision(row:, **)
          source = row.values_at(:id, :kind, :scope, :topic, :value, :evidence_ids)
          source << row[:source] if row[:source] == 'explicit'
          @store.digest(parts: [@scope, @state[:history_epoch], *source])
        end

        def current_inquiry(row:, **)
          journal = @context[:dream_narrations]
          return unless journal.is_a?(Hash)

          item = journal[:inquiry]
          return unless item.is_a?(Hash) && item[:fact_id] == row[:id]
          return unless valid_inquiry?(inquiry: item[:body], row: row)

          settings = Legion::Settings[:extensions][:agentic][:language][:narrator]
          limit = settings.values_at(:dream_history_limit, :max_journal_size).min
          reviews = @context.fetch(:dream_reviews, [])
          return if limit.zero?

          retained = reviews.last(limit).any? do |review|
            review[:revision] == item[:review] && review[:source] == 'llm'
          end
          # An affirmative reply consumes the delivery receipt, but the
          # underlying hypothesis still needs independent evidence.
          interest = @context[:clarification_interest]
          awaiting = interest && interest[:interested] && interest[:fact_id] == row[:id]
          return unless retained || awaiting || Legion::Gaia::Mind::LearningGoal.pending_inquiry(context: @context)
          return unless journal[:digest] == @store.digest(parts: [reviews, journal[:texts]])

          key = inquiry_revision(row: row)
          item[:body] if item[:digest] == @store.digest(parts: [key, item[:review], item[:body]])
        end

        # The visible question must identify the same topic, including
        # on a later read. Neither prior prose nor another fact can supply it.
        def valid_inquiry?(inquiry:, row:, **)
          return false unless Legion::Extensions::Agentic::Language::Helpers::Dream.valid_inquiry?(inquiry: inquiry)

          references = Legion::Extensions::Agentic::Attention::Helpers::References
          subject = references.reference_cues(content: row[:topic])
          question = references.reference_cues(content: inquiry[:question])
          return false unless subject.intersect?(question)
          return true if (subject - question).empty?

          details = references.reference_cues(content: row[:value])
          (details - subject).intersect?(question)
        end

        def question_content(candidate:, **)
          reviewed = inquiry_question(row: candidate) unless candidate[:supported]
          log.debug { "[gaia] action=select_clarification source=#{reviewed ? 'dream' : 'default'}" }
          reviewed || { text: question_text(candidate: candidate) }
        end

        def inquiry_reply(question:, reply:, **)
          return unless question[:decision] == 'hypothesis'

          line = inquiry_question(row: find_concept(question[:fact_id]))
          return unless line && question[:reply] == @store.digest(parts: [@scope, reply, line[:inquiry_digest]])

          { question: line[:text] }
        end

        def inquiry_question(row:, **)
          return unless row && stored_inquiry?

          subject = inquiry_subject(report: report)
          return unless subject && inquiry_revision(row: subject) == inquiry_revision(row: row)

          inquiry = current_inquiry(row: subject)
          return unless inquiry

          text = inquiry.fetch(:question)
          { text: text, inquiry_digest: Digest::SHA256.hexdigest(text) }
        end
      end
    end
  end
end
