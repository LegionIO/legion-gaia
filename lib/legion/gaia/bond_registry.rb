# frozen_string_literal: true

require 'digest'
require 'time'
require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/bond_persistence'

module Legion
  module Gaia
    module BondRegistry
      extend Legion::Logging::Helper
      extend Legion::Gaia::BondPersistence

      TO_APOLLO_TAGS = %w[self-knowledge bond].freeze
      LIFECYCLE_TAGS = %w[gaia_lifecycle].freeze
      BLOCKED_STATES = %i[terminating terminated revoked].freeze

      @bonds = {}
      @bond_states = {}
      @legacy_barriers = {}
      @revision = 0
      @clean_revision = 0
      @lifecycle_ready = true
      @mutex = Mutex.new

      module_function

      def register(identity:, bond: nil, role: nil, **attributes)
        identity = identity.to_s.dup.freeze
        raise ArgumentError, 'identity is required' if identity.strip.empty?

        attributes = registration_attributes(**attributes)
        effective_bond = (bond || role || :unknown).to_sym
        readable = effective_bond != :unknown || familiarity_readable?
        @mutex.synchronize do
          return nil if blocked?(identity: identity)

          existing = @bonds[identity]
          return nil if existing&.dig(:automatic) && !readable

          if existing && !(existing[:automatic] && effective_bond != :unknown)
            update_registration(existing: existing, bond: effective_bond, attributes: attributes)
          else
            attributes[:origin] ||= :provisional if effective_bond == :partner
            @bonds[identity] = attributes.merge(identity: identity, bond: effective_bond, role: effective_bond,
                                                since: Time.now.utc)
          end
          @revision += 1
          snapshot(value: @bonds[identity])
        end
      end

      def entry(identity:, **)
        value, store = @mutex.synchronize { [snapshot(value: @bonds[identity.to_s]), @familiarity_store] }
        return if value&.dig(:automatic) && (!familiarity_readable?(store: store) || blocked?(identity: identity))
        return value if value || !store

        # A first accepted turn may have committed before the first tracker
        # flush. The private owner digest is only resolved for this principal.
        recover_familiarity(identity: identity, store: store)
      end

      def bond(identity:, **)
        return :unknown if blocked?(identity: identity)

        entry(identity: identity)&.dig(:bond) || :unknown
      end

      def role(identity:, **)
        bond(identity: identity)
      end

      def channel_identity(identity:, **)
        return nil if blocked?(identity: identity)

        value = entry(identity: identity)
        value && (value[:channel_identity] || value[:identity])
      end

      # Legion LLM's advisory step passes the caller identity positionally.
      def partner?(caller_identity = nil, identity: caller_identity, **)
        return false if identity.nil? || blocked?(identity: identity)

        value = entry(identity: identity)
        return false unless value && value[:bond] == :partner

        value[:strength].to_f >= Legion::Settings[:gaia][:partner][:partner_threshold]
      end

      def all_bonds(**)
        readable = familiarity_readable?
        @mutex.synchronize do
          @bonds.values.filter_map do |value|
            next if value[:automatic] && (!readable || blocked?(identity: value[:identity]))

            snapshot(value: value)
          end
        end
      end

      def record_channel(identity:, channel_id:, channel_identity: nil, **)
        readable = familiarity_readable?
        @mutex.synchronize do
          return nil if blocked?(identity: identity)

          value = @bonds[identity.to_s]
          return nil unless value
          return nil if value[:automatic] && !readable

          value[:last_channel] = channel_id.to_sym if channel_id
          value[:preferred_channel] ||= channel_id&.to_sym
          value[:channel_identity] ||= channel_identity&.to_s&.dup
          @revision += 1
          snapshot(value: value)
        end
      end

      def partner_entry(**)
        threshold = Legion::Settings[:gaia][:partner][:partner_threshold]
        partners = all_bonds.select do |value|
          next false if blocked?(identity: value[:identity])

          !value[:automatic] && value[:bond] == :partner && value[:strength].to_f >= threshold
        end
        partners.sort_by! { |value| [-value[:strength], value[:since], value[:identity]] }
        partners.find { |value| value[:channel_identity] } || partners.find do |value|
          value[:priority] == :primary
        end || partners.first
      end

      def reinforce(identity:, direct_address: false, new_channel: false, multiplier: 1.0, **)
        readable = familiarity_readable?
        @mutex.synchronize do
          return nil if blocked?(identity: identity)

          value = @bonds[identity.to_s]
          return nil unless value
          return readable ? snapshot(value: value) : nil if value[:automatic]

          partner = Legion::Settings[:gaia][:partner]
          weight = 1.0
          weight *= partner[:direct_address_weight] if direct_address
          weight *= partner[:corroboration_weight] if new_channel
          rate = partner[:r_amount]
          value[:strength] = (value[:strength] + (rate * (1 - value[:strength]) * weight * multiplier)).clamp(0.0, 1.0)
          value[:reinforcement_count] += 1
          value[:last_reinforced] = Time.now.utc
          value[:origin] = :earned if value[:origin] == :provisional && value[:strength] >= partner[:partner_threshold]
          @revision += 1
          snapshot(value: value)
        end
      end

      def apply_decay(**)
        rate = Legion::Settings[:gaia][:partner][:identity_decay_rate]
        @mutex.synchronize do
          @bonds.each_value do |value|
            next if value[:automatic] || blocked?(identity: value[:identity])

            value[:strength] = (value[:strength] * (1 - rate)).clamp(0.0, 1.0)
          end
          @revision += 1 unless @bonds.empty?
        end
      end

      def dirty?(**) = @mutex.synchronize { @revision != @clean_revision }

      def dirty_revision(**) = @mutex.synchronize { @revision }

      def mark_clean!(revision: dirty_revision, **)
        @mutex.synchronize { @clean_revision = revision if @revision == revision }
      end

      def lifecycle_identities(**) = @mutex.synchronize { @bond_states.keys.dup }

      # The private SQLite event and a periodic bond snapshot have different
      # lifetimes. An interrupted first turn may have durable work with no
      # cached bond yet. Always honor the revocation ledger. A legacy hashed
      # barrier needs a known identity before it can be ruled out.
      def authorized_owner?(**, &)
        @mutex.synchronize do
          return false unless @lifecycle_ready
          return false if @bond_states.keys.any?(&)
          return true if @legacy_barriers.empty?

          identity = @bonds.keys.find(&)
          identity && !blocked?(identity: identity)
        end
      end

      def erase_partner!(identity:, **)
        @mutex.synchronize do
          removed = @bonds.delete(identity.to_s)
          @revision += 1 if removed
          { erased: true, count: removed ? 1 : 0, durable: false }
        end
      end

      # In-memory barrier only. Privacy operations must call persist_lifecycle.
      def record_bond_state!(identity:, state:, **)
        raise ArgumentError, 'invalid lifecycle barrier' unless BLOCKED_STATES.include?(state.to_sym)

        @mutex.synchronize { @bond_states[identity.to_s] = state.to_sym }
      end

      def bond_state(identity:, **)
        unless @legacy_barriers.empty?
          legacy_key = "i:#{Digest::SHA256.hexdigest(identity.to_s)[0, 62]}"
          return :revoked if @legacy_barriers[legacy_key]
        end

        @bond_states[identity.to_s]
      end

      def blocked?(identity:, **)
        !@lifecycle_ready || BLOCKED_STATES.include?(bond_state(identity: identity))
      end

      def lifecycle_ready?(**) = @lifecycle_ready == true

      def mark_lifecycle_unavailable!(**)
        @mutex.synchronize { @lifecycle_ready = false }
      end

      def terminating?(identity:, **) = @bond_states[identity.to_s] == :terminating

      def terminated?(identity:, **) = @bond_states[identity.to_s] == :terminated

      def reset!(**)
        @mutex.synchronize do
          @bonds = {}
          @familiarity_store = nil
          @bond_states = {}
          @legacy_barriers = {}
          @revision = 0
          @clean_revision = 0
          @lifecycle_ready = true
        end
      end

      def registration_attributes(priority: :normal, channel_identity: nil, preferred_channel: nil, last_channel: nil,
                                  origin: nil, strength: nil, reinforcement_count: nil, last_reinforced: nil, **)
        { priority: priority.to_sym, channel_identity: channel_identity&.to_s&.dup,
          preferred_channel: preferred_channel&.to_sym, last_channel: last_channel&.to_sym,
          origin: origin, strength: strength || 0.0, reinforcement_count: reinforcement_count || 0,
          last_reinforced: last_reinforced }
      end
      private_class_method :registration_attributes

      def update_registration(existing:, bond:, attributes:, **)
        existing[:channel_identity] ||= attributes[:channel_identity]
        existing[:preferred_channel] ||= attributes[:preferred_channel]
        existing[:last_channel] = attributes[:last_channel] if attributes[:last_channel]
        return unless bond != :unknown && existing[:bond] == :unknown

        existing[:priority] = attributes[:priority]
        existing[:bond] = bond
        existing[:role] = bond
        existing[:origin] = attributes[:origin] || (bond == :partner ? :provisional : nil)
        existing[:strength] = [existing[:strength], attributes[:strength]].max
      end
      private_class_method :update_registration
    end
  end
end
