# frozen_string_literal: true

require 'legion/gaia/key_encoding'

require 'digest/sha2'
require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # Only an explicitly applied, complete, verified artifact is eligible.
      # Pending sends carry IDs and digests, never a replayable message.
      module Teams
        include Legion::Logging::Helper

        MATCH = %i[id in_reply_to worker_id binding expires_at].freeze
        DIGESTS = %i[binding goal_id fact_id dialogue_scope artifact_digest revision].freeze
        FIELDS = (MATCH + %i[advisory_id adjustment_id conversation_id exchange_id
                             dialogue_scope goal_id fact_id artifact_digest revision]).freeze

        def reserve_teams(identity:, route:, frame:, ticket:, advisory_id:, applied:, store:, **)
          return unless store && frame.text? && frame.content.is_a?(String)

          owner = @journal.get.durable_owner(identity: identity)
          proposal = owner&.dig(:proposals, advisory_id)
          return unless proposal && proposal[:selected][:context_key] == 'global'
          return unless proposal.dig(:selection, :agent_id) == Legion::Gaia.agent_id

          links = %i[conversation_id exchange_id]
          return unless proposal.values_at(*links) == route.values_at(*links)

          item = selected_artifact(proposal, applied)
          return unless item

          row = ticket.merge(proposal.slice(:advisory_id, :conversation_id, :exchange_id, :dialogue_scope))
                      .merge(item.slice(:adjustment_id, :fact_id, :goal_id),
                             revision: proposal[:selection][:revision],
                             artifact_digest: Digest::SHA256.hexdigest(frame.content))
          return unless valid_teams_row?(row) && current_artifact?(identity, row)
          return unless Legion::Gaia.advisory_current?(
            identity: identity, advisory_id: advisory_id, conversation_id: row[:conversation_id],
            exchange_id: row[:exchange_id], context_key: 'global'
          )

          stage_teams(identity, proposal, row, store)
        end

        # A definite refusal before transport admission may reuse the proposal.
        def release_teams(identity:, ticket:, proposal:, store:, **)
          change = @journal.update do |current|
            state = current.owners[identity]
            return false if current.loading || !state || state[:erased]

            remaining = Array(state[:pending_teams]).reject { |row| row.slice(*MATCH) == ticket }
            return false if remaining.size == Array(state[:pending_teams]).size

            proposals = state[:proposals].merge(proposal[:advisory_id] => proposal)
            revised = state.merge(pending_teams: remaining, proposals: proposals)
            current.publish(identity: identity, state: revised, changed: true)
          end
          persist(store: store, identity: identity, change: change)
        end

        def confirm_teams(payload:, store:, **)
          return false unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_receipt?(payload: payload)

          snapshot = @journal.get
          return false if snapshot.loading || !store

          signatures = Legion::Gaia::KeyEncoding.digests(parts: payload.fetch_values(*MATCH, :response_id))
          signature = signatures.first
          match = match_teams_delivery(snapshot, payload.slice(*MATCH), signatures)
          return true if match == :duplicate
          return false unless match

          identity, row = match
          return false unless current_artifact?(identity, row)

          policy = Legion::Settings[:gaia][:learning][:attribution]
          change = @journal.update do |current|
            state = current.durable_owner(identity: identity)
            return false unless state && current.generation.equal?(snapshot.generation)
            return false unless Array(state[:pending_teams]).include?(row) && row[:expires_at] > Time.now.to_i
            return false if row[:exchange_id] == payload[:response_id]
            return false if Legion::Gaia::BondRegistry.blocked?(identity: identity)

            revised = confirmed_teams_state(state, identity, row, payload[:response_id], signature, policy)
            return false unless revised

            current.publish(identity: identity, state: revised, changed: true)
          end
          persist(store: store, identity: identity, change: change)
        end

        private

        def match_teams_delivery(snapshot, ticket, signatures)
          pending = []
          snapshot.owners.each do |owner, state|
            next unless snapshot.durable_owner(identity: owner)
            return :duplicate if state[:receipts].any? do |_, receipt|
              signatures.include?(receipt[:teams_confirmation])
            end

            Array(state[:pending_teams]).each do |row|
              pending << [owner, row] if row.slice(*MATCH) == ticket
            end
          end
          pending.first if pending.one?
        end

        def selected_artifact(proposal, applied)
          return unless applied.is_a?(Hash) && applied.keys == [:adjustment_ids]

          ids = applied[:adjustment_ids]
          return unless ids.is_a?(Array) && ids.size == 1

          id = ids.first
          selected = proposal[:selected]
          return unless Array(selected[:adjustment_ids]).include?(id)

          items = Array(selected[:adjustments]).select { |item| item[:adjustment_id] == id }
          return unless items.one?

          item = items.first
          return unless item[:source].to_s == 'mind'

          item if item.values_at(:kind, :field, :scope) == %w[artifact context global]
        end

        def stage_teams(identity, proposal, row, store)
          policy = Legion::Settings[:gaia][:learning][:attribution]
          Legion::Gaia::Settings.validate_attribution!(policy: policy)
          change = @journal.update do |current|
            state = current.durable_owner(identity: identity)
            return nil unless state&.dig(:proposals, row[:advisory_id]).equal?(proposal)

            now = Time.now.to_i
            pending = Array(state[:pending_teams]).select { |item| item[:expires_at] > now }
            return nil if pending.size >= policy[:max_proposals] || row[:expires_at] <= now
            return nil if pending.any? { |item| same_dispatch?(item, row) }

            revised = state.merge(pending_teams: pending << copy(value: row).freeze,
                                  proposals: state[:proposals].except(row[:advisory_id]))
            current.publish(identity: identity, state: revised, changed: true)
          end
          proposal if persist(store: store, identity: identity, change: change)
        end

        def same_dispatch?(item, row)
          item[:binding] == row[:binding] || item[:advisory_id] == row[:advisory_id] ||
            item.values_at(:conversation_id, :exchange_id) == row.values_at(:conversation_id, :exchange_id)
        end

        def current_artifact?(identity, row)
          return false unless Legion::Gaia.advisory_access?(identity: identity)
          return false unless Legion::Gaia.dialogue_scope(identity: identity) == row[:dialogue_scope]

          report = Legion::Gaia.mind_report(identity: identity)
          goal = Array(report[:pursuits]).find { |item| item[:id] == row[:goal_id] }
          return false unless goal && goal[:need_id] == row[:fact_id] && goal[:verified] && goal[:status] == 'ready'
          return false if goal[:paused] || goal[:forget_pending] || !goal[:artifact]

          text = goal[:artifact].fetch_values(:title, :body).join("\n")
          Digest::SHA256.hexdigest(text) == row[:artifact_digest]
        end

        def confirmed_teams_state(state, identity, row, response_id, signature, policy)
          id = row[:advisory_id]
          scope = row.slice(:conversation_id, :exchange_id, :dialogue_scope).merge(context_key: 'global')
          links = scope.slice(:conversation_id, :context_key).merge(response_id: response_id)
          return if state[:receipts].any? { |_, item| correlated?(receipt: item, correlation: links) }
          return if retired_match(identity: identity, state: state, correlation: links)

          item = row.slice(:adjustment_id, :fact_id, :goal_id).merge(
            field: 'context', source: :mind, kind: 'artifact', scope: 'global'
          )
          selected = { context_key: 'global', adjustments: [item], adjustment_ids: [row[:adjustment_id]], sources: [] }
          selection = { agent_id: Legion::Gaia.agent_id, revision: row[:revision], context_key: 'global' }
          proposal = scope.merge(advisory_id: id, identity: identity, selected: selected, selection: selection)
          input = state.merge(proposals: state[:proposals].merge(id => proposal),
                              pending_teams: state[:pending_teams] - [row])
          applied = scope.merge(response_id: response_id, delivery_status: 'sent',
                                adjustment_ids: selected[:adjustment_ids])
          result = prepare_receipt(advisory_id: id, identity: identity, state: input, applied: applied, policy: policy)
          return unless result[:recorded]

          revised = result.fetch(:state)
          revised[:receipts][id] = revised[:receipts].fetch(id).merge(teams_confirmation: signature).freeze
          revised
        end

        def restore_teams!(state:, snapshot:, **)
          rows = snapshot[:pending_teams]
          return unless rows
          unless rows.is_a?(Array) && rows.all? { |row| valid_teams_row?(row) } &&
                 rows.uniq { |row| row[:binding] }.size == rows.size &&
                 rows.uniq { |row| row[:advisory_id] }.size == rows.size &&
                 rows.uniq { |row| row.values_at(:conversation_id, :exchange_id) }.size == rows.size
            raise IOError, 'invalid Teams delivery references'
          end

          state[:pending_teams] = rows.select { |row| row[:expires_at] > Time.now.to_i }
        end

        def valid_teams_row?(row)
          return false unless row.is_a?(Hash) && row.keys.sort == FIELDS.sort && row[:expires_at].is_a?(Integer)

          strings = FIELDS - [:expires_at]
          return false unless strings.all? { |key| Legion::Gaia::Mind::Store.valid_id?(value: row[key]) }

          DIGESTS.all? { |key| Legion::Gaia::ResponseAttribution::Journal::DIGEST.match?(row[key]) }
        end
      end
    end
  end
end
