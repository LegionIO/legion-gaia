# frozen_string_literal: true

require 'legion/extensions/agentic/learning/turn_jobs'
require 'legion/gaia/mind/engagement'
require 'legion/gaia/mind/neutral_successors'
require 'legion/gaia/mind/reasoning'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Learning owns dispatch. Only a local operation retains the reader.
      module TurnLearning
        include Legion::Logging::Helper

        # Verify the bound result again at the write boundary. An interrupted
        # review may retain only the reader's independently grounded assertions.
        class << self
          include Legion::Logging::Helper

          # The host can load Learning without RBAC, but TurnJobs cannot
          # register an operation without the installation's worker principal.
          def queueable?(frame:, immediate:, **)
            !immediate && !Legion::Settings[:gaia][:learning][:wait_for_interpretation] &&
              frame.channel_id.to_s == 'api' && frame.metadata[:event_key] && defined?(Legion::Rbac::Principal) &&
              Legion::Extensions::Agentic::Learning::TurnJobs.hosted?
          end

          # A reviewed question may disambiguate incidental topics. It cannot
          # choose between two competing requests or replace a literal control.
          def resolve_task!(turn:, insights:, project:, **)
            turn[:preferences].reject! { |pref| pref[:scope] == 'project' && project.nil? }
            source = turn.delete(:task_source)
            task = insights&.dig(:reviewed_task) if %i[mention ambiguous].include?(source)
            if task
              turn[:observed_domain] = task
              turn[:domain] = task
            elsif %i[conflict ambiguous].include?(source)
              turn[:domain] = 'general'
              turn[:unresolved_task] = true
              turn[:signals].reject! { |row| row[:kind] == 'question' && row[:domain] == 'general' }
            end
          end

          def valid_result?(result:, key:, **)
            return false unless result.is_a?(Hash)

            fields = %i[policy revision conversation]
            return false unless result.values_at(*fields) == key.values_at(*fields)

            turn = result[:turn]
            case result[:status]
            when :offline
              turn.nil? && failure_reason?(result: result)
            when :partial
              failure_reason?(result: result) && valid_turn?(turn: turn) && assertions_only?(turn: turn)
            when :interpreted
              return false if result[:reason] || !valid_turn?(turn: turn)

              ordinary_additions?(turn: turn) || result[:condition].is_a?(Legion::Gaia::Mind::DeferredCondition)
            else
              false
            end
          end

          private

          def failure_reason?(result:, **)
            Legion::Gaia::Mind::Engagement::OFFLINE.include?(result[:reason].to_s)
          end

          def valid_turn?(turn:, **)
            return false unless turn.is_a?(Hash) && !turn[:clarification]
            return false unless Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS.include?(turn[:domain])

            %i[signals preferences concepts].all? { |field| turn[field].is_a?(Array) }
          end

          def assertions_only?(turn:, **)
            return false unless turn[:preferences].empty? && turn[:signals].empty? && Array(turn[:relevant_ids]).empty?

            turn[:concepts].all? do |row|
              row.is_a?(Hash) && row[:action] == 'assert' && !row[:ref] && row[:kind] != 'goal' && !row[:approach]
            end
          end

          # A reviewed style revocation also needs an exact active target at commit.
          def ordinary_additions?(turn:, **)
            additions = turn[:concepts].all? { |row| row.is_a?(Hash) && %w[assert support].include?(row[:action]) }
            return false unless additions

            operations = %w[set revoke]
            return false unless turn[:preferences].all? do |row|
              row.is_a?(Hash) && operations.include?(row[:operation])
            end

            turn[:signals].all? do |row|
              row.is_a?(Hash) && !row[:veto] && !%w[veto revoked accepted rejected].include?(row[:kind])
            end
          end
        end

        private

        def turn_execution(frame:, view:, **)
          mode = if !view.fetch(:reader).eligible?
                   :ineligible
                 elsif Legion::Gaia::Mind::TurnLearning.queueable?(frame:, immediate: view[:immediate])
                   :learning_job
                 else
                   :inline
                 end
          log.debug(conv_id: view[:conversation_id], exchange_id: view[:exchange_id]) do
            "[gaia] action=interpret_turn conversation_id=#{view[:conversation_id]} " \
              "exchange_id=#{view[:exchange_id]} " \
              "execution=#{mode} current_reply=#{view[:immediate]} " \
              "channel=#{frame.channel_id} reply=#{!frame.metadata[:in_reply_to].nil?}"
          end
          mode
        end

        def interpretation_status(identity:, project:, scope:, input:, view:, **)
          unless input.key?(:interpretation_revision)
            return view[:status] if view && %i[interpreted partial offline ineligible].include?(view[:status])

            return Legion::Settings[:gaia][:learning][:understand_conversations] ? :skipped : :disabled
          end

          unless Legion::Extensions::Agentic::Learning::TurnJobs.available?
            log.warn("[gaia] action=interpret_turn status=unavailable exchange_id=#{scope[:exchange_id]}")
            return :unavailable
          end

          subject = scope.merge(identity: identity, project: project).transform_values { |value| value&.dup&.freeze }
          input = input.merge(original_bond: Legion::Gaia::Mind::NeutralSuccessors.relationship(identity:))
          operation = ->(current: nil) { interpret_contact(subject:, input:, view:, &current) }
          receipt = Legion::Extensions::Agentic::Learning::TurnJobs.submit(
            principal: scheduled_principal, operation: operation,
            conversation_id: subject[:conversation_id], exchange_id: subject[:exchange_id]
          )
          status = receipt.fetch(:status)
          log.info("[gaia] action=submit_turn status=#{status} conversation_id=#{scope[:conversation_id]} " \
                   "exchange_id=#{scope[:exchange_id]} observations=#{input[:observations]}",
                   conv_id: scope[:conversation_id], exchange_id: scope[:exchange_id])
          status
        end

        def interpret_contact(subject:, input:, view:, &current)
          active = mind
          owner = subject.fetch(:identity)
          return { success: false, status: :stale } unless current_interpretation?(active, owner, input, &current)

          result = Legion::Gaia::Mind::Reasoning.interpret(view: view) do |priority|
            current_interpretation?(active, owner, input, priority:, &current)
          end
          return { success: false, status: :stale } if result&.dig(:status) == :stale

          if result&.dig(:status) == :ineligible
            log.info('[gaia] action=apply_interpretation recorded=false reason=ineligible',
                     conv_id: subject[:conversation_id], exchange_id: subject[:exchange_id])
            return { success: false, status: :deferred, reason: :ineligible }
          end
          status = result&.dig(:status)
          return { success: false, status: :failed } unless %i[interpreted partial offline].include?(status)

          if status == :offline
            # A parse failure can end interpretation before a turn exists.
            result = view.slice(:policy, :revision, :conversation).merge(reason: :invalid_output).merge(result)
          end
          finish_interpretation(active:, subject:, input:, result:, &current)
        end

        def finish_interpretation(active:, subject:, input:, result:, **, &current)
          stale = { success: false, status: :stale }
          with_active_operation(fallback: stale) do
            unless active.equal?(mind) && understand? && Legion::Extensions::Agentic::Learning::TurnJobs.available?
              next stale
            end

            applied = active.apply_interpretation(**subject, input:, interpretation: result, &current)
            if applied[:recorded] && applied[:history_changed]
              discard_project_inputs(identity: subject[:identity], context_key: input[:scope])
            end

            log.info("[gaia] action=apply_interpretation conversation_id=#{subject[:conversation_id]} " \
                     "exchange_id=#{subject[:exchange_id]} recorded=#{applied[:recorded]} " \
                     "status=#{result[:status]} reason=#{applied[:reason] || result[:reason]} " \
                     "evidence_changes=#{applied[:evidence_changes].inspect}",
                     conv_id: subject[:conversation_id], exchange_id: subject[:exchange_id])
            next stale unless applied[:recorded]
            next { success: false, status: :failed } unless result[:status] == :interpreted

            { success: true, status: applied.fetch(:evidence_changes).empty? ? :interpreted : :learned }
          end
        end

        def current_interpretation?(active, owner, input, priority: nil, &)
          with_active_operation(fallback: false) do
            active.equal?(mind) && understand? && Legion::Extensions::Agentic::Learning::TurnJobs.available? &&
              active.interpretation_current?(identity: owner, input:, priority:, &)
          end
        end
      end
    end
  end
end
