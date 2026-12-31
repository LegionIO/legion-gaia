# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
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
      UNSUPPLIED_IDENTITY = Object.new.freeze
      private_constant :UNSUPPLIED_IDENTITY

      # A writer publishes its change and the applicable privacy checks together.
      # Only detached values are edited. A retry never repeats storage or caller work.
      Ledger = ::Data.define(:bonds, :barriers, :legacy, :attempts, :ready, :hydration, :store,
                             :generation, :revision, :clean_revision) do
        include Legion::Logging::Helper

        def self.empty(revision: 0, **)
          new(bonds: {}.freeze, barriers: {}.freeze, legacy: {}.freeze, attempts: {}.freeze, ready: true,
              hydration: nil, store: nil, generation: Object.new.freeze, revision: revision, clean_revision: revision)
        end

        def state_for(identity:, **)
          return :revoked if !legacy.empty? && legacy["i:#{Digest::SHA256.hexdigest(identity.to_s)[0, 62]}"]

          barriers[identity.to_s]
        end

        def blocked?(identity:, **)
          !ready || !state_for(identity: identity).nil?
        end

        def write_bond(identity:, value:, changed: true, **)
          with(bonds: bonds.merge(identity => value.freeze).freeze,
               revision: changed ? revision + 1 : revision)
        end
      end
      private_constant :Ledger

      @ledger = Concurrent::AtomicReference.new(Ledger.empty)

      module_function

      def register(identity:, bond: nil, role: nil, **attributes)
        identity = identity.to_s.dup.freeze
        raise ArgumentError, 'identity is required' if identity.strip.empty?

        attributes = registration_attributes(**attributes)
        effective_bond = (bond || role || :unknown).to_sym
        since = Time.now.utc
        registered = change_bond(identity: identity, explicit: effective_bond != :unknown) do |existing|
          if existing && !(existing[:automatic] && effective_bond != :unknown)
            update_registration(existing: existing, bond: effective_bond, attributes: attributes)
            existing
          else
            value = attributes.merge(identity: identity, bond: effective_bond, role: effective_bond, since: since)
            value[:origin] ||= :provisional if effective_bond == :partner
            value
          end
        end
        log.debug { "[gaia] action=register_bond requested=#{effective_bond} accepted=#{!registered.nil?}" }
        registered
      end

      def entry(identity:, recover: true, **)
        current = @ledger.get
        store = current.store
        value = snapshot(value: current.bonds[identity.to_s])
        if value&.dig(:automatic)
          return unless familiarity_readable?(store: store)
          return unless current.generation.equal?(@ledger.get.generation) && !blocked?(identity: identity)
        end
        return value if value || !store || !recover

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

      def partner?(subject = UNSUPPLIED_IDENTITY, identity: UNSUPPLIED_IDENTITY, recover: true, **)
        if subject.equal?(UNSUPPLIED_IDENTITY) == identity.equal?(UNSUPPLIED_IDENTITY)
          raise ArgumentError, 'supply exactly one identity'
        end

        identity = subject if identity.equal?(UNSUPPLIED_IDENTITY)
        return false if identity.nil? || identity == false || blocked?(identity: identity)

        value = entry(identity:, recover:)
        return false unless value && value[:bond] == :partner

        value[:strength].to_f >= Legion::Settings[:gaia][:partner][:partner_threshold]
      end

      def all_bonds(**)
        prior = @ledger.get
        readable = familiarity_readable?(store: prior.store)
        current = @ledger.get
        return [] unless current.generation.equal?(prior.generation)

        current.bonds.values.filter_map do |value|
          next if value[:automatic] && !readable
          next if current.blocked?(identity: value[:identity])

          snapshot(value: value)
        end
      end

      def record_channel(channel_id:, identity:, channel_identity: nil, **)
        channel_id = channel_id&.to_sym
        channel_identity = channel_identity&.to_s&.dup
        change_bond(identity: identity.to_s) do |value|
          return nil unless value

          value[:last_channel] = channel_id if channel_id
          value[:preferred_channel] ||= channel_id
          value[:channel_identity] ||= channel_identity
          value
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
        partner = Legion::Settings[:gaia][:partner]
        rate = partner[:r_amount] * multiplier
        rate *= partner[:direct_address_weight] if direct_address
        rate *= partner[:corroboration_weight] if new_channel
        now = Time.now.utc
        change_bond(identity: identity.to_s) do |value|
          return nil unless value
          return snapshot(value: value) if value[:automatic]

          value[:strength] = (value[:strength] + (rate * (1 - value[:strength]))).clamp(0.0, 1.0)
          value[:reinforcement_count] += 1
          value[:last_reinforced] = now
          value[:origin] = :earned if value[:origin] == :provisional && value[:strength] >= partner[:partner_threshold]
          value
        end
      end

      def apply_decay(**)
        rate = Legion::Settings[:gaia][:partner][:identity_decay_rate]
        updated = @ledger.update do |current|
          return nil if current.bonds.empty?

          bonds = current.bonds.transform_values do |value|
            next value if value[:automatic] || current.blocked?(identity: value[:identity])

            value.merge(strength: (value[:strength] * (1 - rate)).clamp(0.0, 1.0)).freeze
          end
          current.with(bonds: bonds.freeze, revision: current.revision + 1)
        end
        log.debug { "[gaia] action=decay_bonds rate=#{rate} revision=#{updated.revision}" }
        updated.revision
      end

      def dirty?(**)
        current = @ledger.get
        current.revision != current.clean_revision
      end

      def dirty_revision(**) = @ledger.get.revision

      def mark_clean!(revision: dirty_revision, **)
        @ledger.update do |current|
          return nil unless current.revision == revision

          current.with(clean_revision: revision)
        end.clean_revision
      end

      def erase_partner!(identity:, **)
        @ledger.update do |current|
          return { erased: true, count: 0, durable: false } unless current.bonds.key?(identity.to_s)

          current.with(bonds: current.bonds.except(identity.to_s).freeze, revision: current.revision + 1)
        end
        log.debug('[gaia] action=erase_bond removed=1')
        { erased: true, count: 1, durable: false }
      end

      def reset!(**)
        @ledger.update { |current| Ledger.empty(revision: current.revision + 1) }.ready
      end

      def change_bond(identity:, explicit: false)
        prior = @ledger.get
        readable = explicit || familiarity_readable?(store: prior.store)
        updated = @ledger.update do |current|
          return nil unless current.generation.equal?(prior.generation) && !current.blocked?(identity: identity)

          value = current.bonds[identity]
          return nil if value&.dig(:automatic) && !readable

          current.write_bond(identity: identity, value: yield(value&.dup))
        end
        snapshot(value: updated.bonds[identity])
      end
      private_class_method :change_bond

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
