# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      # The accepted input and its familiarity score share the owner's local
      # transaction. The registry is a projection, never a second increment.
      module BondEvidence
        extend Legion::Logging::Helper

        # Only distinct framework input channels can corroborate each other.
        # A client-chosen label, room or project is not an additional channel.
        CHANNELS = %w[api cli slack teams].freeze
        private_constant :CHANNELS

        module_function

        def known_channel?(channel:, **)
          CHANNELS.include?(channel)
        end

        def advance!(state:, token:, channel_id:, direct_address:, imprint:, now: Time.now.to_i, **)
          previous = state[:bond_evidence]
          return previous if previous && previous[:last_event] == token

          partner = Legion::Settings[:gaia][:partner]
          strength = if previous
                       projected_strength(strength: previous.fetch(:strength),
                                          last_reinforced: previous.fetch(:last_reinforced), now: now)
                     else
                       partner[:prior_strength]
                     end
          channels = previous ? previous.fetch(:channels).dup : []
          channel = channel_id.to_s
          weight = imprint.fetch(:multiplier)
          weight *= partner[:direct_address_weight] if direct_address == true
          if known_channel?(channel: channel) && !channels.include?(channel)
            weight *= partner[:corroboration_weight] unless channels.empty?
            channels << channel
          end

          state[:bond_evidence] = {
            revision: state.fetch(:observations), last_event: token, channels: channels,
            strength: (strength + (partner[:r_amount] * (1 - strength) * weight)).clamp(0.0, 1.0),
            last_reinforced: now
          }
        end

        def projected_strength(strength:, last_reinforced:, now: Time.now.to_i, **)
          partner = Legion::Settings[:gaia][:partner]
          interval = partner[:identity_decay_interval_seconds]
          return strength unless interval

          periods = [now - last_reinforced.to_i, 0].max.div(interval)
          strength * ((1.0 - partner[:identity_decay_rate])**periods)
        end

        def project!(value:, **)
          policy = Legion::Settings[:gaia][:partner]
          earned = value[:observation_revision] >= policy[:min_observations] &&
                   value[:strength] >= policy[:partner_threshold]
          value[:bond] = earned ? :partner : :unknown
          value[:role] = value[:bond]
          value[:origin] = earned ? :earned : :provisional
        end

        def valid?(state:, **)
          return true unless state.key?(:bond_evidence)

          data = state[:bond_evidence]
          return false unless data.is_a?(Hash)
          return false unless data.keys.sort == %i[channels last_event last_reinforced revision strength]
          return false unless data[:revision].is_a?(Integer) && data[:revision].positive?
          return false unless data[:revision] == state[:observations]
          return false unless data[:last_event].is_a?(String) && data[:last_event].match?(/\A[a-f0-9]{64}\z/)
          return false unless data[:last_reinforced].is_a?(Integer) && data[:last_reinforced] >= 0

          return false unless valid_strength?(score: data[:strength])

          channels = data[:channels]
          channels.is_a?(Array) && channels.uniq == channels && (channels - CHANNELS).empty?
        end

        def valid_strength?(score:)
          score.is_a?(Numeric) && score.real? && score.finite? && score.between?(0, 1)
        end
        private_class_method :valid_strength?
      end
    end
  end
end
