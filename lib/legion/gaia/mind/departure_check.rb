# frozen_string_literal: true

require 'legion/extensions/apollo/helpers/reference_evidence'
require 'legion/extensions/apollo/runners/expertise'
require 'legion/extensions/mesh/helpers/registry'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Mesh establishes departure. Apollo supplies current public expertise;
      # only this consumer decides whether the draft needs another check.
      module DepartureCheck
        include Legion::Logging::Helper

        private

        def departure_check(requester:, capability:, topic:, **)
          return {} unless Legion::Gaia.private_capability?(capability: :mesh, additional: [:pursue])

          registry = Legion::Extensions::Mesh::Helpers::Registry.instance
          transition = registry.goal_departure(requester: requester, capability: capability)
          return {} unless valid_departure?(transition: transition, requester: requester, capability: capability)

          digest = Legion::Extensions::Apollo::Helpers::ReferenceEvidence.topic_digest(topic: topic)
          return {} unless digest && transition == registry.goal_departure(requester: requester, capability: capability)

          limit = Legion::Settings[:gaia][:learning][:context][:departure_domain_limit]
          coverage = Legion::Extensions::Apollo::Runners::Expertise.get_expertise(
            domain: nil, all_domains: true, limit: limit, min_proficiency: 0.0
          )
          return {} unless expertise_rows?(result: coverage, limit: limit) && coverage[:complete] == true
          return {} unless limit == Legion::Settings[:gaia][:learning][:context][:departure_domain_limit]
          return {} unless transition == registry.goal_departure(requester: requester, capability: capability)

          owners = coverage[:entries].select { |row| expertise_topic(row) == digest }.map { |row| row[:agent_id] }.uniq
          return {} unless owners == [transition[:agent_id]]

          log.debug { '[gaia] action=departure_check status=confirmed next_action=verify_alternative' }
          { verification: :verify_alternative, verification_revision: transition[:transition_id] }
        end

        def valid_departure?(transition:, requester:, capability:, **)
          keys = %i[version transition_id agent_id node generation reason capability]
          unless transition.is_a?(Hash) && transition.size == keys.size && (transition.keys - keys).empty? &&
                 transition[:version].eql?(1)
            return false
          end
          return false unless transition[:generation].is_a?(Integer) && transition[:generation].positive?
          return false unless %w[expired unregistered].include?(transition[:reason])
          return false unless transition[:transition_id].is_a?(String) && transition[:transition_id].ascii_only? &&
                              transition[:transition_id].match?(/\A[0-9a-f]{64}\z/)
          return false unless transition[:capability] == capability && !transition.values_at(:agent_id,
                                                                                             :node).include?(requester)

          [requester, capability, transition[:agent_id], transition[:node]].all? do |value|
            departure_label?(value: value)
          end
        end

        def expertise_rows?(result:, limit:, **)
          return false unless result.is_a?(Hash) && result[:success] == true && result[:entries].is_a?(Array)
          return false unless result[:count].eql?(result[:entries].size) && result[:entries].size <= limit

          result[:entries].all? do |row|
            row.is_a?(Hash) && departure_label?(value: row[:agent_id]) && !expertise_topic(row).nil?
          end
        end

        def departure_label?(value:, **)
          value.is_a?(String) && value.valid_encoding? && !value.empty? && value == value.strip
        end

        def expertise_topic(row)
          Legion::Extensions::Apollo::Helpers::ReferenceEvidence.topic_digest(topic: row[:domain])
        end
      end
    end
  end
end
