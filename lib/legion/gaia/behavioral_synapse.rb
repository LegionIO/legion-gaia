# frozen_string_literal: true

require 'concurrent/hash'
require 'securerandom'
require 'legion/json'
require 'legion/logging/helper'
require 'time'
require 'forwardable'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/gaia/bond_registry'
require 'legion/gaia/settings'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    # The snapshots and live tracker share the same revision counter and mutex.
    module BehavioralSnapshots
      include Legion::Logging::Helper

      def dirty?(**)
        @mutex.synchronize { @revision != @clean_revision }
      end

      def dirty_revision(**)
        @mutex.synchronize { @revision }
      end

      def mark_clean!(revision: dirty_revision, **)
        @mutex.synchronize { @clean_revision = revision if @revision == revision }
      end

      def to_apollo_entries(**)
        @mutex.synchronize do
          @store.values.filter_map do |entry|
            next if Legion::Gaia::BondRegistry.blocked?(identity: entry[:identity])

            domain = Legion::Gaia::TrackerPersistence.domain_tag(domain: entry[:domain])
            Legion::Gaia::TrackerPersistence.snapshot_entry(
              identity: entry[:identity], payload: entry,
              tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS + [domain],
              confidence: entry[:confidence]
            )
          end
        end
      end

      def from_apollo(store: nil, **)
        return false unless store

        records = Legion::Gaia::TrackerPersistence.entries_for(
          store: store, tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS
        )
        records.sort_by { |entry| Legion::Gaia::TrackerPersistence.record_order(entry: entry) }.each do |entry|
          hydrate_apollo_entry(entry)
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.behavioral_synapse.restore_entry')
        end
        true
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.behavioral_synapse.from_apollo')
        false
      end

      private

      def store_key(identity, domain)
        [identity.to_s.dup.freeze, domain.to_s.dup.freeze].freeze
      end

      def evidence_ids(values:, limit:)
        Array(values).filter_map do |id|
          id.dup if id.is_a?(String) && !id.strip.empty? && id.bytesize <= 256
        end.uniq.last(limit)
      end

      # A narrower policy changes what can be used now. Keep the original
      # evidence in the journal so that a later restart cannot lose it.
      def observe_only?(entry, policy)
        entry[:origin] == 'emergent' && entry[:evidence_trace_ids].size < policy[:min_confirmations]
      end

      def visible_entry(entry, policy)
        traces = entry[:evidence_trace_ids].last(policy[:max_evidence])
        public_entry = entry.except(:last_feedback)
        snapshot(public_entry.merge(observe_only: observe_only?(entry, policy), evidence_trace_ids: traces))
      end

      def snapshot(value)
        case value
        when Hash then value.transform_values { |item| snapshot(item) }
        when Array then value.map { |item| snapshot(item) }
        when String, Time then value.dup
        else value
        end
      end

      def hydrate_apollo_entry(raw_entry)
        parsed = Legion::JSON.load(raw_entry[:content])
        return unless parsed.is_a?(Hash) && parsed[:id] && parsed[:identity] && parsed[:domain]
        return if Legion::Gaia::BondRegistry.blocked?(identity: parsed[:identity])

        identity_key = Legion::Gaia::TrackerPersistence.identity_tag(identity: parsed[:identity])
        return unless parsed[:identity_key] == identity_key

        if parsed.key?(:last_feedback) && !valid_marker?(marker: parsed[:last_feedback])
          raise IOError, 'invalid behavior receipt'
        end

        entry = deserialize_entry(parsed: parsed)
        key = store_key(entry[:identity], entry[:domain])
        @mutex.synchronize { @store[key] = entry }
      end

      def deserialize_entry(parsed:)
        entry = parsed.slice(:id, :directive, :last_feedback)
        %i[identity domain origin status].each { |key| entry[key] = parsed[key].to_s }
        %i[confidence emotional_valence emotional_intensity].each do |key|
          entry[key] = Float(parsed[key] || 0, exception: false)
          raise IOError, 'invalid behavior evidence' unless entry[key]&.finite?
        end
        %i[consecutive_failures consecutive_successes].each do |key|
          entry[key] = Integer(parsed[key] || 0, exception: false)
          raise IOError, 'invalid behavior count' unless entry[key] && entry[key] >= 0
        end
        raise IOError, 'invalid behavior confidence' unless entry[:confidence].between?(0.0, 1.0)

        %i[last_applied_at last_reinforced_at last_decay_at created_at].each do |key|
          entry[key] = parse_time(parsed[key])
        end
        entry[:evidence_trace_ids] = evidence_ids(values: parsed[:evidence_trace_ids],
                                                  limit: Legion::Gaia::Settings::BEHAVIOR_EVIDENCE_LIMIT)
        # The live decision always rechecks evidence. Remember whether a
        # previous policy already established confidence for this directive.
        entry[:observe_only] = parsed.fetch(:observe_only) { observe_only?(entry, Legion::Settings[:gaia][:behavior]) }
        entry
      end

      def valid_marker?(marker:)
        return false unless marker.is_a?(Hash) && marker[:sequence].is_a?(Integer) && marker[:sequence].positive?

        id = marker[:id]
        return false unless id.is_a?(String) && id.ascii_only? && id.match?(/\A[0-9a-f]{64}\z/)
        return false unless %w[success failure validation_failure].include?(marker[:outcome])

        %w[observe filter transform autonomous].include?(marker[:previous_mode])
      end

      def parse_time(value)
        return value if value.is_a?(Time)
        return nil if value.nil?

        Time.parse(value.to_s)
      rescue ArgumentError
        raise IOError, 'invalid behavior timestamp'
      end
    end

    module BehavioralSynapse
      TO_APOLLO_TAGS = %w[self-knowledge behavior].freeze

      @store = Concurrent::Hash.new
      @revision = 0
      @clean_revision = 0
      @mutex = Mutex.new

      class << self
        include Legion::Logging::Helper
        include Legion::Gaia::BehavioralSnapshots

        def for(identity:, domain:, **)
          @mutex.synchronize do
            return nil if Legion::Gaia::BondRegistry.blocked?(identity: identity)

            entry = @store[store_key(identity, domain)]
            return nil unless entry

            policy = Legion::Settings[:gaia][:behavior]
            visible_entry(apply_lazy_decay(entry, policy), policy)
          end
        end

        def crystallize(identity:, domain:, directive:, evidence_trace_ids: [], origin: 'emergent', **)
          if identity.to_s.strip.empty? || domain.to_s.strip.empty?
            raise ArgumentError, 'missing behavior identity or domain'
          end
          unless Legion::Extensions::Synapse::Helpers::Confidence::VALID_ORIGINS.include?(origin.to_s)
            raise ArgumentError, 'unsupported behavior origin'
          end

          key = store_key(identity, domain)
          @mutex.synchronize do
            return nil if Legion::Gaia::BondRegistry.blocked?(identity: identity)

            policy = Legion::Settings[:gaia][:behavior]
            Legion::Gaia::Settings.validate_behavior!(policy: policy)
            evidence = evidence_ids(values: evidence_trace_ids, limit: policy[:max_evidence])
            existing = @store[key]
            if existing && !supersedes?(existing: existing, origin: origin, directive: directive)
              confirm_observation(existing: existing, directive: directive, evidence: evidence, policy: policy)
              return visible_entry(existing, policy)
            end
            entry = new_entry(identity: identity, domain: domain, directive: directive,
                              origin: origin, evidence: evidence, policy: policy)
            @store[key] = entry
            @revision += 1
            log.info("[gaia] synapse crystallized origin=#{origin} conf=#{entry[:confidence]}")
            visible_entry(entry, policy)
          end
        end

        def record_outcome(id:, identity:, outcome:, multiplier: 1.0, receipt_id: nil, sequence: nil, **)
          return { found: false } unless %w[success failure validation_failure].include?(outcome.to_s)
          return { found: false } unless multiplier.is_a?(Numeric) && multiplier.finite? && multiplier.positive?

          @mutex.synchronize do
            return { found: false } if Legion::Gaia::BondRegistry.blocked?(identity: identity)

            entry = find_by_id(id)
            return { found: false } unless entry && entry[:identity] == identity.to_s

            policy = Legion::Settings[:gaia][:behavior]
            Legion::Gaia::Settings.validate_behavior!(policy: policy)
            if receipt_id || sequence
              return record_feedback(entry: entry, policy: policy, receipt_id: receipt_id,
                                     sequence: sequence, outcome: outcome)
            end
            return { found: false } if observe_only?(entry, policy) || entry[:status] != 'active'

            update_outcome!(entry: entry, policy: policy, outcome: outcome, multiplier: multiplier)
            visible_entry(entry, policy)
          end
        end

        def all_for(identity:, **)
          @mutex.synchronize do
            return [] if Legion::Gaia::BondRegistry.blocked?(identity: identity)

            policy = Legion::Settings[:gaia][:behavior]
            @store.values.filter_map do |entry|
              next if entry[:identity] != identity.to_s

              visible_entry(apply_lazy_decay(entry, policy), policy)
            end
          end
        end

        def erase_partner!(identity:, **)
          @mutex.synchronize do
            keys = @store.keys.select { |key| @store[key][:identity] == identity.to_s }
            keys.each { |key| @store.delete(key) }
            @revision += 1 unless keys.empty?
            keys.size
          end
        end

        def reset!(**)
          @mutex.synchronize do
            @store = Concurrent::Hash.new
            @revision = 0
            @clean_revision = 0
          end
        end

        private

        def record_feedback(entry:, policy:, receipt_id:, sequence:, outcome:)
          mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: entry[:confidence])
          marker = { id: receipt_id, sequence: sequence, outcome: outcome.to_s, previous_mode: mode.to_s }
          return { found: false, reason: :invalid_receipt } unless valid_marker?(marker: marker)

          prior = entry[:last_feedback]
          if prior && sequence <= prior[:sequence]
            unless marker.except(:previous_mode) == prior.except(:previous_mode)
              return { found: false, reason: :stale_receipt }
            end

            return visible_entry(entry, policy).merge(previous_mode: prior[:previous_mode].to_sym, replayed: true)
          end
          return { found: false } if observe_only?(entry, policy) || entry[:status] != 'active'

          update_outcome!(entry: entry, policy: policy, outcome: outcome, multiplier: 1.0)
          entry[:last_feedback] = snapshot(marker)
          visible_entry(entry, policy).merge(previous_mode: mode, replayed: false)
        end

        def update_outcome!(entry:, policy:, outcome:, multiplier:)
          apply_lazy_decay(entry, policy)
          apply_outcome!(entry: entry, event: outcome.to_sym, multiplier: multiplier)
          apply_pain(entry, policy) if entry[:consecutive_failures] >= policy[:failure_limit]
        end

        def apply_outcome!(entry:, event:, multiplier:)
          streak = event == :success ? entry[:consecutive_successes].to_i + 1 : 0
          confidence = entry[:confidence]
          adjusted = Legion::Extensions::Synapse::Helpers::Confidence.adjust(
            confidence: confidence, event: event, consecutive_successes: streak
          )
          entry[:observe_only] = false
          entry[:consecutive_successes] = streak
          entry[:consecutive_failures] = streak.positive? ? 0 : entry[:consecutive_failures].to_i + 1
          entry[:confidence] = (confidence + ((adjusted - confidence) * multiplier)).clamp(0.0, 1.0)
          entry[:last_reinforced_at] = Time.now.utc
          entry.delete(:last_decay_at)
          @revision += 1
        end

        def new_entry(identity:, domain:, directive:, origin:, evidence:, policy:)
          now = Time.now.utc
          {
            id: SecureRandom.uuid,
            identity: identity.to_s.dup,
            domain: domain.to_s.dup,
            origin: origin.to_s.dup,
            confidence: Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: origin.to_sym),
            observe_only: origin.to_s == 'emergent' && evidence.size < policy[:min_confirmations],
            emotional_valence: 0.0,
            emotional_intensity: 0.0,
            consecutive_failures: 0,
            consecutive_successes: 0,
            directive: snapshot(directive),
            evidence_trace_ids: evidence,
            status: 'active',
            last_applied_at: nil,
            last_reinforced_at: now,
            created_at: now
          }
        end

        def supersedes?(existing:, origin:, directive:)
          origin.to_s == 'explicit' && (existing[:origin] != 'explicit' || existing[:directive] != directive)
        end

        # Confirmation establishes eligibility without fabricating delivery
        # outcomes. An inference cannot replace explicit instructions.
        def confirm_observation(existing:, directive:, evidence:, policy:)
          return unless observe_only?(existing, policy) && existing[:directive] == directive

          merged = (existing[:evidence_trace_ids] | evidence).last(policy[:max_evidence])
          return if merged == existing[:evidence_trace_ids]

          existing[:evidence_trace_ids] = merged
          if existing[:observe_only] && !observe_only?(existing, policy)
            existing[:observe_only] = false
            existing[:confidence] = Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: :emergent)
            existing[:last_reinforced_at] = Time.now.utc
            existing.delete(:last_decay_at)
          end
          @revision += 1
        end

        def find_by_id(id)
          @store.values.find { |entry| entry[:id] == id }
        end

        def apply_lazy_decay(entry, policy)
          return entry unless entry[:last_reinforced_at]

          checkpoint = entry[:last_decay_at] || entry[:last_reinforced_at]
          hours = ((Time.now.utc - checkpoint) / 3600.0).floor
          return entry unless hours.positive?

          intensity = entry[:emotional_intensity].to_f
          effective_hours = hours / (1 + (intensity * policy[:emotion_weight]))

          entry[:confidence] = Legion::Extensions::Synapse::Helpers::Confidence.decay(
            confidence: entry[:confidence], hours: effective_hours
          )
          entry[:last_decay_at] = checkpoint + (hours * 3600)
          @revision += 1
          entry
        end

        def apply_pain(entry, policy)
          entry[:status]                = 'dampened'
          entry[:confidence]            = policy[:dampened_confidence]
          entry[:consecutive_failures]  = 0
          entry[:consecutive_successes] = 0
          log.warn('[gaia] behavioral synapse dampened after repeated failures')

          # The event bus belongs to the optional LegionIO host.
          if defined?(Legion::Events)
            Legion::Events.emit('gaia.behavior.reverted',
                                id: entry[:id], identity: entry[:identity], domain: entry[:domain])
          end
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: 'gaia.behavioral_synapse.apply_pain')
        end
      end

      class Tracker
        include Legion::Logging::Helper
        extend Forwardable

        def_delegators Legion::Gaia::BehavioralSynapse, :dirty?, :dirty_revision, :mark_clean!, :to_apollo_entries,
                       :from_apollo
      end
    end
    private_constant :BehavioralSnapshots
  end
end
