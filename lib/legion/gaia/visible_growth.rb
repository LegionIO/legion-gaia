# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'timeout'
require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    module VisibleGrowth
      class << self
        include Legion::Logging::Helper
      end

      module_function

      # Only these exact, owner-independent lines can be acknowledged as
      # visible. No private claim, document name or excerpt is interpolated.
      REFERENCE_QUESTION = 'Should I consult the material you already approved for this task?'
      PREFERENCE_QUESTION = 'Should I remember this preference for similar tasks?'
      NEED_QUESTION = 'Should I treat this as an ongoing need when planning next steps?'
      ADJUSTED = 'I adjusted how I respond based on your feedback.'
      REVERTED = 'I stopped applying a response preference that was not working for you.'
      PROMPTS = {
        'onboarding' => ['I can learn your working preferences. You can review or correct what I learn.'].freeze,
        'graduation' => ['I have more experience working with you now. You can still correct my assumptions.'].freeze,
        'clarification' => [REFERENCE_QUESTION, PREFERENCE_QUESTION, NEED_QUESTION].freeze,
        'growth' => [ADJUSTED, REVERTED].freeze
      }.freeze

      @acknowledged_milestones = Concurrent::AtomicReference.new({}.freeze)

      DOMAIN_PHRASES = {
        'brevity' => 'shorter answers',
        'verbosity' => 'longer, more detailed answers',
        'tone' => 'the tone',
        'format' => 'the format',
        'code' => 'code style',
        'detail' => 'the level of detail'
      }.freeze

      # Called when a synapse confidence crosses into a new autonomy tier.
      # Fires ONCE per (identity, domain, tier transition).
      #
      # @param identity [String]
      # @param domain   [String]
      # @param new_mode [Symbol] :observe | :filter | :transform | :autonomous
      # @param old_mode [Symbol]
      # @return [String, nil] acknowledgment message, or nil if already fired
      def milestone_acknowledgment(identity:, domain:, new_mode:, old_mode:, context_key: nil, receipt_id: nil, **)
        return nil if identity.to_s.empty? || old_mode == new_mode

        key = [identity.to_s, context_key, domain.to_s, old_mode.to_s, new_mode.to_s]
        prior = @acknowledged_milestones.get
        if prior.key?(key)
          return ADJUSTED if receipt_id && receipt_id == prior[key]

          return
        end
        limit = Legion::Settings[:gaia][:learning][:attribution][:max_recent_receipts]
        key = key.map { |value| value.is_a?(String) ? value.dup.freeze : value }.freeze
        receipt = receipt_id.is_a?(String) ? receipt_id.dup.freeze : receipt_id
        @acknowledged_milestones.update do |current|
          if current.key?(key)
            return ADJUSTED if receipt && receipt == current[key]

            return nil
          end

          updated = current.merge(key => receipt)
          (updated.size - limit).times { updated.shift }
          updated.freeze
        end

        ADJUSTED
      end

      # Called when pain fires (3 consecutive failures → dampened status).
      #
      # @param identity [String] partner receiving the acknowledgment
      # @param domain   [String]
      # @return [String]
      def pain_revert_acknowledgment(domain:, identity:, **)
        REVERTED unless identity.to_s.empty? || domain.to_s.empty?
      end

      def behavior_revision(entry:, **)
        fields = entry.values_at(:id, :status, :confidence, :consecutive_successes, :consecutive_failures)
        Digest::SHA256.hexdigest(Legion::JSON.dump(fields))
      end

      def transition(identity:, entry:, old_mode:, context_key:, receipt_id:, **)
        if entry[:status] == 'dampened' && old_mode != :observe
          return pain_revert_acknowledgment(identity: identity, domain: entry[:domain])
        end
        return unless entry[:status] == 'active'

        mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: entry[:confidence])
        milestone_acknowledgment(identity: identity, domain: entry[:domain], old_mode: old_mode,
                                 new_mode: mode, context_key: context_key, receipt_id: receipt_id)
      end

      # Rendering is not delivery. The owner's Mind records the transition
      # with the human observation, then acknowledges its actual exposure.
      def graduation_acknowledgment(identity:, **)
        PROMPTS.fetch('graduation').first unless identity.to_s.strip.empty?
      end

      def onboarding_frame(identity:, **)
        PROMPTS.fetch('onboarding').first unless identity.to_s.strip.empty?
      end

      # Epistemic honesty surface — returns a hedge/qualifier to append to a response, or nil.
      # Returns nil when confident (should be most of the time post-imprint).
      #
      # @param identity [String]
      # @param domain   [String, nil] current exchange domain, if known
      # @return [String, nil]
      def epistemic_qualifier(identity:, domain: nil, **)
        return nil if identity.to_s.empty?

        imprint = Legion::Gaia::Disclosure.fetch_imprint_state(identity: identity.to_s)
        return imprint_qualifier(count: imprint[:observations_count]) if imprint.is_a?(Hash) && imprint[:active] == true

        synapse = domain ? Legion::Gaia::BehavioralSynapse.for(identity: identity.to_s, domain: domain.to_s) : nil
        return observe_qualifier(domain) if synapse_observe_tier?(synapse)

        nil
      rescue IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: 'visible_growth.epistemic_qualifier')
        nil
      end

      # Reset in-memory state (for tests)
      def reset!(**)
        @acknowledged_milestones.set({}.freeze)
      end

      # --- private helpers ---

      def domain_phrase(domain)
        DOMAIN_PHRASES.fetch(domain.to_s, domain.to_s.tr('_', ' '))
      end

      def imprint_qualifier(count:, **)
        threshold = Legion::Settings[:gaia][:advisory][:early_imprint_observations]
        return "I'm still figuring out how you like things." if count.nil? || count < threshold

        "I'm still learning your style — let me know if this missed."
      end

      def synapse_observe_tier?(synapse)
        return false unless synapse.is_a?(Hash)
        return true if synapse[:observe_only]

        mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: synapse[:confidence].to_f)
        mode == :observe
      end

      def observe_qualifier(domain)
        "I have a hunch about #{domain_phrase(domain)} — tell me if I'm off."
      end

      private_class_method :domain_phrase, :imprint_qualifier, :synapse_observe_tier?, :observe_qualifier
    end
  end
end
