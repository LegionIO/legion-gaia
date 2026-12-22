# frozen_string_literal: true

require 'time'
require 'legion/extensions/agentic/executive/volition/helpers/intention'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Read the existing live runners. Do not recreate lost or expired claims
    # from tick history or let a generic intention become a technical grade.
    module RegistryActions
      include Legion::Logging::Helper

      def pending_actions(identity:, conversation_id:, context_key:, generation:, **)
        empty = { lifetime: 'current_session', items: [] }
        return empty unless Legion::Gaia::Mind::Store.valid_id?(value: conversation_id)
        return empty unless generation && context_key && identity

        scope = { agent_id: Legion::Gaia.agent_id, generation: generation, conversation_id: conversation_id,
                  context_key: context_key }
        @mutex.synchronize do
          pending = @pending_outcomes.fetch(identity, {})
          matching = pending.select { |_, row| !row[:resolved] && row.slice(*scope.keys) == scope }
          next empty if matching.empty?

          runners = @scopes.dig(identity, :runners)
          next empty unless runners

          predictions = live_predictions(runners[:Prediction_Prediction], identity)
          intentions = live_intentions(runners[:Volition_Volition])
          items = matching.filter_map do |(kind, id), record|
            item = if kind == :prediction && record[:claim]
                     pending_prediction(predictions[id], record)
                   elsif kind == :intention
                     pending_intention(intentions[id])
                   end
            item&.merge(source_exchange_id: record[:exchange_id])
          end
          empty.merge(items: items)
        end
      end

      private

      def live_predictions(runner, identity)
        return {} unless runner

        scope = Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
        return {} unless scope && Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner,
                                                                               methods: [:pending_predictions])

        runner.pending_predictions(**scope).fetch(:predictions).to_h { |row| [row[:prediction_id], row] }
      end

      def live_intentions(runner)
        # Alternative phase providers may implement formation only.
        return {} unless runner.respond_to?(:intention_history)

        limits = Legion::Settings[:extensions][:agentic][:executive][:volition]
        items = runner.intention_history(limit: limits[:max_intentions]).fetch(:intentions)
        items.to_h { |item| [item[:intention_id], item] }
      end

      def pending_prediction(item, record)
        return unless item && item.dig(:context, :prediction_claim) == record[:claim]
        return unless item.dig(:context, :exchange_id) == record[:observed_exchange_id]

        expiry = item.fetch(:created_at) + item.fetch(:horizon)
        { prediction_id: item.fetch(:prediction_id), description: 'Compare the stated prediction with the result.',
          outcomes: %w[correct incorrect], expires_at: expiry.utc.iso8601(6) }
      end

      def pending_intention(item)
        return unless item && Legion::Extensions::Agentic::Executive::Volition::Helpers::Intention.active?(item)

        labels = Legion::Extensions::Agentic::Executive::Volition::Helpers::Constants::DRIVE_LABELS
        return unless labels.key?(item[:drive])

        limit = Legion::Settings[:extensions][:agentic][:executive][:volition][:max_intention_age]
        { intention_id: item.fetch(:intention_id), description: labels.fetch(item[:drive]),
          outcomes: ['completed'], max_remaining_ticks: limit - item.fetch(:age_ticks) }
      end
    end
  end
end
