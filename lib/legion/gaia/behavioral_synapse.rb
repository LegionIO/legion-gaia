# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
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
    # Persist and acknowledge the same immutable revision the live tracker observed.
    module BehavioralSnapshots
      include Legion::Logging::Helper

      def dirty?(**)
        state = @state.get
        state.revision != state.clean_revision
      end

      def dirty_revision(**) = @state.get.revision

      def mark_clean!(revision: dirty_revision, **)
        @state.update do |state|
          return nil unless state.revision == revision

          state.with(clean_revision: revision)
        end.clean_revision
      end

      def to_apollo_entries(**)
        state = @state.get
        snapshots = state.entries.values.filter_map do |entry|
          next if Legion::Gaia::BondRegistry.blocked?(identity: entry[:identity])

          domain = Legion::Gaia::TrackerPersistence.domain_tag(domain: entry[:domain])
          Legion::Gaia::TrackerPersistence.snapshot_entry(
            identity: entry[:identity], payload: entry,
            tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS + [domain],
            confidence: entry[:confidence]
          )
        end
        raise IOError, 'behavior tracker was reset' unless @state.get.generation.equal?(state.generation)

        snapshots
      end

      def from_apollo(store: nil, **)
        return false unless store

        prior = @state.get
        records = Legion::Gaia::TrackerPersistence.entries_for(
          store: store, tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS
        )
        restored = {}
        records.sort_by { |row| Legion::Gaia::TrackerPersistence.record_order(entry: row) }.each do |row|
          entry = hydrate_apollo_entry(row)
          restored[store_key(entry[:identity], entry[:domain])] = entry if entry
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.behavioral_synapse.restore_entry')
        end
        @state.update do |current|
          return false unless current.generation.equal?(prior.generation)

          eligible = restored.select do |key, entry|
            current.entries[key].equal?(prior.entries[key]) && !current.grading.key?(key) &&
              !Legion::Gaia::BondRegistry.blocked?(identity: entry[:identity])
          end
          current.with(entries: current.entries.merge(eligible).freeze)
        end
        true
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.behavioral_synapse.from_apollo')
        false
      end

      def erase_partner!(identity:, **)
        identity = identity.to_s
        count = 0
        @state.update do |state|
          keys = state.entries.keys.select { |owner, _| owner == identity }
          return 0 if keys.empty?

          count = keys.size
          state.with(entries: state.entries.except(*keys).freeze, grading: state.grading.except(*keys).freeze,
                     revision: state.revision + 1)
        end
        count
      end

      private

      def read_entries(identity:, key: nil)
        identity = identity.to_s
        prior = @state.get
        return [] if Legion::Gaia::BondRegistry.blocked?(identity: identity)

        entries = key ? prior.entries.slice(key) : prior.entries.select { |(owner, _), _| owner == identity }
        policy = Legion::Settings[:gaia][:behavior]
        now = Time.now.utc
        changes = {}
        entries.each do |index, entry|
          next if prior.grading.key?(index)

          value = entry.dup
          changes[index] = value.freeze if apply_lazy_decay(value, policy, now)
        end
        current = changes.empty? ? prior : publish_decay(changes, prior, identity)
        return [] if Legion::Gaia::BondRegistry.blocked?(identity: identity)

        entries.keys.filter_map do |index|
          value = current.entries[index]
          visible_entry(value, policy) if value
        end
      end

      def publish_decay(changes, prior, identity)
        @state.update do |state|
          next state if Legion::Gaia::BondRegistry.blocked?(identity: identity)

          fresh = changes.select do |key, _|
            state.entries[key].equal?(prior.entries[key]) && !state.grading.key?(key)
          end
          next state if fresh.empty?

          state.with(entries: state.entries.merge(fresh).freeze, revision: state.revision + fresh.size)
        end
      end

      # Confidence.adjust can emit an event. Reserve just this directive
      # and perform that call once, outside retryable state transitions.
      def claim_grade(key:, id:)
        @state.update do |state|
          entry = state.entries[key]
          return nil unless entry && entry[:id] == id
          return nil if Legion::Gaia::BondRegistry.blocked?(identity: key.first)
          return :in_progress if state.grading[key].equal?(entry)

          state.with(grading: state.grading.merge(key => entry).freeze)
        end.entries.fetch(key)
      end

      def publish_grade(key:, original:, entry:)
        steps = elapsed_hours(original, entry[:last_reinforced_at]).positive? ? 2 : 1
        @state.update do |state|
          return nil unless state.entries[key].equal?(original) && state.grading[key].equal?(original)
          return nil if Legion::Gaia::BondRegistry.blocked?(identity: key.first)

          state.write(key: key, entry: entry, steps: steps).with(grading: state.grading.except(key).freeze)
        end.entries.fetch(key)
      end

      def release_grade(key:, original:)
        @state.update do |state|
          return nil unless state.grading[key].equal?(original)

          state.with(grading: state.grading.except(key).freeze)
        end
      end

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

        identity_keys = Legion::Gaia::TrackerPersistence.identity_tags(identity: parsed[:identity])
        return unless identity_keys.include?(parsed[:identity_key])

        if parsed.key?(:last_feedback) && !valid_marker?(marker: parsed[:last_feedback])
          raise IOError, 'invalid behavior receipt'
        end

        deserialize_entry(parsed: parsed).freeze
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

      def valid_outcome?(outcome, multiplier)
        %w[success failure validation_failure].include?(outcome.to_s) &&
          multiplier.is_a?(Numeric) && multiplier.finite? && multiplier.positive?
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

      State = ::Data.define(:entries, :grading, :revision, :clean_revision, :generation) do
        include Legion::Logging::Helper

        def self.empty(revision: 0, **)
          new(entries: {}.freeze, grading: {}.freeze, revision: revision, clean_revision: revision,
              generation: Object.new.freeze)
        end

        def write(key:, entry:, steps: 1, **)
          with(entries: entries.merge(key => entry.freeze).freeze, revision: revision + steps)
        end
      end
      private_constant :State
      @state = Concurrent::AtomicReference.new(State.empty)

      class << self
        include Legion::Logging::Helper
        include Legion::Gaia::BehavioralSnapshots

        def for(identity:, domain:, **) = read_entries(identity: identity, key: store_key(identity, domain)).first

        def all_for(identity:, **) = read_entries(identity: identity)

        def crystallize(identity:, domain:, directive:, evidence_trace_ids: [], origin: 'emergent', **)
          if identity.to_s.strip.empty? || domain.to_s.strip.empty?
            raise ArgumentError, 'missing behavior identity or domain'
          end
          unless Legion::Extensions::Synapse::Helpers::Confidence::VALID_ORIGINS.include?(origin.to_s)
            raise ArgumentError, 'unsupported behavior origin'
          end

          key = store_key(identity, domain)
          prior = @state.get
          return nil if Legion::Gaia::BondRegistry.blocked?(identity: key.first)

          policy = Legion::Settings[:gaia][:behavior]
          Legion::Gaia::Settings.validate_behavior!(policy: policy)
          evidence = evidence_ids(values: evidence_trace_ids, limit: policy[:max_evidence])
          proposal = new_entry(identity: key.first, domain: key.last, directive: directive,
                               origin: origin, evidence: evidence, policy: policy)
          published = publish_observation(key: key, proposal: proposal, policy: policy, generation: prior.generation)
          return nil unless published

          entry = published.entries.fetch(key)
          log.info("[gaia] synapse crystallized origin=#{origin} conf=#{entry[:confidence]}") if entry.equal?(proposal)
          visible_entry(entry, policy)
        end

        def record_outcome(id:, identity:, outcome:, multiplier: 1.0, receipt_id: nil, sequence: nil, **)
          return { found: false } unless valid_outcome?(outcome, multiplier)

          identity = identity.to_s
          key = @state.get.entries.find { |_, value| value[:id] == id && value[:identity] == identity }&.first
          return { found: false } unless key

          original = claim_grade(key: key, id: id)
          return { found: false } unless original
          return { found: false, reason: :in_progress } if original == :in_progress

          policy = Legion::Settings[:gaia][:behavior]
          Legion::Gaia::Settings.validate_behavior!(policy: policy)
          entry = original.dup
          result = grade_entry(entry: entry, policy: policy, outcome: outcome, multiplier: multiplier,
                               receipt_id: receipt_id, sequence: sequence)
          return result if result[:found] == false || result[:replayed]

          return { found: false } unless publish_grade(key: key, original: original, entry: entry)

          report_dampening(entry: result) if result[:status] == 'dampened'
          result
        ensure
          release_grade(key: key, original: original) if original.is_a?(Hash)
        end

        def reset!(**)
          @state.update { |state| State.empty(revision: state.revision + 1) }.clean_revision
        end

        private

        def publish_observation(key:, proposal:, policy:, generation:)
          score = proposal[:confidence]
          if proposal[:origin] == 'seeded'
            score = Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: :emergent)
          end
          @state.update do |current|
            return nil unless generation.equal?(current.generation)
            return nil if Legion::Gaia::BondRegistry.blocked?(identity: key.first)

            existing = current.entries[key]
            if existing && !supersedes?(existing: existing, origin: proposal[:origin], directive: proposal[:directive])
              confirmed = confirm_observation(existing: existing, proposal: proposal, policy: policy, score: score)
              next current unless confirmed

              current.write(key: key, entry: confirmed)
            else
              current.write(key: key, entry: proposal)
            end
          end
        end

        def grade_entry(entry:, policy:, outcome:, multiplier:, receipt_id:, sequence:)
          if receipt_id || sequence
            return record_feedback(entry: entry, policy: policy, receipt_id: receipt_id,
                                   sequence: sequence, outcome: outcome)
          end
          return { found: false } if observe_only?(entry, policy) || entry[:status] != 'active'

          update_outcome!(entry: entry, policy: policy, outcome: outcome, multiplier: multiplier)
          visible_entry(entry, policy)
        end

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
          now = Time.now.utc
          apply_lazy_decay(entry, policy, now)
          apply_outcome!(entry: entry, event: outcome.to_sym, multiplier: multiplier, now: now)
          apply_pain(entry, policy) if entry[:consecutive_failures] >= policy[:failure_limit]
        end

        def apply_outcome!(entry:, event:, multiplier:, now:)
          streak = event == :success ? entry[:consecutive_successes].to_i + 1 : 0
          confidence = entry[:confidence]
          adjusted = Legion::Extensions::Synapse::Helpers::Confidence.adjust(
            confidence: confidence, event: event, consecutive_successes: streak
          )
          entry[:observe_only] = false
          entry[:consecutive_successes] = streak
          entry[:consecutive_failures] = streak.positive? ? 0 : entry[:consecutive_failures].to_i + 1
          entry[:confidence] = (confidence + ((adjusted - confidence) * multiplier)).clamp(0.0, 1.0)
          entry[:last_reinforced_at] = now
          entry.delete(:last_decay_at)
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
        def confirm_observation(existing:, proposal:, policy:, score:)
          return unless observe_only?(existing, policy) && existing[:directive] == proposal[:directive]

          merged = (existing[:evidence_trace_ids] | proposal[:evidence_trace_ids]).last(policy[:max_evidence])
          return if merged == existing[:evidence_trace_ids]

          value = existing.merge(evidence_trace_ids: merged)
          if value[:observe_only] && !observe_only?(value, policy)
            value[:observe_only] = false
            value[:confidence] = score
            value[:last_reinforced_at] = proposal[:last_reinforced_at]
            value.delete(:last_decay_at)
          end
          value
        end

        def elapsed_hours(entry, now)
          return 0 unless entry[:last_reinforced_at]

          ((now - (entry[:last_decay_at] || entry[:last_reinforced_at])) / 3600.0).floor
        end

        def apply_lazy_decay(entry, policy, now)
          hours = elapsed_hours(entry, now)
          return unless hours.positive?

          intensity = entry[:emotional_intensity].to_f
          effective_hours = hours / (1 + (intensity * policy[:emotion_weight]))
          entry[:confidence] = Legion::Extensions::Synapse::Helpers::Confidence.decay(
            confidence: entry[:confidence], hours: effective_hours
          )
          entry[:last_decay_at] = (entry[:last_decay_at] || entry[:last_reinforced_at]) + (hours * 3600)
        end

        def apply_pain(entry, policy)
          entry.merge!(status: 'dampened', confidence: policy[:dampened_confidence], consecutive_failures: 0,
                       consecutive_successes: 0)
        end

        def report_dampening(entry:)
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
