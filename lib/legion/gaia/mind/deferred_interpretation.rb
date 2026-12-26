# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/extinction/containment'
require 'legion/gaia/mind/experience'
require 'legion/gaia/mind/neutral_successors'
require 'legion/gaia/mind/store'
require 'legion/gaia/mind/turn_learning'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A synchronous contact owns all human counters. Its deferred review
      # can add evidence once while the original project and authority hold.
      module DeferredInterpretation
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::NeutralSuccessors

        def interpretation_current?(identity:, input:, priority: nil, **, &)
          unless interpretation_authorized?(identity:, input:, &)
            log.warn('[gaia] action=check_interpretation status=rejected reason=authority')
            return false
          end
          if @store.observed?(identity: identity, event: ['interpretation', input[:event_id]])
            log.debug { "[gaia] action=check_interpretation status=duplicate event_id=#{input[:event_id]}" }
            return false
          end

          state = @store.read(identity: identity)
          _, mode = interpretation_profile(state: state, input: input)
          mode ||= :priority if priority && delayed_profile(identity:, state:, input:, priority:)
          log.debug do
            "[gaia] action=check_interpretation scope=#{input[:scope]} event_id=#{input[:event_id]} " \
              "status=#{mode || :stale}"
          end
          !mode.nil?
        end

        def apply_interpretation(identity:, conversation_id:, exchange_id:, project:, input:, interpretation:, **, &)
          unless valid_turn?(identity, conversation_id, exchange_id, project)
            log.warn('[gaia] action=commit_interpretation status=rejected reason=invalid_scope')
            return { recorded: false, reason: :invalid_scope }
          end
          unless interpretation_authorized?(identity:, input:, &)
            log.warn('[gaia] action=commit_interpretation status=rejected reason=stale_interpretation')
            return { recorded: false, reason: :stale_interpretation }
          end

          event = ['input', conversation_id, exchange_id]
          token = @store.digest(parts: event)
          scope = project ? @store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          context = "action=commit_interpretation scope=#{scope} event_id=#{token}"
          unless recorded_contact?(input:, token:, scope:, identity:, event:)
            log.warn("[gaia] #{context} status=rejected reason=unmatched_turn")
            return { recorded: false, reason: :unmatched_turn }
          end

          key = input.fetch(:interpretation_key)
          unless Legion::Gaia::Mind::TurnLearning.valid_result?(result: interpretation, key: key)
            log.warn("[gaia] #{context} status=rejected reason=invalid_interpretation")
            return { recorded: false, reason: :invalid_interpretation }
          end

          references = interpretation[:turn] ? turn_references(identity: identity, key: scope) : nil
          result = @store.update(identity: identity, event: ['interpretation', token]) do |state, _|
            commit_interpretation!(identity:, state:, input:, interpretation:, references:, &)
          end
          if result[:recorded]
            discard_turns(identity:, context_key: scope, through: input[:observations]) if result[:history_changed]
            details = result.delete(:reviewed_prose)
            details ||= neutral_reading(input:, interpretation:, result:)
            cache_reviewed_prose(identity:, conversation_id:, exchange_id:, input:, details:)
            log.info do
              "[gaia] #{context} status=recorded execution=deferred " \
                "evidence_changes=#{result[:evidence_changes]}"
            end
          elsif result[:reason] == :duplicate
            log.debug { "[gaia] #{context} status=duplicate" }
          else
            log.warn("[gaia] #{context} status=rejected reason=#{result[:reason]}")
          end
          result
        end

        private

        def recorded_contact?(input:, token:, scope:, identity:, event:)
          input.values_at(:event_id, :scope) == [token, scope] && @store.observed?(identity:, event:)
        end

        def interpretation_authorized?(identity:, input:)
          return false if block_given? && !yield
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

          profile = Legion::Gaia::Mind::Experience.new(store: @store, state:, key: context[:key], references:)
          key = input.fetch(:interpretation_key)
          token, observations = input.values_at(:event_id, :observations)
          # interpretation_context already checked the latest input in this
          # conversation. A neutral turn in another thread leaves the proof intact.
          current = interpretation_revision(state:, profile:, key:, token:, observations:)
          return [profile, :current] if current == input[:interpretation_revision]

          # A review prepared on an empty knowledge base can coexist with
          # independent first assertions. Everything else in both the prepared
          # and committed revisions must still match, including the dialogue.
          return unless key[:signals] == [] && key[:preferences] == [] && concurrent_contacts?(context:)

          empty = profile.partnership.revision(knowledge: nil)
          return unless empty == key[:revision]

          prior = interpretation_revision(state:, profile:, key:, token:, observations:, revision: empty)
          [profile, :independent] if prior == input[:interpretation_revision]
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

        def reviewed_additions(profile:, key:, insights:, mode:, token:)
          revocation = insights[:preferences].any? { |item| item[:operation] == 'revoke' }
          return if revocation && !(mode == :current && profile.revocable_preference?(turn: insights, receipt: key,
                                                                                      token: token))

          project_context = profile.context[:key] != Legion::Gaia::Mind::Experience::GLOBAL
          turn = combine(typed: key.slice(:domain, :signals, :preferences), insights:, project_context:)
          turn[:preferences] = turn[:preferences].drop(key[:preferences].size)
          turn[:signals] = turn[:signals].drop(key[:signals].size)
          turn[:preferences].reject! { |item| item[:scope] == 'project' } unless project_context
          turn
        end

        # Admission counted one fallback. Only a complete interpretation can
        # move it to the interpreted count. A late result cannot replace the
        # status of a newer contact in this project.
        def record_interpretation!(state:, profile:, token:, key:, result:, mode:, **)
          complete = result[:status] == :interpreted
          applied = { recorded: true, evidence_changes: [] }
          if complete || result.dig(:turn, :concepts)&.any?
            applied = learn_interpretation(state:, profile:, token:, key:, insights: result[:turn], mode:, complete:)
            return applied unless applied[:recorded]
          end

          context = profile.context
          summary = context.fetch(:understanding)
          if complete
            summary[:fallback] -= 1
            summary[:interpreted] += 1
            if mode == :current && result.dig(:turn, :direction)
              applied[:reviewed_prose] = (applied[:reviewed_prose] || {}).merge(direction: result[:turn][:direction])
            end
          end
          if context[:last_inputs].last[:id] == token
            summary.merge!(status: result[:status].to_s, reason: result[:reason]&.to_s)
          end
          applied
        end

        def learn_interpretation(state:, profile:, token:, key:, insights:, mode:, complete:, **)
          context = profile.context
          turn = reviewed_additions(profile:, key:, insights:, mode:, token:)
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
          forecast = key[:forecast] if mode == :current && complete
          if complete
            profile.apply_choices(turn:, token:, offset: key[:signals].size,
                                  forecast: (forecast unless forecast&.dig(:delimited)))
          end
          # A late priority can update the agenda only. Never replay a newer
          # contact's memory, forecast or reply through the original input.
          unless mode == :priority
            imprint = Legion::Gaia::Mind::Experience.imprint_for(state:)
            profile.partnership.learn(turn:, conversation: key[:conversation], token:, imprint:)
          end
          if mode == :independent && !retained_evidence?(prior:, current: context[:knowledge],
                                                         additions: insights[:concepts].size)
            return { recorded: false, reason: :stale_interpretation }
          end

          if Legion::Gaia::Mind::FollowUp.reviewed_prose!(profile: profile, turn: turn, token: token, pending: forecast)
            record_domain!(context: context, turn: turn, changed: false)
            details = turn.slice(:domain, :observed_domain, :domain_count, :routing_only, :signals, :preferences)
            details[:admitted_domain] = key[:domain]
          end
          { recorded: true, evidence_changes: profile.evidence_changes(previous: evidence),
            reviewed_prose: details }.compact
        end
      end
    end
  end
end
