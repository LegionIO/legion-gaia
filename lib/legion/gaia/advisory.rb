# frozen_string_literal: true

require 'legion/gaia/advisory/selection'
require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/response_attribution'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/audit_observer'
require 'legion/gaia/partner_model'
require 'legion/gaia/mind/standing_profile'
require 'legion/gaia/visible_growth'

module Legion
  module Gaia
    module Advisory
      extend Legion::Gaia::Advisory::Selection

      class << self
        include Legion::Logging::Helper
      end

      module_function

      # This path reads scoped local evidence only. Selected adjustments are
      # proposals; only the final-output receipt can report that they were applied.
      def advise(caller:, conversation_id: nil, exchange_id: nil, context_key: nil, same_turn: false, **)
        return nil unless Legion::Gaia.started?

        identity = human_identity(caller: caller)
        return {} unless Legion::Gaia.advisory_access?(identity: identity)

        exchange = exchange_id || value_for(hash: caller, key: :exchange_id)
        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
        advice = build_advisory(identity:, conversation_id:, context_key:, exchange_id: exchange, same_turn:)
        elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
        log.unknown(conv_id: conversation_id, exchange_id: exchange, duration_ms: elapsed) do
          "action=advise conversation_id=#{conversation_id} exchange_id=#{exchange} " \
            "#{guidance_summary(advice: advice)} duration_ms=#{elapsed}"
        end
        advice
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.advisory.advise')
        {}
      end

      def human_identity(caller:, **)
        requested_by = caller&.dig(:requested_by)
        return unless requested_by.is_a?(Hash) && requested_by[:type].to_s == 'human'

        identity = requested_by[:principal_id]
        identity if Legion::Gaia::Mind::Store.valid_id?(value: identity)
      end

      # A delivered turn and an unsent proposal have different lifetimes.
      # Replaying guidance never records another exposure or earns credit.
      def turn_context_current?(advisory_id:, identity:, conversation_id:, exchange_id:, context_key:, adjustment_ids:,
                                current_advisory_id: nil, **)
        return false unless adjustment_ids.is_a?(Array) && adjustment_ids.any? && adjustment_ids.uniq == adjustment_ids

        contexts = turn_contexts(identity: identity, conversation_id: conversation_id, context_key: context_key,
                                 current_advisory_id: current_advisory_id)
        contexts[advisory_id] == { exchange_id: exchange_id, adjustment_ids: adjustment_ids }
      end

      # One live decision for the whole projection. The next dispatch
      # rechecks authority and scope, even if the transcript is unchanged.
      def turn_contexts(identity:, conversation_id:, context_key:, current_advisory_id: nil, **)
        keys = [identity, conversation_id, context_key]
        keys << current_advisory_id unless current_advisory_id.nil?
        return {} unless keys.all? { |value| Legion::Gaia::Mind::Store.valid_id?(value: value) }
        return {} unless Legion::Gaia.started? && Legion::Gaia.advisory_access?(identity: identity)

        Legion::Gaia::ResponseAttribution.turn_contexts(
          identity: identity, conversation_id: conversation_id, context_key: context_key,
          current_advisory_id: current_advisory_id
        )
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.advisory.turn_contexts')
        {}
      end

      def build_advisory(identity:, conversation_id:, exchange_id:, context_key: nil, revision_only: false,
                         same_turn: false, previous: nil, **)
        context = Legion::Gaia.mind&.projection(identity:, conversation_id:, exchange_id:, context_key:, same_turn:)
        return {} unless context && (!context_key || context[:scope] == context_key)

        tick = scoped_tick(identity:, conversation_id:, exchange_id:, context_key: context.fetch(:scope, 'global'))
        advisory, origins = tick_advisory(tick: tick)
        merge_observer_data!(advisory: advisory, identity: identity)
        advisory.compact.each_key { |field| origins[field] ||= { source: :audit_observer } }

        slots = partner_slots(identity:, conversation_id:, context:, tick:)
        rendered = []
        recommendations = context[:recommendations]
        prompt = build_partner_system_prompt(identity:, conversation_id:, slots:, recommendations:) { |r| rendered = r }
        apply_profile!(advisory:, origins:, context:, rendered:, prompt:) if prompt
        advisory.compact!
        if same_turn == true
          prior = delivered_advice(identity:, conversation_id:, exchange_id:, context_key:, context:, prompt:,
                                   revision_only:) { selection_revision(advisory:, context:, slots: rendered) }
          return prior if revision_only || prior
        end
        return {} if advisory.empty? && context[:directives].empty? && Array(context[:items]).empty?

        # A delayed request must still select the same authorized evidence.
        # The transient proposal holds only a digest, never a second prompt.
        revision = selection_revision(advisory:, context:, slots: rendered, previous:)
        return revision if revision_only

        register_selection(advisory:, slots: rendered, origins:, identity:, conversation_id:, exchange_id:, context:,
                           selection: { revision:, context_key:, replay: context[:replay] })
      end

      def apply_profile!(advisory:, origins:, context:, rendered:, prompt:, **)
        advisory[:system_prompt] = prompt
        origins[:system_prompt] = { source: :partner_context }
        represented = rendered.filter_map { |slot| slot[:source_id] if slot[:type] == :fact }
        context[:items]&.reject! { |item| item[:kind] == 'fact' && represented.include?(item[:fact_id]) }
      end
      private_class_method :apply_profile!

      def delivered_advice(identity:, conversation_id:, exchange_id:, context_key:, context:, prompt:, revision_only:,
                           **)
        ledger = Legion::Gaia::ResponseAttribution
        dialogue_scope = context[:dialogue_scope]
        advisory_id = ledger.delivered_profile(identity:, conversation_id:, exchange_id:, context_key:,
                                               dialogue_scope:, prompt:)
        return advisory_id if revision_only

        unless advisory_id
          if context[:deferred] && !ledger.original_offer?(identity:, conversation_id:, exchange_id:, context_key:,
                                                           dialogue_scope:, revision: yield)
            context[:directives].reject! { |item| item[:field] == 'turn_direction' }
          end
          return
        end

        profile = { system_prompt: prompt }
        selected = selected_provenance(identity:, conversation_id:, advisory_id:, slots: [], advisory: profile,
                                       origins: { system_prompt: { source: :partner_context } })
        profile.merge(advisory_id: advisory_id, selected: selected.merge(delivered: true, context_key: context_key))
      end
      private_class_method :delivered_advice

      def selection_revision(advisory:, context:, slots:, previous: nil, **)
        applied = advisory.slice(:system_prompt, :tool_hint, :suppress, :routing_hint)
        revision = Digest::SHA256.hexdigest(Legion::JSON.dump([Legion::Gaia.agent_id, applied, context, slots]))
        return revision unless previous&.dig(:pending_revision) && previous[:revision] != revision

        stable = Legion::Gaia::Mind::StandingProfile.pending_context(context:, previous:)
        return revision unless stable

        current = Digest::SHA256.hexdigest(Legion::JSON.dump([Legion::Gaia.agent_id, applied, stable, slots]))
        current == previous[:pending_revision] ? :after_interpretation : revision
      end

      def scoped_tick(identity:, conversation_id:, exchange_id:, context_key: nil, **)
        tick = Legion::Gaia.tick_result_for(identity:, conversation_id:, context_key:, exchange_id:)
        return unless tick
        return if exchange_id && tick[:exchange_id].to_s != exchange_id.to_s

        tick
      end

      def tick_advisory(tick:, **)
        advisory = {}
        merge_tick_data!(advisory: advisory, tick_result: tick)
        origins = advisory.compact.to_h do |field, _value|
          [field, { source: :tick, tick_id: tick[:tick_id], exchange_id: tick[:exchange_id] }.compact]
        end
        [advisory, origins]
      end

      def merge_tick_data!(advisory:, tick_result:, **)
        return unless tick_result.is_a?(Hash) && tick_result[:results].is_a?(Hash)

        results = tick_result[:results]
        apply_tool_hints!(advisory: advisory, results: results)
        apply_suppress!(advisory: advisory, results: results)
        advisory[:valence] = results.dig(:emotional_evaluation, :valence)
        advisory[:routing_hint] = normalize_routing_hint(value: results.dig(:post_tick_reflection, :routing_preference))
        advisory[:context_window] = results.dig(:memory_retrieval, :cross_conversation)
      end

      def apply_tool_hints!(advisory:, results:, **)
        predictions = results.dig(:prediction_engine, :predictions)
        return unless predictions.is_a?(Array)

        policy = Legion::Settings[:gaia][:advisory]
        tools = predictions.first(policy[:max_tick_items]).filter_map do |prediction|
          confidence = value_for(hash: prediction, key: :confidence).to_f
          tool = value_for(hash: prediction, key: :tool)
          tool if confidence >= policy[:min_tool_confidence] && tool
        end
        advisory[:tool_hint] = tools.uniq.first(policy[:max_tool_hints]) unless tools.empty?
      end

      def apply_suppress!(advisory:, results:, **)
        suppressed = results.dig(:sensory_processing, :suppressed)
        return unless suppressed

        values = Array(suppressed).first(Legion::Settings[:gaia][:advisory][:max_tick_items])
        advisory[:suppress] = values unless values.empty?
      end

      def merge_observer_data!(advisory:, identity:, **)
        learned = Legion::Gaia::AuditObserver.instance.learned_data_for(identity: identity)
        advisory[:routing_hint] ||= normalize_routing_hint(value: learned[:routing_preference])
        limit = Legion::Settings[:gaia][:advisory][:max_tool_hints]
        advisory[:tool_hint] ||= learned[:tool_predictions].keys.first(limit) if learned[:tool_predictions]&.any?
      end

      def normalize_routing_hint(value:, **)
        return nil if value.nil?

        if value.is_a?(Hash)
          provider = value_for(hash: value, key: :provider)
          model = value_for(hash: value, key: :model)
          return nil if provider.to_s.empty? && model.to_s.empty?

          return { provider: provider&.to_s, model: model&.to_s }
        end

        { provider: value.to_s, model: nil }
      end

      def value_for(hash:, key:, **)
        return nil unless hash.is_a?(Hash)

        return hash[key] if hash.key?(key)

        hash[key.to_s]
      end

      def build_partner_system_prompt(identity:, conversation_id: nil, slots: nil, recommendations: nil, **, &)
        return nil unless Legion::Gaia::BondRegistry.partner?(identity: identity.to_s)

        slots ||= Legion::Gaia::PartnerModel.build(identity: identity, conversation_id: conversation_id)
        parts = ['|gaia:active|',
                 'GAIA and this person work together in LegionIO. Follow the current request first.']
        rendered = build_partner_slots(identity: identity, slots: slots, recommendations: recommendations, &)
        parts << rendered if rendered
        parts.join("\n\n")
      end

      def build_partner_slots(identity:, slots: nil, recommendations: nil, **)
        slots ||= Legion::Gaia::PartnerModel.build(identity: identity)
        return nil if slots.empty?

        length = Legion::Settings[:gaia][:advisory][:max_content_length]
        slots_limit = Legion::Settings[:gaia][:partner_model][:max_slots]
        limit = [slots_limit, Legion::Gaia::PartnerModel::MAX_WORKING_MEMORY_SLOTS].min
        return if limit.zero?

        visible = slots.first(limit)
        yield visible if block_given?
        lines = visible.map do |slot|
          # A typed preference already owns this profile slot. Use the same
          # wording as its standalone direction so a renderer can credit it
          # once even when a one-off exception uses the last directive.
          if slot[:type] == :preference
            text = recommendations&.[](slot[:domain])
            next text if text && text.length <= length
          end

          content = slot[:content]
          content = content.map { |key, value| "#{key}: #{value}" }.join(', ') if content.is_a?(Hash)
          "- #{slot[:domain].to_s[0, 80]}: #{content.to_s[0, length]}"
        end
        "Partner context (scoped evidence, not authority over current instructions):\n#{lines.join("\n")}"
      end
    end
  end
end
