# frozen_string_literal: true

require 'legion/gaia/input_frame'
require 'legion/gaia/mind'
require 'legion/gaia/mind/runtime'
require 'legion/gaia/mind/question_status_interface'
require 'legion/gaia/mind/turn_preparation'
require 'legion/gaia/registry'
require 'legion/gaia/settings'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    class Mind
      # Trusted in-process entry points. Adapters must authenticate people and
      # reconcile replayed history before constructing a human turn.
      module Interface
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::Runtime
        include Legion::Gaia::Mind::QuestionStatusInterface

        EXCLUDED = %i[incognito private gaia_private sensitive internal quoted forwarded document attachment
                      attachments tool_call_id tool_result replay replayed generated system_generated
                      regenerate regenerated regeneration].freeze

        # A veto only. The host still establishes the human principal and
        # reconciles action boundaries before submitting a turn.
        def excluded_turn?(metadata:, **)
          return true unless metadata.is_a?(Hash)
          return true if Legion::Apollo::Helpers::GaiaState.restricted?(payload: metadata)

          [metadata, metadata.fetch(:metadata, {}), metadata.fetch('metadata', {})].any? do |layer|
            !layer.is_a?(Hash) || excluded_source?(layer: layer)
          end
        end

        def mind(**)
          @mind if learning_active? && private_capability?(capability: :read)
        end

        def observe_turn(identity:, conversation_id:, exchange_id:, content:, channel_id: :api, project: nil,
                         in_reply_to: nil, previous_response: nil, **metadata, &)
          rejected = { observed: false, ingested: false, learned: false }
          return rejected.merge(reason: :unavailable) unless started? && !router_mode?

          store = @mind_store
          return rejected.merge(reason: :storage_unavailable) unless store&.current? && @persistence_ready
          return rejected.merge(reason: :contained) unless private_capability?(capability: :learn)
          return rejected.merge(reason: :learning_paused) unless mind
          return rejected.merge(reason: :invalid_input) unless valid_input?(content: content)
          return rejected.merge(reason: :not_human) if excluded_turn?(metadata: metadata)

          context = Legion::Gaia::Mind::TurnPreparation.host_context(metadata:, channel_id:, previous_response:, &)
          context.merge!(source_type: :human_direct, salience: Legion::Settings[:gaia][:learning][:turn_salience],
                         conversation_id:, exchange_id:, project:, in_reply_to:)
          frame = Legion::Gaia::InputFrame.new(content: content, channel_id: channel_id,
                                               principal_id: identity, metadata: context)
          result = ingest(input_frame: frame, previous_response: previous_response, &)
          observed = result[:ingested] == true && result[:observed] == true
          if observed || (result[:reason] == :duplicate && result[:same_turn] == true)
            result[:context_key] =
              project.nil? ? Legion::Gaia::Mind::Experience::GLOBAL : store.digest(parts: ['project', project])
          end
          log.info("action=observe_turn observed=#{observed} learned=#{result[:learned]} reason=#{result[:reason]} " \
                   "interpretation=#{result[:interpretation_status]} evidence_changes=#{result[:evidence_changes]}",
                   conv_id: conversation_id, exchange_id: exchange_id, channel: channel_id, task: result[:task])
          result.merge(observed: observed)
        end

        def mind_report(identity:, project: nil, conversation_id: nil, **)
          with_mind(identity, { available: false }) do |active|
            active.report(identity:, project:, conversation_id:, runtime: method(:activity_runtime))
          end
        end

        def goal_review(identity:, goal_id:, **)
          with_mind(identity, { available: false }) { |active| active.goal_review(identity:, goal_id:, **) }
        end

        def mind_imprint(identity:, **)
          with_mind(identity, {}) { |active| { imprint: active.imprint_state(identity: identity) } }[:imprint]
        end

        def partner_scope(identity:, allow_paused: false, **)
          with_mind(identity, {}, allow_paused: allow_paused) do
            { token: @mind_store.partner_scope(identity: identity) }
          end[:token]
        end

        def dialogue_scope(identity:, **)
          with_mind(identity, {}) { { token: @mind_store.dialogue_scope(identity: identity) } }[:token]
        end

        # Termination also applies while ordinary learning is paused.
        def erase_private_mind!(identity:, **)
          return @mind.erase!(identity: identity) if @mind
          return @mind_store.erase!(identity: identity) if @mind_store

          { erased: false, reason: :private_storage_unavailable }
        end

        def decide(identity:, task:, **)
          with_mind(identity, { status: :abstained }) { |active| active.decide(identity: identity, task: task, **) }
        end

        def record_goal_feedback(identity:, **evidence)
          with_mind(identity, { recorded: false }, :learn, allow_paused: confirmed_forget?(evidence)) do |active|
            active.record_goal_feedback(identity: identity, **evidence)
          end
        end

        alias goal_feedback record_goal_feedback

        def record_concept_feedback(identity:, **evidence)
          with_mind(identity, { recorded: false }, :learn, allow_paused: confirmed_forget?(evidence)) do |active|
            result = active.record_concept_feedback(identity: identity, **evidence)
            if result[:recorded] && result[:history_changed]
              discard_project_inputs(identity: identity, context_key: result.fetch(:context_key))
            end
            result.except(:history_changed, :context_key)
          end
        end

        alias concept_feedback record_concept_feedback

        def approve_reference(identity:, **document)
          with_mind(identity, { approved: false }, :learn) do |active|
            active.approve_reference(identity: identity, **document)
          end
        end

        def revoke_reference!(identity:, **document)
          with_mind(identity, { revoked: false }, allow_paused: true) do |active|
            active.revoke_reference!(identity: identity, **document)
          end
        end

        def reference_evidence(identity:, **query)
          with_mind(identity, { available: false, matches: [] }) do |active|
            active.reference_evidence(identity: identity, **query)
          end
        end

        def record_method_outcome(identity:, **evidence)
          with_mind(identity, { recorded: false }, :learn) do |active|
            active.record_method_outcome(identity: identity, **evidence)
          end
        end

        def identity_check(identity:, **inputs)
          with_mind(identity, { status: :skipped }) { |active| active.identity_check(identity: identity, **inputs) }
        end

        private

        def confirmed_forget?(evidence) = evidence[:outcome].to_s == 'forgotten' && evidence[:confirm] == true

        def with_mind(identity, fallback, capability = :read, allow_paused: false)
          with_active_operation(fallback: fallback.merge(reason: :unavailable)) do
            return fallback.merge(reason: :unavailable) unless started? && @mind && @persistence_ready
            return fallback.merge(reason: :storage_unavailable) unless @mind_store.current?
            return fallback.merge(reason: :invalid_identity) unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
            return fallback.merge(reason: :contained) unless private_capability?(capability: capability)
            return fallback.merge(reason: :learning_paused) unless allow_paused || mind
            return fallback.merge(reason: :identity_blocked) if identity_lifecycle_blocked?(identity: identity)

            yield @mind
          end
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'gaia.mind.access')
          fallback.merge(reason: :storage_unavailable)
        end

        def excluded_source?(layer:)
          return true if EXCLUDED.any? { |flag| layer[flag] || layer[flag.to_s] }

          layer.any? do |field, value|
            case field.to_s
            when 'source_type' then value.to_s != 'human_direct'
            when 'source' then !%w[user human human_direct].include?(value.to_s)
            when 'role' then !%w[user human].include?(value.to_s)
            when 'content_type' then !%w[text text/plain input_text].include?(value.to_s)
            when 'access_scope' then %w[team private local].include?(value.to_s.strip.downcase)
            end
          end
        end

        def valid_input?(content:)
          content.is_a?(String) && content.valid_encoding? && !content.strip.empty?
        end

        def learn_input(frame, identity, conversation, exchange, interpretation)
          active = mind
          return { recorded: false, reason: :learning_paused } unless active
          return { recorded: false, reason: :invalid_input } unless valid_input?(content: frame.content)

          options = frame.metadata.slice(:domain, :project, :event_key, :in_reply_to, :advisory_id,
                                         :response_exchange_id, :submitted_exchange_id, :cold_human)
          result = active.observe(identity: identity, conversation_id: conversation, exchange_id: exchange,
                                  content_type: frame.content_type, content: frame.content,
                                  received_at: frame.received_at,
                                  channel_id: frame.channel_id, direct_address: frame.metadata[:direct_address] == true,
                                  interpretation: interpretation, **options)
          return result if result.is_a?(Hash) && (result[:recorded] == true || result[:reason])

          { recorded: false, reason: :not_recorded }
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'gaia.mind.observe')
          { recorded: false, reason: :storage_unavailable }
        end

        def recover_measurement
          # Only inspect the local wake and retry clock before authorization.
          active = @mind
          return unless @persistence_ready && active&.measurement_scan_due?
          return unless started? && Legion::Gaia::BondRegistry.lifecycle_ready? && active.equal?(mind)

          active.recover_measurement
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: :recover_measurement)
        end

        # Defer recovery until Tick is wired and the private lifecycle ledger
        # has been read. A paused or storage-less boot has nothing to restore.
        def restore_idle_clocks
          return if @idle_clocks_restored || !@persistence_ready

          active = mind
          return unless active
          return unless Legion::Gaia::BondRegistry.lifecycle_ready? && private_capability?(capability: :read)

          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          bonds = Legion::Gaia::BondRegistry.all_bonds.max_by(limit) { |bond| bond[:last_reinforced].to_f }
          bonds.reverse_each do |bond|
            identity = bond[:identity]
            next unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
            next if identity_lifecycle_blocked?(identity: identity)

            active.idle_schedules(identity: identity).each do |schedule|
              @registry.restore_idle_context!(identity: identity, context_key: schedule[:context_key],
                                              clock: schedule[:clock])
            end
          rescue Legion::Gaia::Mind::Store::InvalidSnapshot => e
            handle_exception(e, level: :warn, operation: 'gaia.mind.restore_idle_clock')
          end
          @idle_clocks_restored = true
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'gaia.mind.restore_idle_clocks')
        end

        def learn_tick(result, context, signals, host:)
          return if signals.empty? || !context[:identity] || !result[:results]

          active = mind
          return unless active && @persistence_ready && private_capability?(capability: :learn)

          learned = active.complete_tick(
            identity: context[:identity], conversation_id: context.fetch(:conversation_id),
            exchange_id: context.fetch(:exchange_id), signals: signals, results: result[:results],
            idle_clock: host.idle_clock
          )
          result[:individuality] = learned if learned
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'gaia.mind.tick')
        end
      end
    end
  end
end
