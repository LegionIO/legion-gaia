# frozen_string_literal: true

require 'legion/extensions/agentic/learning/turn_jobs'
require 'legion/gaia/mind/reasoning'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Learning owns dispatch. Only a local operation retains the reader.
      module TurnLearning
        include Legion::Logging::Helper

        private

        def learning_hosted?
          Legion::Extensions::Agentic::Learning::TurnJobs.hosted?
        end

        def learning_job_available?
          Legion::Extensions::Agentic::Learning::TurnJobs.available?
        end

        def turn_execution(frame:, view:, **)
          mode = if !view.fetch(:reader).eligible?
                   :ineligible
                 elsif frame.channel_id.to_s == 'api' && frame.metadata[:event_key] && !frame.metadata[:in_reply_to] &&
                       !view[:immediate] && !Legion::Settings[:gaia][:learning][:wait_for_interpretation] &&
                       learning_hosted?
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
          return :ineligible if view&.dig(:status) == :ineligible
          return unless input.key?(:interpretation_revision)

          unless learning_job_available?
            log.warn("[gaia] action=interpret_turn status=unavailable exchange_id=#{scope[:exchange_id]}")
            return :unavailable
          end

          subject = scope.merge(identity: identity, project: project).transform_values { |value| value&.dup&.freeze }
          operation = -> { interpret_contact(subject: subject, input: input, view: view) }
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

        def interpret_contact(subject:, input:, view:)
          active = mind
          owner = subject.fetch(:identity)
          return { success: false, status: :stale } unless current_interpretation?(active, owner, input)

          result = Legion::Gaia::Mind::Reasoning.interpret(view: view) do
            current_interpretation?(active, owner, input)
          end
          return { success: false, status: :stale } if result&.dig(:status) == :stale

          if result&.dig(:status) == :ineligible
            log.info('[gaia] action=apply_interpretation recorded=false reason=ineligible',
                     conv_id: subject[:conversation_id], exchange_id: subject[:exchange_id])
            return { success: false, status: :deferred, reason: :ineligible }
          end
          return { success: false, status: :failed } unless result&.dig(:status) == :interpreted

          stale = { success: false, status: :stale }
          with_active_operation(fallback: stale) do
            next stale unless active.equal?(mind) && understand? && learning_job_available?

            applied = active.apply_interpretation(**subject, input: input, interpretation: result)
            log.info("[gaia] action=apply_interpretation conversation_id=#{subject[:conversation_id]} " \
                     "exchange_id=#{subject[:exchange_id]} recorded=#{applied[:recorded]} reason=#{applied[:reason]} " \
                     "evidence_changes=#{applied[:evidence_changes].inspect}",
                     conv_id: subject[:conversation_id], exchange_id: subject[:exchange_id])
            next stale unless applied[:recorded]

            { success: true, status: applied.fetch(:evidence_changes).empty? ? :interpreted : :learned }
          end
        end

        def current_interpretation?(active, owner, input)
          with_active_operation(fallback: false) do
            active.equal?(mind) && understand? && learning_job_available? &&
              active.interpretation_current?(identity: owner, input: input)
          end
        end
      end
    end
  end
end
