# frozen_string_literal: true

require 'digest'
require 'monitor'
require 'time'
require 'timeout'
require 'legion/apollo/local'
require 'legion/data/local'
require 'legion/gaia/settings'
require 'legion/json'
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
        key = Legion::JSON.dump([Legion::Gaia.agent_id, identity.to_s])
        "i:#{Digest::SHA256.hexdigest(key)[0, 62]}"
      end

      def domain_tag(domain:, **)
        "d:#{Digest::SHA256.hexdigest(domain.to_s)[0, 62]}"
      end

      # The 0.10 lifecycle key was not agent-bound. Keep only its one-way
      # deny-list, never import its private data or replay another agent's erasure.
      def legacy_barrier_keys(store:, **)
        return {} unless apollo_local?(store: store)

        selector = 'EXISTS (SELECT 1 FROM json_each(local_knowledge.tags) WHERE json_each.value = ?)'
        rows = Legion::Data::Local.connection[:local_knowledge]
                                  .where(source_channel: 'gaia', access_scope: %w[private local])
                                  .where(Sequel.lit(selector, 'gaia_lifecycle'))
        rows.select_map(:tags).each_with_object({}) do |encoded, keys|
          tags = read_tags(row: { tags: encoded })
          next if tags.any?(/\Aa:/)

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
      def entries_for(store:, tags:, **)
        scope = (tags + [agent_tag]).compact.uniq
        raise IOError, 'scoped GAIA storage unavailable' unless store && (!apollo_local?(store: store) || agent_tag)

        result = store.gaia_entries(tags: scope)
        unless result.is_a?(Hash) && result[:success] == true && result[:results].is_a?(Array)
          raise IOError, 'private tracker hydration failed'
        end

        result[:results].select { |row| valid_row?(row: row, scope: scope) }
      end

      private

      def apollo_local?(store:)
        store.equal?(Legion::Apollo::Local)
      end

      def validate_write!(entry:, store:)
        raise IOError, 'scoped GAIA storage unavailable' unless store && (!apollo_local?(store: store) || agent_tag)

        validate_owner!(tags: entry.fetch(:tags), payload: Legion::JSON.load(entry.fetch(:content)))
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

        owner = identity_tag(identity: payload[:identity])
        unless payload[:agent_tag] == agent_tag && tags.grep(/\Aa:/) == [agent_tag].compact &&
               payload[:identity_key] == owner && tags.grep(/\Ai:/) == [owner]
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

        tags.include?('self-knowledge') && tags.intersect?(%w[bond behavior])
      end

      def owned_entries(db:, identity:)
        owner = identity_tag(identity: identity)
        selector = 'EXISTS (SELECT 1 FROM json_each(local_knowledge.tags) WHERE json_each.value = ?)'
        records = db[:local_knowledge].where(source_channel: 'gaia', access_scope: %w[private local])
        records = records.where(Sequel.lit(selector, agent_tag)).where(Sequel.lit(selector, owner))
        records.all.select do |row|
          tags = read_tags(row: row)
          next false unless erasable_family?(tags: tags)

          payload = Legion::JSON.load(row[:content])
          validate_owner!(tags: tags, payload: payload)
          payload[:identity] == identity.to_s
        end
      end
    end

    module TrackerPersistence
      extend Legion::Logging::Helper
      extend Legion::Gaia::TrackerOwnership

      FLUSH_INTERVAL = 300
      STORAGE_ERRORS = [IOError, SystemCallError, Timeout::Error, Sequel::Error, Legion::JSON::ParseError].freeze

      @write_lock = Monitor.new
      @mutex = Mutex.new

      module_function

      def write_lock(**)
        @write_lock
      end

      def register_tracker(name:, tracker:, tags:, **)
        @mutex.synchronize do
          @trackers ||= {}
          @trackers[name] = { tracker: tracker, tags: tags }
        end
      end

      def unregister_tracker(name:, **)
        write_lock.synchronize { @mutex.synchronize { @trackers&.delete(name) } }
      end

      def registered_trackers(**)
        @mutex.synchronize { (@trackers || {}).dup }
      end

      def flush_dirty(store: nil, **)
        return false unless store

        write_lock.synchronize do
          results = registered_trackers.values.map do |entry|
            tracker = entry[:tracker]
            !tracker.dirty? || flush_tracker(tracker: tracker, store: store)
          rescue *STORAGE_ERRORS => e
            handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.flush_dirty')
            false
          end
          @mutex.synchronize { @last_flush_at = Time.now.utc } if results.all?
          results.all?
        end
      end

      def flush_all(store: nil, **)
        return false unless store

        write_lock.synchronize do
          results = registered_trackers.values.map { |entry| flush_tracker(tracker: entry[:tracker], store: store) }
          @mutex.synchronize { @last_flush_at = Time.now.utc } if results.all?
          results.all?
        end
      end

      def hydrate_all(store: nil, **)
        @mutex.synchronize do
          @hydration_succeeded = false
          @last_hydration_attempt_at = Time.now.utc if store
        end

        # Barriers must be loaded before any private tracker can restore data.
        return false unless Legion::Gaia::BondRegistry.hydrate_lifecycle(store: store)

        results = registered_trackers.values.map do |entry|
          entry[:tracker].from_apollo(store: store) != false
        rescue *STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.hydrate_all')
          false
        end
        @mutex.synchronize { @hydration_succeeded = results.all? }
      end

      def hydration_due?(**)
        @mutex.synchronize do
          !@hydration_succeeded &&
            (@last_hydration_attempt_at.nil? || Time.now.utc - @last_hydration_attempt_at >= FLUSH_INTERVAL)
        end
      end

      def last_flush_at(**)
        @mutex.synchronize { @last_flush_at }
      end

      def should_flush?(**)
        @mutex.synchronize { @last_flush_at.nil? || Time.now.utc - @last_flush_at >= FLUSH_INTERVAL }
      end

      def reset!(**)
        @mutex.synchronize do
          @trackers = {}
          @last_flush_at = nil
          @hydration_succeeded = false
          @last_hydration_attempt_at = nil
        end
      end

      def flush_tracker(tracker:, store:, **)
        return false unless store

        write_lock.synchronize do
          return false unless Legion::Gaia::BondRegistry.lifecycle_ready?

          revision = tracker.dirty_revision
          entries = tracker.to_apollo_entries
          results = entries.map { |entry| write_entry(entry: entry, store: store) }
          return false unless results.all?

          # A legacy tracker's unconditional mark_clean! can lose a concurrent update.
          # Keep it dirty until its owner implements revision-aware acknowledgement.
          tracker.mark_clean!(revision: revision) unless revision.nil?
          true
        end
      rescue *STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.flush_tracker',
                            tracker_class: tracker.class.to_s)
        false
      end

      def write_entry(entry:, store:, **)
        validate_write!(entry: entry, store: store)
        result = store.write_entry(
          content: entry.fetch(:content), tags: entry.fetch(:tags), **entry.slice(:confidence, :expires_at),
          source_channel: 'gaia', access_scope: 'private',
          identity_canonical_name: nil, identity_principal_id: nil, identity_id: nil
        )
        success = result == true || (result.is_a?(Hash) && result[:success] == true && !result[:error])
        log.warn('TrackerPersistence write was not acknowledged') unless success
        success
      end

      def record_order(entry:, **)
        [entry[:updated_at].to_s, entry[:created_at].to_s, entry[:id].to_i, entry[:content].to_s]
      end

      # Apollo has no public erasure API. Use its existing Data Local transaction,
      # including the FTS index and source links; never pretend a missing delete worked.
      def erase_identity_entries(identity:, store:, **)
        unless apollo_local?(store: store) && agent_tag && !identity.to_s.strip.empty? && Legion::Data::Local.connected?
          return { erased: false, durable: false, reason: :local_erasure_unavailable }
        end

        write_lock.synchronize do
          db = Legion::Data::Local.connection
          count = 0
          db.transaction do
            owned_entries(db: db, identity: identity).each do |row|
              db.run("DELETE FROM local_knowledge_fts WHERE rowid = #{Integer(row[:id])}")
              db[:local_source_links].where(entry_id: row[:id]).delete if db.table_exists?(:local_source_links)
              count += db[:local_knowledge].where(id: row[:id]).delete
            end
          end
          { erased: true, durable: true, count: count }
        end
      rescue *STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.tracker_persistence.erase_identity_entries')
        { erased: false, durable: false, reason: :local_erasure_failed }
      end
    end
    private_constant :TrackerOwnership
  end
end
