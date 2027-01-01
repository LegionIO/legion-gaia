# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/agentic/executive/goal_management/work_cycle'
require 'legion/extensions/agentic/language/partner_signals'
require 'legion/logging/helper'
require 'legion/gaia/mind/future_records'

module Legion
  module Gaia
    class Mind
      # The only default idle action is private synthesis over existing evidence.
      # Output describes a next check, never claims it was executed for the person.
      module Preparation
        STEPS = {
          'rollback' => 'Try a record written by the new version against the previous reader.',
          'upgrade' => 'Try a record written by the previous version against the new reader.',
          'compatibility' => 'Compare old and new contracts in both directions and name the first mismatch.',
          'verification' => 'Identify an observable pass condition and a case that could falsify it.',
          'reproduction' => 'Reduce the failure to one repeatable example with expected and actual behavior.',
          'root_cause' => 'Find the first divergent step and check it against an alternative explanation.',
          'tests' => 'Look for a regression test that fails before the change and passes after it.',
          'performance' => 'Compare equivalent workloads using the same budget and report the measured change.',
          'sources' => 'Tie the decisive claim to a primary source and check its date.',
          'evidence' => 'Separate direct observations from assumptions and name the strongest counterexample.',
          'examples' => 'Prepare a worked example that exercises the decision.',
          'explanation' => 'Connect the recommendation to the evidence that would change it.',
          'risks' => 'Identify the most consequential failure mode and the earliest warning sign.',
          'summary' => 'Lead with the decision and the fact that most influenced it.',
          'alternatives' => 'Compare the strongest alternatives under the same constraints.',
          'next_steps' => 'Identify the smallest reversible next step and its stopping condition.',
          'action_items' => 'Separate unresolved work from completed work and identify missing owners.'
        }.freeze
        METHODS = {
          'fixture_replay' => 'replay a representative fixture', 'contract_diff' => 'compare the contracts',
          'reproduction' => 'build a minimal reproducer', 'regression_test' => 'run a regression check',
          'source_check' => 'verify the original source', 'benchmark' => 'measure against the baseline',
          'comparison' => 'compare alternatives', 'static_review' => 'inspect the implementation'
        }.freeze

        class << self
          include Legion::Logging::Helper

          # Only the transient turn gets a focus. Require one complete task
          # heading and one exact step, without extra prose or quoted text.
          def note_supplied_step!(content:, turn:, **)
            return if turn[:routing_only] || turn[:domain] != turn[:observed_domain]

            task = Legion::Extensions::Agentic::Language::PartnerSignals::HEADINGS[turn[:domain]]
            return unless task && content.is_a?(String) && content.valid_encoding?

            heading, check = content.split(/\p{Sentence_Terminal}[[:blank:]]+/, 2)
            focus = STEPS.key(check)
            return unless focus

            title = heading.downcase
            turn[:supplied_step] = focus if title[task] == title
          end

          def repeats_request?(turn:, decision:, prepared:, **)
            return false unless turn[:supplied_step] && turn[:supplied_step] == decision[:focus]
            return false if prepared || decision[:method] || Array(decision[:method_evidence_ids]).any?

            # Keep priorities that can earn feedback on an actual delivery.
            %i[current_request explicit_priority].include?(decision[:reason])
          end

          def prepare(agenda:, context:, **)
            Legion::Extensions::Agentic::Executive::GoalManagement::WorkCycle.prepare(
              agenda: agenda, context: context, render: method(:build)
            )
          end

          def build(goal:, decision:, **)
            topic = goal[:domain].tr('_', ' ')
            focus = Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.fetch(goal[:focus])
            checks = decision[:scores].values
            attempts = checks.sum { |score| score[:attempts] }
            successes = checks.sum { |score| score[:successes] }
            challenge = METHODS[goal[:method]]
            question = case goal[:kind]
                       when 'skill_gap' then "How can we safely #{challenge} and catch the earlier #{focus} failure?"
                       when 'prevention' then "What keeps going wrong with #{focus} during #{topic}?"
                       when 'inquiry' then "Which evidence would settle the question about #{focus}?"
                       else "What evidence about #{focus} will matter in the next #{topic}?"
                       end
            log.debug do
              "[gaia] action=render_preparation goal_id=#{goal[:id]} revision=#{goal[:revision]} " \
                "kind=#{goal[:kind]} focus=#{goal[:focus]} method=#{decision[:method]} " \
                "evidence=#{goal[:evidence_ids].size} attempts=#{attempts} successes=#{successes}"
            end
            { goal_id: goal[:id], revision: goal[:revision], task: goal[:domain], focus: goal[:focus],
              question: question, first_check: STEPS.fetch(goal[:focus]), method: decision[:method],
              evidence_count: goal[:evidence_ids].size, attempts: attempts, successes: successes,
              method_evidence: Digest::SHA256.hexdigest(Legion::JSON.dump(decision[:method_evidence_ids])),
              status: 'prepared' }.compact
          end

          def verified_item(context:, decision:, **)
            goal = decision[:goal]
            return unless goal && decision[:reason] != :current_request
            return if context[:prepared].any? do |row|
              row[:goal_id] == goal[:id] && Legion::Gaia::Mind::FutureRecords.version_two?(row:)
            end

            item = context[:prepared].find { |entry| entry[:goal_id] == goal[:id] }
            return unless item

            # Never send arbitrary persisted text to a model. Rebuild against
            # the current goal and checks so stale or modified work is ignored.
            expected = build(goal: goal, decision: decision)
            current = item == expected
            log.debug do
              "[gaia] action=verify_preparation goal_id=#{goal[:id]} revision=#{goal[:revision]} " \
                "status=#{current ? :verified : :stale}"
            end
            expected if current
          end
        end
      end
    end
  end
end
