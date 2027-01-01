# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'sequel'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/data/local'
require 'legion/logging/helper'
require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/agentic/memory/work_repository'
require 'legion/gaia/mind/store_persistence'
require 'legion/gaia/mind/attachment'
require 'legion/gaia/mind/attention'
require 'legion/gaia/mind/bond_evidence'
require 'legion/gaia/mind/pending_tick'
require 'legion/gaia/mind/dream_review'
require 'legion/gaia/mind/release_check'
require 'legion/gaia/mind/preparation'
require 'legion/gaia/mind/partnership'
require 'legion/gaia/mind/retained_question'
require 'legion/gaia/mind/future_records'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      # Validate the private envelope before yielding it to a consumer. The Self
      # and Executive providers validate their own versioned payloads on restore.
      module StoredState
        include Legion::Logging::Helper

        DIGEST = /\A[0-9a-f]{64}\z/
        CHOICE_ID = /\A[0-9a-f]{64}(?:\.\d+)?\z/
        FLAGS = [true, false].freeze

        private

        def input_source_current?(owner:, evidence_ref:, **)
          evidence_ref.nil? || (digest_key?(evidence_ref) && marks(owner).where(event_key: evidence_ref).any?)
        end

        # Preserve the full established lineage without moving rows or choosing
        # between competing encodings of the same installation.
        def existing_key_format
          observations = Legion::Data::Model::Local::Gaia::Observation.on(database: @db)
          formats = Legion::Gaia::KeyEncoding::FORMATS.select do |format|
            key = Legion::Gaia::KeyEncoding.digest(parts: ['agent', @agent_id], format: format)
            @minds.on(database: @db).where(agent_key: key).any? || observations.where(agent_key: key).any?
          end
          raise IOError, 'conflicting GAIA key encodings' if formats.size > 1

          formats.first || :compact
        end

        def learning_enabled?(removal:)
          config = Legion::Settings[:gaia]
          config[:enabled] == true && (config[:learning][:enabled] == true || removal)
        end

        def legacy_feedback_conflict(identity:, state:, event:, project_key:)
          return unless project_key
          return unless observed?(identity: identity, event: event)

          token = digest(parts: event)
          matches = state.fetch(:contexts).select do |row|
            row[:reference_epoch] == token || Array(row.dig(:knowledge, :seen)).include?(token) ||
              Array(row.dig(:agenda, :recent)).include?(token) ||
              Array(row.dig(:agenda, :goals)).any? { |goal| goal[:closed_by] == token }
          end
          return { recorded: false, reason: :ambiguous_legacy_feedback } unless matches.one?
          return unless matches.first[:key] == project_key

          { recorded: false, reason: :duplicate }
        end

        def valid_state?(state, key)
          return false unless state.is_a?(Hash) && state[:schema].eql?(Legion::Gaia::Mind::Store::SCHEMA)
          return false unless digest_key?(key) && state[:owner] == key && state[:generation] == generation(key)
          return false unless count?(state[:observations]) && count?(state[:created_at])
          return false if state.key?(:self) && !state[:self].is_a?(Hash)
          return false if state.key?(:history_epoch) && !digest_key?(state[:history_epoch])

          return false unless valid_contexts?(state[:contexts])
          return false unless valid_contact_state?(state: state)

          state[:contexts].all? do |context|
            Legion::Gaia::Mind::Partnership.new(store: self, state: state, context: context).valid?
          end
        end

        def valid_contact_state?(state:)
          exposure = state[:contexts].sum { |context| context.fetch(:domain_counts, {}).values.sum }
          return false if exposure > state[:observations]

          Legion::Gaia::Mind::BondEvidence.valid?(state: state) &&
            Legion::Gaia::Mind::Attachment.valid?(state: state) &&
            Legion::Gaia::Mind::PendingTick.valid?(state: state)
        end

        def valid_contexts?(contexts)
          return false unless contexts.is_a?(Array) && contexts.size <= Legion::Gaia::Settings::MIND_PROJECT_LIMIT + 1
          return false unless contexts.all? { |context| valid_context?(context) }

          keys = contexts.map { |ctx| ctx[:key] }
          keys.uniq == keys && keys.count { |item| item != 'global' } <= Legion::Gaia::Settings::MIND_PROJECT_LIMIT
        end

        def valid_context?(context)
          return false unless context.is_a?(Hash) && FLAGS.include?(context[:pending])
          return false unless Legion::Gaia::Mind::Attention.valid_counts?(context: context)
          return false unless context[:key] == 'global' || digest_key?(context[:key])
          return false if context.key?(:work_due) && !count?(context[:work_due])
          return false if context.key?(:agenda) && !context[:agenda].is_a?(Hash)
          return false if context.key?(:reference_epoch) && !digest_key?(context[:reference_epoch])
          return false unless valid_work_state?(context: context)
          return false unless Legion::Gaia::Mind::RetainedQuestion.valid_context?(context: context, store: self)

          valid_records?(context: context)
        end

        def valid_work_state?(context:)
          return false if context.key?(:eligibility_revision) && !digest_key?(context[:eligibility_revision])
          return false if context.key?(:goal_retry_revision) && !digest_key?(context[:goal_retry_revision])
          return false if context.key?(:excluded_source_checks) && !valid_check_ids?(context[:excluded_source_checks])

          Legion::Gaia::Mind::ReleaseCheck.valid?(context: context) &&
            Legion::Extensions::Agentic::Executive::GoalManagement::WorkCycle.valid_operation?(context: context) &&
            Legion::Gaia::Mind::DreamReview.valid_history?(context: context) && follow_up_data?(context)
        end

        def valid_records?(context:)
          records?(context[:preferences]) { |entry| valid_preference?(entry) } &&
            records?(context[:choices]) { |entry| valid_choice?(entry) } &&
            records?(context[:outcomes]) { |entry| valid_outcome?(entry) } &&
            records?(context[:consumed]) { |id| digest_key?(id) } &&
            records?(context[:prepared]) { |entry| valid_preparation?(entry) }
        end

        def follow_up_data?(context)
          threads = context.fetch(:threads, [])
          episodes = context.fetch(:episodes, [])
          return false unless records?(threads) { |row| valid_topic?(row) && count?(row[:at]) && valid_forecast?(row) }

          records?(episodes) do |row|
            valid_topic?(row) && row[:source] == 'human' && digest_key?(row[:id]) && valid_focus?(row[:follow_up]) &&
              valid_forecast?(row)
          end
        end

        def valid_forecast?(row)
          return !row.key?(:horizon_seconds) unless row.key?(:forecast_id)
          return false unless digest_key?(row[:forecast_id]) && count?(row[:at])
          return false unless row.values_at(:baseline, :candidate).all? { |focus| focus.nil? || valid_focus?(focus) }
          return false unless records?(row[:evidence_ids]) { |id| digest_key?(id) } && row[:evidence_ids].size <= 4

          horizon = row.fetch(:horizon_seconds, Legion::Gaia::Mind::Store::LEGACY_FORECAST_SECONDS)
          return false unless horizon.is_a?(Integer) && horizon.positive?
          return true unless row[:follow_up]

          count?(row[:observed_at]) && (row[:observed_at] - row[:at]).between?(0, horizon)
        end

        def valid_topic?(row)
          row.is_a?(Hash) && valid_domain?(row[:task]) && digest_key?(row[:conversation]) &&
            (row[:predicted].nil? || valid_focus?(row[:predicted]))
        end

        def valid_domain?(domain)
          Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS.include?(domain)
        end

        def valid_focus?(focus)
          Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.key?(focus)
        end

        def records?(entries, &)
          entries.is_a?(Array) && entries.size <= Legion::Gaia::Settings::MIND_RECORD_LIMIT && entries.all?(&)
        end

        def count?(value)
          value.is_a?(Integer) && value.between?(0, (2**63) - 1)
        end

        def digest_key?(value)
          value.is_a?(String) && value.ascii_only? && DIGEST.match?(value)
        end

        def valid_check_ids?(ids)
          ids.is_a?(Array) && ids.size.between?(1, Legion::Gaia::Settings::MIND_RECORD_LIMIT) &&
            ids.all? { |id| digest_key?(id) }
        end

        def unmarked_checks(owner:, event_ids:, **)
          entries = event_ids.uniq.to_h { |id| [id, digest(parts: ['release_check', id])] }
          existing = marks(owner).where(event_key: entries.values).select_map(:event_key)
          entries.reject { |_, key| existing.include?(key) }
        end

        def valid_preference?(item)
          return false unless item.is_a?(Hash) && digest_key?(item[:id])
          return false if item.key?(:fact_id) && !digest_key?(item[:fact_id])

          values = Legion::Extensions::Agentic::Language::PartnerSignals::STYLE[item[:domain]]
          return false unless values
          return false unless %w[standing project].include?(item[:scope])
          return false if item[:task] && !valid_domain?(item[:task])
          return item[:value].nil? if item[:operation] == 'revoke'

          item[:operation] == 'set' && values.key?(item[:value])
        end

        def valid_choice?(item)
          return false unless item.is_a?(Hash) && item[:source] == 'human' && valid_domain?(item[:task])
          return false unless item[:id].is_a?(String) && item[:id].ascii_only? && CHOICE_ID.match?(item[:id])
          return valid_focus?(item[:action]) && %w[accepted rejected].include?(item[:outcome]) if item.key?(:action)

          valid_focus?(item[:winner]) && valid_focus?(item[:loser]) && item[:winner] != item[:loser]
        end

        def valid_outcome?(item)
          return false unless item.is_a?(Hash) && item[:source] == 'verified' && digest_key?(item[:id])

          time = item[:at]
          time.is_a?(Numeric) && time.finite? && time >= 0 && FLAGS.include?(item[:success]) &&
            valid_domain?(item[:task]) && valid_focus?(item[:focus]) &&
            Legion::Gaia::Mind::Preparation::METHODS.key?(item[:method])
        end

        def valid_preparation?(item)
          return false unless item.is_a?(Hash) && valid_domain?(item[:task]) && valid_focus?(item[:focus])

          return Legion::Gaia::Mind::FutureRecords.preparation?(row: item) if item.is_a?(Hash) && item.key?(:v)

          legacy_preparation?(item)
        end

        def legacy_preparation?(item)
          return false unless item.is_a?(Hash) && item[:status] == 'prepared' && digest_key?(item[:goal_id])
          return false if item[:method] && !Legion::Gaia::Mind::Preparation::METHODS.key?(item[:method])
          return false if item[:method_evidence] && !digest_key?(item[:method_evidence])
          return false unless item.values_at(:question, :first_check).all?(String)

          counts = item.values_at(:revision, :evidence_count, :attempts, :successes)
          counts.all? { |count| count?(count) } && item[:successes] <= item[:attempts]
        end
      end

      # The transaction owns both the deduplication marker and the state change.
      # A process dying during either leaves no accepted-but-unlearned turn.
      class Store
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::StoredState
        include Legion::Extensions::Agentic::Memory::WorkRepository
        include Legion::Gaia::Mind::StorePersistence

        class InvalidSnapshot < Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot; end
        class InvalidUpdate < IOError; end

        SCHEMA = 1
        # Version 1 records written before issuance windows were persisted
        # always used a one-hour deadline, independent of today's policy.
        LEGACY_FORECAST_SECONDS = 3600

        class << self
          include Legion::Logging::Helper

          def migrations_path(**) = File.expand_path('local_migrations', __dir__)

          def open(agent_id: nil, **, &)
            return unless Legion::Data::Local.connected?

            Legion::Data::Local.register_migrations(name: :gaia_mind, path: migrations_path)
            database = Legion::Data::Local.connection
            new(database: database, agent_id: agent_id, &) if database
          end

          def valid_id?(value:, **)
            value.is_a?(String) && value.bytesize.between?(1, 512) && value.valid_encoding? &&
              (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
              !value.strip.empty? && !%w[default anonymous unknown].include?(value.downcase.strip)
          end
        end

        def initialize(database:, agent_id: nil, **, &authority)
          raise ArgumentError, 'invalid agent identity' unless agent_id.nil? || self.class.valid_id?(value: agent_id)

          require 'legion/gaia/mind/models'
          @authority = authority
          @db = database
          @minds = Legion::Data::Model::Local::Gaia::Mind
          # An operator can disable automatic migrations. Verify this handle's
          # schema before writing an installation ID or accepting a private turn.
          @minds.on(database: database).select(:agent_key, :owner_key, :snapshot, :revision, :pending,
                                               :blocked, :updated_at, :work_due).columns!
          Legion::Data::Model::Local::Gaia::Observation.on(database: database)
                                                       .select(:agent_key, :owner_key, :event_key).columns!
          @installation = installation_id
          @agent_id = (agent_id || @installation).dup.freeze
          @key_format = existing_key_format
          @agent_key = digest(parts: ['agent', @agent_id])
        end

        def agent_id(**) = @agent_id

        def current?(**) = Legion::Data::Local.connected? && @db.equal?(Legion::Data::Local.connection)

        def generation_for_erasure(identity:, **) = generation(owner_key(identity: identity))

        def next_measurement_owner(after: nil, **)
          eligible = work_rows
          eligible = eligible.where(Sequel[:owner_key] > after) if after
          key = eligible.order(:owner_key).get(:owner_key)
          { owner: key, generation: generation(key) } if key
        end

        def work_due?(prepare_only:, now: Time.now.to_i, **)
          !work_rows.where(pending: true).empty? || (!prepare_only && !work_rows.where(Sequel[:work_due] <= now).empty?)
        end

        def owner_key(identity:, **)
          raise ArgumentError, 'invalid partner identity' unless self.class.valid_id?(value: identity)

          digest(parts: ['person', @agent_key, identity]).freeze
        end

        def digest(parts:, **) = Legion::Gaia::KeyEncoding.digest(parts: parts, format: @key_format)

        def read(identity:, empty: false, **)
          return unless authorized?(identity: identity, capability: :read)

          key = owner_key(identity: identity)
          row = rows(key).first
          return initial_state(key) if !row && empty == true
          return unless row && !row[:blocked]

          decode_snapshot(row: row)
        end

        # Stable even when the adapter asks before the first turn. A fresh
        # installation or an explicit new relationship gets a different key.
        def partner_scope(identity:, **)
          read(identity: identity, empty: true)&.fetch(:generation)
        end

        def dialogue_scope(identity:, **)
          state = read(identity: identity, empty: true)
          state && (state[:history_epoch] || state[:generation])
        end

        # Avoid even asking a provider about retried input. update performs
        # the definitive replay check again in its commit transaction.
        def observed?(identity:, event:, replay_key: nil, **)
          return false unless authorized?(identity: identity, capability: :read)

          keys = [digest(parts: event), replay_key && digest(parts: ['replay', replay_key])].compact
          marks(owner_key(identity: identity)).where(event_key: keys).any?
        end

        def update(identity:, event: nil, replay_key: nil, retry_digest: nil, evidence_ref: nil, **, &)
          transact(identity: identity, event: event, replay_key: replay_key, retry_digest: retry_digest,
                   evidence_ref: evidence_ref, &)
        end

        # Pausing collection leaves a narrow path for confirmed owner removals.
        def feedback(identity:, kind:, evidence_id:, outcome:, confirm:, project: nil, **)
          raise ArgumentError, 'invalid feedback kind' unless %w[concept goal].include?(kind)

          removal = outcome.to_s == 'forgotten' && confirm == true
          event = [kind, evidence_id]
          project_key = digest(parts: ['project', project]) if project
          marker = project_key ? [*event, project_key] : event
          transact(identity: identity, event: marker, removal: removal) do |state, token|
            legacy_feedback_conflict(identity: identity, state: state, event: event, project_key: project_key) ||
              yield(state, token)
          end
        end

        def transact(identity:, event:, replay_key: nil, retry_digest: nil, evidence_ref: nil, removal: false, **)
          return { recorded: false, reason: :contained } unless authorized?(identity: identity, capability: :learn)

          key = owner_key(identity: identity)
          write_transaction(savepoint: true) do
            next { recorded: false, reason: :learning_paused } unless learning_enabled?(removal: removal)

            row = rows(key).first
            next { recorded: false, reason: :unfamiliar } if removal && !row
            next { recorded: false, reason: :identity_blocked } if row && row[:blocked]

            token, keys, proof = event_markers(owner: key, event: event, replay: replay_key, content: retry_digest)
            duplicate = duplicate_event(identity: identity, owner: key, keys: keys, proof: row && proof)
            next duplicate if duplicate
            next { recorded: false, reason: :stale_input_source } unless input_source_current?(owner: key,
                                                                                               evidence_ref:)

            state = row ? decode_snapshot(row: row) : initial_state(key)
            result = yield(state, token)
            next result unless result[:recorded] == true

            unless learning_enabled?(removal: removal) && authorized?(identity: identity, capability: :learn)
              raise InvalidUpdate, 'owner access changed'
            end

            keys.each { |id| marks(key).insert(agent_key: @agent_key, owner_key: key, event_key: id) }
            persist_state!(state: state, row: row, owner: key)
            result
          end
        end
        private :transact

        # A retained reference cannot revive the previous host binding
        # when another agent opens the same local database.
        def authorized?(identity:, capability:, **)
          !@authority || @authority.call(store: self, identity: identity, capability: capability)
        end

        # An accepted proposal may have lost permission before its worker
        # measured anything. A retired measurement retains its replay marker.
        def unmeasured_checks?(identity:, event_ids:, **)
          return false unless valid_check_ids?(event_ids) && authorized?(identity: identity, capability: :read)

          unmarked_checks(owner: owner_key(identity: identity), event_ids: event_ids).any?
        end

        # A local verification receipt and its method grades share one owner
        # transaction. An expired claim may clear pending work without grading.
        def finish_checked_work(owner:, generation:, event_ids:, **)
          return unless valid_check_ids?(event_ids)

          finish_work(owner: owner, generation: generation) do |state|
            fresh = unmarked_checks(owner: owner, event_ids: event_ids)
            result = yield(state, fresh.keys)
            next unless result

            fresh.each_value { |id| marks(owner).insert(agent_key: @agent_key, owner_key: owner, event_key: id) }
            result
          end
        end

        def erase!(identity:, **)
          key = owner_key(identity: identity)
          write_transaction do
            count = marks(key).delete
            values = { blocked: true, pending: false, work_due: nil,
                       snapshot: Legion::JSON.dump({}), updated_at: Time.now.to_i }
            @minds.on(database: @db).insert_conflict(target: %i[agent_key owner_key], update: values)
                  .insert(values.merge(agent_key: @agent_key, owner_key: key))
            { erased: true, durable: true, observations: count }
          end
        end

        private

        # SQLite treats ArgumentError as a driver error. Preserve errors from
        # the transaction body after rollback without unwrapping errors from
        # opening, closing or rolling back the database itself.
        def write_transaction(**)
          failure = acquired = nil
          began = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
          result = @db.transaction(mode: :immediate, **) do
            acquired = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            yield
          rescue ArgumentError => e
            failure = e
            raise
          end
          log.debug do
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - began
            "action=mind_write acquire_ms=#{(acquired - began).round(3)} duration_ms=#{elapsed.round(3)}"
          end
          result
        rescue Sequel::DatabaseError => e
          raise unless failure && e.wrapped_exception.equal?(failure)

          raise failure, cause: failure.cause
        end

        def installation_id
          id = write_transaction do
            installations = Legion::Data::Model::Local::Gaia::Installation.on(database: @db)
            installations.insert_conflict.insert(slot: 1, agent_id: SecureRandom.uuid)
            installations.where(slot: 1).get(:agent_id)
          end
          raise IOError, 'invalid private GAIA installation' unless self.class.valid_id?(value: id)

          id.freeze
        end

        def rows(key)
          @minds.on(database: @db).where(agent_key: @agent_key, owner_key: key)
        end

        def marks(key)
          Legion::Data::Model::Local::Gaia::Observation.on(database: @db)
                                                       .where(agent_key: @agent_key, owner_key: key)
        end

        # Either original key rejects a duplicate. Only the full owner,
        # event, project and text binding can authorize re-advisory.
        def event_markers(owner:, event:, replay:, content:)
          token = event && digest(parts: event)
          keys = [token, replay && digest(parts: ['replay', replay])].compact
          if token && replay && content
            proof = digest(parts: ['same_turn', owner, token, replay, content])
            keys << proof
          end
          [token, keys, proof]
        end

        def duplicate_event(identity:, owner:, keys:, proof:)
          return if keys.empty?

          seen = marks(owner).where(event_key: keys).select_map(:event_key)
          return if seen.empty?
          # A waiting writer must still hold permission to replay a receipt.
          return { recorded: false, reason: :contained } unless authorized?(identity: identity, capability: :learn)

          duplicate = { recorded: false, reason: :duplicate }
          duplicate[:same_turn] = true if proof && (keys - seen).empty?
          duplicate
        end

        def generation(key) = digest(parts: ['relationship', @installation, key])

        def initial_state(key)
          { schema: SCHEMA, owner: key, generation: generation(key), observations: 0,
            contexts: [], created_at: Time.now.to_i }
        end

        def decode_snapshot(row:)
          state = Legion::JSON.load(row[:snapshot])
          return state if valid_state?(state, row[:owner_key])

          raise Legion::Gaia::Mind::Store::InvalidSnapshot, 'invalid private GAIA snapshot'
        rescue Legion::JSON::ParseError
          raise Legion::Gaia::Mind::Store::InvalidSnapshot, 'unreadable private GAIA snapshot', cause: nil
        end

        def encode_snapshot(state:, owner:)
          unless valid_state?(state, owner)
            raise Legion::Gaia::Mind::Store::InvalidUpdate, 'invalid private GAIA update'
          end

          Legion::JSON.dump(state)
        end
      end
      private_constant :StoredState
    end
  end
end
