# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/extinction/containment'
require 'legion/gaia/mind/experience'
require 'legion/gaia/mind/store'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A synchronous contact owns all human counters. Its deferred review
      # can add evidence once while the original project and authority hold.
      module DeferredInterpretation
        include Legion::Logging::Helper

        def interpretation_current?(identity:, input:, **)
          unless interpretation_authorized?(identity: identity, input: input)
            log.warn('[gaia] action=check_interpretation status=rejected reason=authority')
            return false
          end
          if @store.observed?(identity: identity, event: ['interpretation', input[:event_id]])
            log.debug { "[gaia] action=check_interpretation status=duplicate event_id=#{input[:event_id]}" }
            return false
          end

          state = @store.read(identity: identity)
          _, mode = interpretation_profile(state: state, input: input)
          log.debug do
            "[gaia] action=check_interpretation scope=#{input[:scope]} event_id=#{input[:event_id]} " \
              "status=#{mode || :stale}"
          end
          !mode.nil?
        end

        def apply_interpretation(identity:, conversation_id:, exchange_id:, project:, input:, interpretation:, **)
          unless valid_turn?(identity, conversation_id, exchange_id, project)
            log.warn('[gaia] action=commit_interpretation status=rejected reason=invalid_scope')
            return { recorded: false, reason: :invalid_scope }
          end
          unless interpretation_authorized?(identity: identity, input: input)
            log.warn('[gaia] action=commit_interpretation status=rejected reason=stale_interpretation')
            return { recorded: false, reason: :stale_interpretation }
          end

          event = ['input', conversation_id, exchange_id]
          token = @store.digest(parts: event)
          scope = project ? @store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          context = "action=commit_interpretation scope=#{scope} event_id=#{token}"
          unless input[:event_id] == token && input[:scope] == scope &&
                 @store.observed?(identity: identity, event: event)
            log.warn("[gaia] #{context} status=rejected reason=unmatched_turn")
            return { recorded: false, reason: :unmatched_turn }
          end

          key = input.fetch(:interpretation_key)
          unless reviewed_input?(result: interpretation, key: key)
            log.warn("[gaia] #{context} status=rejected reason=invalid_interpretation")
            return { recorded: false, reason: :invalid_interpretation }
          end

          references = turn_references(identity: identity, key: scope)
          result = @store.update(identity: identity, event: ['interpretation', token]) do |state, _|
            profile, mode = interpretation_profile(state: state, input: input, references: references)
            unless profile && interpretation_authorized?(identity: identity, input: input)
              next { recorded: false, reason: :stale_interpretation }
            end

            learn_interpretation(profile: profile, token: token, key: key, insights: interpretation[:turn], mode: mode)
          end
          if result[:recorded]
            log.info do
              "[gaia] #{context} status=recorded execution=deferred " \
                "evidence_changes=#{result[:evidence_changes].inspect}"
            end
          elsif result[:reason] == :duplicate
            log.debug { "[gaia] #{context} status=duplicate" }
          else
            log.warn("[gaia] #{context} status=rejected reason=#{result[:reason]}")
          end
          result
        end

        private

        # Partnership covers edits to knowledge and preferences. Executive records
        # each new decision, including reversals, in recent_ids. Other evidence
        # can arrive before it earns an agenda entry, so bind its latest IDs too.
        def interpretation_revision(state:, profile:, key:, token:, observations:,
                                    revision: profile.partnership.revision)
          context = profile.context
          events = %i[choices episodes outcomes release_measurements].map { |field| context.dig(field, -1, :id) }
          @store.digest(parts: [state[:owner], state[:generation], context[:key], context[:work_epoch],
                                state[:history_epoch], revision, key.except(:boot), token, observations,
                                context.dig(:agenda, :recent_ids, -1), events])
        end

        def interpretation_authorized?(identity:, input:)
          return false unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
          return false unless input.is_a?(Hash) && input[:recorded] == true && input[:interpretation_key].is_a?(Hash)

          config = Legion::Settings[:gaia]
          learning = config[:learning]
          return false unless config[:enabled] == true && learning[:enabled] == true
          return false unless learning[:understand_conversations] == true
          return false unless @store.authorized?(identity: identity, capability: :learn)

          key = input[:interpretation_key]
          if @installation
            boot = Legion::Gaia.memory_snapshot_scope
            return false unless boot && boot[:generation].equal?(key[:boot])
          end
          return false unless key[:policy]

          Legion::Extensions::Extinction::Containment.allowed?(agent_id: @agent_id, capability: :reason,
                                                               revision: key[:policy])
        end

        def interpretation_context(state:, input:)
          return unless state && state[:generation] == input[:generation]
          return unless input[:observations].is_a?(Integer) && input[:observations].between?(1, state[:observations])

          context = state[:contexts].find { |row| row[:key] == input[:scope] }
          key = input.fetch(:interpretation_key)
          last = context&.dig(:last_inputs)&.find { |entry| entry[:conversation] == key[:conversation] }
          context if last && last[:id] == input[:event_id]
        end

        def interpretation_profile(state:, input:, references: nil)
          context = interpretation_context(state: state, input: input)
          return unless context

          profile = Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: context[:key],
                                                       references: references)
          key = input.fetch(:interpretation_key)
          origin = { state: state, profile: profile, key: key, token: input[:event_id],
                     observations: input[:observations] }
          # interpretation_context already checked the latest input in this
          # conversation. A neutral turn in another thread leaves the proof intact.
          return [profile, :current] if interpretation_revision(**origin) == input[:interpretation_revision]

          # A review prepared on an empty knowledge base can coexist with
          # independent first assertions. Everything else in both the prepared
          # and committed revisions must still match, including the dialogue.
          return unless key[:signals] == [] && key[:preferences] == []
          return unless concurrent_contacts?(context: context)

          empty = profile.partnership.revision(knowledge: nil)
          return unless empty == key[:revision]
          return unless interpretation_revision(**origin, revision: empty) == input[:interpretation_revision]

          [profile, :independent]
        end

        def concurrent_contacts?(context:)
          return false if context[:agenda] || context[:preferences].any?

          knowledge = context[:knowledge]
          return true unless knowledge
          return false unless knowledge[:vetoes].empty?

          contacts = context[:last_inputs].to_h { |row| [row[:conversation], row[:id]] }
          knowledge[:entries].all? do |row|
            evidence = row[:evidence]
            evidence.one? && row[:first] == row[:last] && contacts[evidence.first[:conversation]] == row[:first]
          end
        end

        def independent_claims?(context:, turn:)
          return false unless turn[:preferences].empty? && turn[:signals].empty? && Array(turn[:relevant_ids]).empty?

          claims = turn[:concepts]
          return false if claims.empty?
          return false unless claims.all? { |row| row[:action] == 'assert' && !row[:ref] && row[:kind] != 'goal' }

          existing = context.dig(:knowledge, :entries) || []
          topics = (existing + claims).map do |row|
            row[:topic].to_s.unicode_normalize(:nfkc).downcase(:fold).gsub(/[[:space:]]+/, ' ').strip
          end
          topics.none?(&:empty?) && topics.uniq.size == topics.size
        end

        def retained_evidence?(prior:, current:, additions:)
          return false unless current
          return false unless current[:entries].size == additions + (prior ? prior[:entries].size : 0)
          return true unless prior

          %i[entries episodes seen vetoes].all? { |key| current[key].first(prior[key].size) == prior[key] }
        end

        def reviewed_input?(result:, key:)
          return false unless result.is_a?(Hash) && result[:status] == :interpreted && !result[:reason]

          fields = %i[policy revision conversation]
          return false unless result.values_at(*fields) == key.values_at(*fields)

          turn = result[:turn]
          return false unless turn.is_a?(Hash) && !turn[:clarification]
          return false unless Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS.include?(turn[:domain])
          return false unless %i[signals preferences concepts].all? { |field| turn[field].is_a?(Array) }

          ordinary_additions?(turn: turn)
        end

        # A reviewed style revocation also needs an exact active target at commit.
        # No other removal or response grade can arrive via a deferred annotation.
        def ordinary_additions?(turn:)
          additions = turn[:concepts].all? { |row| row.is_a?(Hash) && %w[assert support].include?(row[:action]) }
          return false unless additions

          operations = %w[set revoke]
          return false unless turn[:preferences].all? { |row| row.is_a?(Hash) && operations.include?(row[:operation]) }

          turn[:signals].all? do |row|
            row.is_a?(Hash) && !row[:veto] && !%w[veto revoked accepted rejected].include?(row[:kind])
          end
        end

        def reviewed_additions(profile:, key:, insights:, mode:, token:)
          if insights[:preferences].any? do |item|
            item[:operation] == 'revoke'
          end && !(mode == :current && profile.revocable_preference?(turn: insights, receipt: key,
                                                                     token: token))
            return
          end

          project_context = profile.context[:key] != Legion::Gaia::Mind::Experience::GLOBAL
          turn = combine(typed: key.slice(:domain, :signals, :preferences), insights: insights,
                         project_context: project_context)
          turn[:preferences] = turn[:preferences].drop(key[:preferences].size)
          turn[:signals] = turn[:signals].drop(key[:signals].size)
          turn[:preferences].reject! { |item| item[:scope] == 'project' } unless project_context
          turn
        end

        def learn_interpretation(profile:, token:, key:, insights:, mode:)
          context = profile.context
          turn = reviewed_additions(profile: profile, key: key, insights: insights, mode: mode, token: token)
          return { recorded: false, reason: :invalid_interpretation } unless turn

          prior = context[:knowledge]
          if mode == :independent && !independent_claims?(context: context, turn: turn)
            return { recorded: false, reason: :stale_interpretation }
          end

          log.debug do
            "[gaia] action=stage_interpretation mode=#{mode} event_id=#{token} scope=#{context[:key]} " \
              "signals=#{turn[:signals].size} preferences=#{turn[:preferences].size} concepts=#{turn[:concepts].size}"
          end
          evidence = profile.partner_evidence
          profile.apply_choices(turn: turn, token: token, offset: key[:signals].size,
                                forecast: (key[:forecast] if mode == :current))
          profile.partnership.learn(turn: turn, conversation: key[:conversation], token: token,
                                    imprint: profile.imprint)
          if mode == :independent && !retained_evidence?(prior: prior, current: context[:knowledge],
                                                         additions: insights[:concepts].size)
            return { recorded: false, reason: :stale_interpretation }
          end

          summary = context.fetch(:understanding)
          summary[:fallback] -= 1
          summary[:interpreted] += 1
          summary.merge!(status: 'interpreted', reason: nil) if context[:last_inputs].last[:id] == token
          { recorded: true, evidence_changes: profile.evidence_changes(previous: evidence) }
        end
      end
    end
  end
end
