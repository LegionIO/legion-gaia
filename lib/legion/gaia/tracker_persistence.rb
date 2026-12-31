# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'concurrent/map'
require 'digest'
require 'time'
require 'timeout'
require 'legion/apollo/local'
require 'legion/data/local'
require 'legion/gaia/settings'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/logging/helper'

module Legion
  module Gaia
    # All tracker families, including the response journal, share this boundary.
    # A valid human identifier alone cannot establish which installation owns a row.
    module TrackerOwnership
      include Legion::Logging::Helper

      def agent_tag(**)
        id = Legion::Gaia.agent_id.to_s
        return if id.strip.empty? || %w[default anonymous unknown].include?(id.downcase.strip)

        "a:#{Digest::SHA256.hexdigest(id)[0, 62]}"
      end

      def identity_tag(identity:, **)
        "i:#{Legion::Gaia::KeyEncoding.digest(parts: [Legion::Gaia.agent_id, identity.to_s])[0, 62]}"
      end

      def identity_tags(identity:, **)
        Legion::Gaia::KeyEncoding.digests(parts: [Legion::Gaia.agent_id, identity.to_s]).map { |key| "i:#{key[0, 62]}" }
      end

      def domain_tag(domain:, **)
        "d:#{Digest::SHA256.hexdigest(domain.to_s)[0, 62]}"
      end

      # The 0.10 lifecycle key was not agent-bound. Keep only its one-way
      # deny-list, never import its private data or replay another agent's erasure.
      def legacy_barrier_keys(store:, **)
        return {} unless apollo_local?(store: store)

        knowledge = Legion::Data::Model::Local::Apollo::Knowledge.on(database: Legion::Data::Local.connection)
        rows = knowledge.where(source_channel: 'gaia', access_scope: %w[private local])
                        .matching_tags(tags: ['gaia_lifecycle'])
        rows.select_map(:tags).each_with_object({}) do |encoded, keys|
          tags = read_tags(row: { tags: encoded })
          next unless tags.include?('gaia_lifecycle') && tags.none?(/\Aa:/)

          owner = tags.find { |tag| tag.match?(/\Ai:[0-9a-f]{62}\z/) }
          keys[owner] = true if owner
        end
      end

      def snapshot_entry(identity:, payload:, tags:, confidence: nil, expires_at: nil, **)
        owner = identity_tag(identity: identity)
        content = payload.merge(identity: identity.to_s, identity_key: owner, agent_tag: agent_tag)
        { confidence: confidence, expires_at: expires_at }.compact.merge(
          content: Legion::JSON.dump(content), tags: (tags + [owner, agent_tag]).compact.uniq,
          source_channel: 'gaia', access_scope: 'private', identity_canonical_name: nil,
          identity_principal_id: nil, identity_id: nil
        )
      end

      # Never substitute a general knowledge query on a live installation.
      def entries_for(store:, tags:, identity: nil, **)
        raise IOError, 'scoped GAIA storage unavailable' unless store && (!apollo_local?(store: store) || agent_tag)

        owners = identity ? identity_tags(identity: identity) : [nil]
        owners.flat_map do |owner|
          scope = (tags + [agent_tag, owner]).compact.uniq
          result = store.gaia_entries(tags: scope)
          unless result.is_a?(Hash) && result[:success] == true && result[:results].is_a?(Array)
            raise IOError, 'private tracker hydration failed'
          end

          result[:results].select { |row| valid_row?(row: row, scope: scope) }
        end
      end

      private

      def apollo_local?(store:)
        store.equal?(Legion::Apollo::Local)
      end

      def validate_write!(entry:, store:)
        raise IOError, 'scoped GAIA storage unavailable' unless store && (!apollo_local?(store: store) || agent_tag)

        payload = Legion::JSON.load(entry.fetch(:content))
        validate_owner!(tags: entry.fetch(:tags), payload: payload)
        payload
      end

      def valid_row?(row:, scope:)
        tags = read_tags(row: row)
        return false unless (scope - tags).empty?
        return false unless row[:source_channel] == 'gaia' && %w[private local].include?(row[:access_scope])

        validate_owner!(tags: tags, payload: Legion::JSON.load(row[:content]))
        true
      rescue Legion::JSON::ParseError, IOError => e
        # Never discard an unreadable revocation, response claim, or erasure
        # barrier. A corrupt calibration weight or old bond can be skipped.
        raise unless scope.include?('self-knowledge') || (scope.include?('gaia_calibration') && !e.is_a?(IOError))

        handle_exception(e, level: :warn, operation: 'gaia.skip_invalid_snapshot')
        false
      end

      def validate_owner!(tags:, payload:)
        unless payload.is_a?(Hash) && payload[:identity].is_a?(String) && !payload[:identity].strip.empty?
          raise IOError, 'private snapshot owner missing'
        end

        owner = payload[:identity_key]
        unless payload[:agent_tag] == agent_tag && tags.grep(/\Aa:/) == [agent_tag].compact &&
               identity_tags(identity: payload[:identity]).include?(owner) && tags.grep(/\Ai:/) == [owner]
          raise IOError, 'private snapshot scope mismatch'
        end
        return unless tags.include?('behavior')
        return if payload[:domain] && tags.grep(/\Ad:/) == [domain_tag(domain: payload[:domain])]

        raise IOError, 'private behavior domain mismatch'
      end

      def read_tags(row:)
        raise IOError, 'invalid private snapshot' unless row.is_a?(Hash)

        tags = row[:tags].is_a?(String) ? Legion::JSON.load(row[:tags]) : row[:tags]
        raise IOError, 'invalid private snapshot tags' unless tags.is_a?(Array) && tags.all?(String)

        tags
      end

      def erasable_family?(tags:)
        return false if tags.include?('gaia_lifecycle')
        return true if tags.include?('gaia') && tags.include?('response-attribution')
        return true if tags.include?('gaia_calibration') && tags.include?('calibration')
        return true if tags.include?('bond') && tags.include?('relationship_arc')

        tags.include?('self-knowledge') && tags.intersect?(%w[bond behavior])
      end

      def erasure_scope(identity:, store:)
        agent = Legion::Gaia.agent_id
        return unless identity.instance_of?(String) && identity.valid_encoding? &&
                      agent.instance_of?(String) && agent.valid_encoding?

        database = Legion::Data::Local.connection
        return unless database

        { identity: identity.dup.freeze, origin: identity, agent: agent.dup.freeze, database: database,
          knowledge: Legion::Data::Model::Local::Apollo::Knowledge.on(database: database), store: store }.freeze
      end

      def erasure_scope_current?(scope:)
        scope[:origin] == scope[:identity] && Legion::Gaia.agent_id == scope[:agent] &&
          apollo_local?(store: scope[:store]) && scope[:store].started? && Legion::Data::Local.connected? &&
          Legion::Data::Local.connection.equal?(scope[:database])
      end

      # This exact 0.10 tag contract proves presence, never installation ownership.
      # Dataset#empty? selects a literal only; expired snapshots remain eligible.
      def legacy_owner_entries?(scope:)
        owner = "i:#{Digest::SHA256.hexdigest(scope[:identity])[0, 62]}"
        families = [%w[self-knowledge bond], %w[self-knowledge behavior], %w[gaia_calibration],
                    %w[gaia response-attribution], %w[bond relationship_arc]]
        scope[:database].transaction(savepoint: true, rollback: :reraise) do
          families.any? do |tags|
            raise IOError, 'historical store changed' unless erasure_scope_current?(scope: scope)

            !scope[:knowledge].tracker_snapshots(tags: tags + [owner]).empty?
          end
        end
      end

      def owned_entry?(row:, identity:)
        tags = read_tags(row: row)
        return false unless erasable_family?(tags: tags)

        payload = Legion::JSON.load(row[:content])
        validate_owner!(tags: tags, payload: payload)
        payload[:identity] == identity.to_s
      end
    end

    module TrackerPersistence
      extend Legion::Logging::Helper
      extend Legion::Gaia::TrackerOwnership

      STORAGE_ERRORS = [IOError, SystemCallError, Timeout::Error, Sequel::Error, Legion::JSON::ParseError].freeze

      @trackers = Concurrent::Map.new
      @writes = Concurrent::Map.new
      @last_flush_at = Concurrent::AtomicReference.new
      @hydration = Concurrent::AtomicReference.new

      module_function

      def register_tracker(tracker:, tags:, name:, **)
        @trackers[name] = { tracker: tracker, tags: tags }.freeze
      end

      def unregister_tracker(name:, tracker: nil, **)
        return @trackers.delete(name) unless tracker

        entry = @trackers[name]
        @trackers.delete_pair(name, entry) if entry && entry[:tracker].equal?(tracker)
      end

      def registered_trackers(**)
        @trackers.each_pair.to_h
      end

      def flush_dirty(store: nil, **)
        return false unless store

        results = registered_trackers.values.map do |entry|
          tracker = entry[:tracker]
          !tracker.dirty? || flush_tracker(tracker: tracker, store: store)
        rescue *STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.flush_dirty')
          false
        end
        acknowledge_flush(results: results)
      end

      def flush_all(store: nil, **)
        return false unless store

        results = registered_trackers.values.map { |entry| flush_tracker(tracker: entry[:tracker], store: store) }
        acknowledge_flush(results: results)
      end

      def acknowledge_flush(results:, **)
        acknowledged = results.all?
        @last_flush_at.set(Time.now.utc) if acknowledged
        log.debug do
          "action=flush trackers=#{results.size} acknowledged=#{acknowledged} pending=#{results.count(false)}"
        end
        acknowledged
      end
      private_class_method :acknowledge_flush

      def hydrate_all(store: nil, **)
        attempt = { at: store && Time.now.utc, ready: false }.freeze
        @hydration.set(attempt)

        # Barriers must be loaded before any private tracker can restore data.
        return false unless Legion::Gaia::BondRegistry.hydrate_lifecycle(store: store)

        results = registered_trackers.values.map do |entry|
          entry[:tracker].from_apollo(store: store) != false
        rescue *STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.hydrate_all')
          false
        end
        ready = results.all? && @hydration.compare_and_set(attempt, attempt.merge(ready: true).freeze)
        log.info("action=restore_trackers ready=#{ready} trackers=#{results.size} failed=#{results.count(false)}")
        ready
      end

      def hydration_due?(**)
        state = @hydration.get
        return true unless state && state[:at]

        !state[:ready] && Time.now.utc - state[:at] >= Legion::Settings[:gaia][:persistence][:flush_interval]
      end

      def last_flush_at(**)
        @last_flush_at.get
      end

      def should_flush?(**)
        last = last_flush_at
        !last || Time.now.utc - last >= Legion::Settings[:gaia][:persistence][:flush_interval]
      end

      def reset!(**)
        @trackers.clear
        @last_flush_at.set(nil)
        @hydration.set(nil)
      end

      def flush_tracker(tracker:, store:, **)
        return false unless store && Legion::Gaia::BondRegistry.lifecycle_ready?

        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
        revision = tracker.dirty_revision
        entries = tracker.to_apollo_entries
        results = entries.map do |entry|
          write_entry(entry: entry, store: store) { tracker.dirty_revision == revision }
        end
        log.debug do
          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
          "action=save_tracker tracker=#{tracker.is_a?(Module) ? tracker.name : tracker.class.name} " \
            "revision=#{revision} entries=#{entries.size} accepted=#{results.count(true)} duration_ms=#{elapsed}"
        end
        return false unless results.all?

        # Keep legacy trackers dirty unless they can acknowledge a specific revision.
        tracker.mark_clean!(revision: revision) unless revision.nil?
        true
      rescue *STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.flush_tracker',
                            tracker_class: tracker.class.to_s)
        false
      end

      # Apollo replaces one exact set of tags. Never wait for a background
      # flush or acknowledge a revision that still needs a subsequent write.
      def write_entry(entry:, store:, **)
        payload = validate_write!(entry: entry, store: store)
        key = entry.fetch(:tags).uniq.sort.freeze
        return false if @writes.put_if_absent(key, payload.fetch(:identity_key))

        begin
          return false unless writable?(tags: key, payload: payload)
          return false if block_given? && !yield

          result = store.write_entry(
            content: entry.fetch(:content), tags: entry.fetch(:tags), **entry.slice(:confidence, :expires_at),
            source_channel: 'gaia', access_scope: 'private',
            identity_canonical_name: nil, identity_principal_id: nil, identity_id: nil
          )
          success = result == true || (result.is_a?(Hash) && result[:success] == true && !result[:error])
          log.warn('TrackerPersistence write was not acknowledged') unless success
          success && writable?(tags: key, payload: payload)
        ensure
          @writes.delete(key)
        end
      end

      def writable?(tags:, payload:, **)
        return false unless payload[:agent_tag] == agent_tag
        return true if tags.include?('gaia_lifecycle')
        return true if tags.include?('response-attribution') && payload[:erased] == true

        !Legion::Gaia::BondRegistry.blocked?(identity: payload[:identity])
      end
      private_class_method :writable?

      def record_order(entry:, **)
        [entry[:updated_at].to_s, entry[:created_at].to_s, entry[:id].to_i, entry[:content].to_s]
      end

      # Apollo owns the atomic removal of index entries and source links.
      # GAIA checks the family and payload under that same transaction.
      def erase_identity_entries(identity:, store:, **)
        unless apollo_local?(store: store) && agent_tag && Legion::Data::Local.connected?
          return { erased: false, durable: false, reason: :local_erasure_unavailable }
        end

        scope = erasure_scope(identity: identity, store: store)
        unless scope && !scope[:identity].strip.empty? && erasure_scope_current?(scope: scope)
          return { erased: false, durable: false, reason: :legacy_coverage_unknown }
        end

        identity = scope[:identity]

        # The durable revocation already rejects new snapshots. A writer
        # accepted before it must finish before erasure can be acknowledged.
        # Concurrent::Map#value? compares object identity. The decoded key
        # and the freshly computed tag are different strings with equal bytes.
        owner = identity_tag(identity: identity)
        if @writes.values.intersect?(identity_tags(identity: identity))
          return { erased: false, durable: false, reason: :snapshot_in_flight }
        end

        result = store.delete_gaia_entries(tags: [agent_tag, owner]) do |row|
          owned_entry?(row: row, identity: identity)
        end
        unless result.is_a?(Hash) && result[:success] == true && result[:count].is_a?(Integer) && result[:count] >= 0
          return { erased: false, durable: false, reason: :local_erasure_failed }
        end

        reason = erasure_coverage(scope: scope)
        if reason
          return { erased: false, durable: false, scoped_erased: true, count: result[:count],
                   reason: reason }
        end

        log.info("action=erase_snapshots count=#{result[:count]} durable=true")
        { erased: true, durable: true, count: result[:count] }
      rescue *STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.erase_identity_entries')
        { erased: false, durable: false, reason: :local_erasure_failed }
      end

      def erasure_coverage(scope:, **)
        return :legacy_coverage_unknown unless erasure_scope_current?(scope: scope)
        return :historical_key_encoding if historical_owner_entries?(identity: scope[:identity], store: scope[:store])

        present = legacy_owner_entries?(scope: scope)
        return :legacy_coverage_unknown unless erasure_scope_current?(scope: scope)
        return :snapshot_in_flight if @writes.values.intersect?(identity_tags(identity: scope[:identity]))

        :legacy_snapshots_present if present
      rescue *STORAGE_ERRORS => e
        failure = Legion::Apollo::Helpers::GaiaState::PrivateError.new(error_class: e.class.name)
        handle_exception(failure, level: :warn, operation: 'gaia.tracker_persistence.erasure_coverage')
        :legacy_coverage_unknown
      end
      private_class_method :erasure_coverage

      # A scoped historical read proves incomplete coverage, not deletion authority.
      def historical_owner_entries?(identity:, store:, **)
        families = [%w[self-knowledge], %w[gaia_calibration], %w[gaia response-attribution], %w[bond relationship_arc]]
        (identity_tags(identity: identity) - [identity_tag(identity: identity)]).any? do |owner|
          families.any? do |tags|
            entries_for(store: store, tags: tags + [owner]).any? { |row| owned_entry?(row: row, identity: identity) }
          end
        end
      end
      private_class_method :historical_owner_entries?
    end
    private_constant :TrackerOwnership
  end
end
