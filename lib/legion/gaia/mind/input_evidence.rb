# frozen_string_literal: true

require 'time'
require 'date'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Only the admitted input supplies these values. Interpretation fields
      # never replace the original event, occurrence or human owner.
      module InputEvidence
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        FIELDS = %i[evidence_ref occurred_at speaker].freeze

        def self.projection(state:, token:, received_at: nil, **)
          occurred_at = received_at.getutc.iso8601(9) if received_at.is_a?(::Time)
          { evidence_ref: token, occurred_at: occurred_at, speaker: state[:owner] }
        end

        def self.valid?(row:, owner:, **)
          return true unless row.keys.intersect?(FIELDS)
          return false unless (FIELDS - row.keys).empty? && row[:evidence_ref] == row[:id]
          return false unless row[:speaker] == owner

          occurred_at?(value: row[:occurred_at])
        end

        def self.occurred_at?(value:, **)
          return true if value.nil?
          return false unless value.is_a?(String) && value.ascii_only?

          parts = /\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,9})?Z\z/.match(value)
          return false unless parts

          year, month, day, hour, minute, second = parts.captures.map(&:to_i)
          ::Date.valid_date?(year, month,
                             day) && hour.between?(0, 23) && minute.between?(0, 59) && second.between?(0, 60)
        end

        private

        def learn_admitted_conversation(state:, profile:, turn:, token:, conversation:, interpretation:, metadata:,
                                        delivered:, imprint:, **)
          source = Legion::Gaia::Mind::InputEvidence.projection(state:, token:, received_at: metadata[:received_at])
          learn_conversation(profile, turn, token, conversation, interpretation, delivered, imprint:, **source)
          source
        end

        def retain_interpretation_receipt!(status:, state:, profile:, token:, turn:, interpretation:, metadata:,
                                           source:, queued:, **)
          return unless queued

          status.merge!(interpretation_receipt(state:, profile:, token:, turn:, interpretation:, metadata:, **source))
        end

        def learn_original_interpretation(profile:, state:, token:, key:, turn:, **)
          imprint = Legion::Gaia::Mind::Experience.imprint_for(state:)
          occurred_at = key[:occurred_at] if key[:evidence_ref]
          profile.partnership.learn(turn:, conversation: key[:conversation], token:, imprint:,
                                    evidence_ref: token, occurred_at:, speaker: state[:owner])
        end

        # Keep the original event metadata with the existing queued receipt.
        def interpretation_receipt(state:, profile:, token:, turn:, interpretation:, metadata:,
                                   evidence_ref: nil, occurred_at: nil, speaker: nil, **)
          key = interpretation.slice(:policy, :revision, :conversation, :amendment_digest).merge(
            domain: turn[:domain],
            forecast: profile.pending_forecast,
            preferences: turn[:preferences].map { |item| item.slice(:domain, :scope, :task) },
            signals: turn[:signals].map { |item| item.slice(:domain, :focus, :scope, :kind) }
          )
          key.merge!(evidence_ref: evidence_ref, occurred_at: occurred_at, speaker: speaker) if evidence_ref
          key[:contact_clock] = contact_clock if clock_contact?(turn:, metadata:)
          revision = interpretation_revision(state:, profile:, key:, token:, observations: state[:observations])
          key = ::Ractor.make_shareable(key, copy: true)
          key = key.merge(boot: Legion::Gaia.memory_snapshot_scope&.fetch(:generation)).freeze if @installation
          { interpretation_key: key, interpretation_revision: revision.freeze }
        end

        # Both interpreted knowledge and the original source bind this reply.
        def interpretation_revision(state:, profile:, key:, token:, observations:,
                                    revision: profile.partnership.revision(conversation: key[:conversation]))
          context = profile.context
          events = %i[choices episodes outcomes release_measurements].map { |field| context.dig(field, -1, :id) }
          @store.digest(parts: [state[:owner], state[:generation], context[:key], context[:work_epoch],
                                state[:history_epoch], revision, key.except(:boot), token, observations,
                                context.dig(:agenda, :recent_ids, -1), events])
        end

        def interpretation_context(state:, input:)
          return unless state && state[:generation] == input[:generation]
          return unless input[:observations].is_a?(Integer) && input[:observations].between?(1, state[:observations])

          context = state[:contexts].find { |row| row[:key] == input[:scope] }
          key = input.fetch(:interpretation_key)
          last = context&.dig(:last_inputs)&.find { |entry| entry[:conversation] == key[:conversation] }
          return unless last && last[:id] == input[:event_id]

          fields = Legion::Gaia::Mind::InputEvidence::FIELDS
          context if last.slice(*fields) == key.slice(*fields)
        end
      end
    end
  end
end
