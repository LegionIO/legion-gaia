# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_insights'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # An independently approved correction can supersede a literal
      # choice from an earlier clause. Never carry the quote into the contact.
      module ReviewedChoice
        include Legion::Logging::Helper

        def self.read(view:, review:, proof:, **)
          turn = view.fetch(:reader).reviewed(result: proof, include_task_source: true)
          return turn unless view[:immediate] && proof&.dig(:success)

          input = review.fetch(:input)
          declined = declined_priority(input:, proof:)
          row = correction(input:, turn:, declined:)
          return turn unless row

          group = row[:group].to_sym
          choice = row[:proposal]
          return turn.merge(group => turn[group] - [choice]) unless compatible?(choice:, text: row[:evidence])

          return turn if group == :signals && choice[:domain] != turn[:domain]

          turn.merge(reviewed_choice: [group, choice, row.equal?(declined)])
        end

        # A declined replacement is not an endorsement of the opening clause.
        # Require one competing priority and a complete, unambiguous vote set.
        def self.declined_priority(input:, proof:, **)
          candidates = input.fetch(:candidates)
          priorities = candidates.select { |row| row[:group] == 'signals' && row.dig(:proposal, :kind) == 'preference' }
          return unless priorities.one? && %w[standing project].include?(priorities.first.dig(:proposal, :scope))

          votes = proof.dig(:data, :checks)
          return unless votes.is_a?(Array) && votes.size == candidates.size
          return unless votes.include?({ ref: priorities.first[:ref], supported: false })

          refs = candidates.map { |row| row[:ref] }
          return unless votes.all? do |vote|
            vote.is_a?(Hash) && vote.size == 2 && [true, false].include?(vote[:supported]) && refs.delete(vote[:ref])
          end

          priorities.first
        end
        private_class_method :declined_priority

        # Walk back only across other, separately approved choices. A later
        # unclassified clause or a competing choice leaves the literal intact.
        def self.correction(input:, turn:, declined: nil, **)
          grammar = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          choices = input.fetch(:candidates).select do |row|
            item = row[:proposal]
            %w[preferences signals].include?(row[:group]) && turn.fetch(row[:group].to_sym).include?(item) &&
              (item[:operation] == 'set' || item[:kind] == 'preference')
          end
          choices << declined if declined
          return if choices.empty?

          seen = []
          input.fetch(:human).split(grammar::ASSISTANT_BREAK).drop(1).reverse_each do |part|
            clause = part.strip
            matches = choices.select { |row| [clause, clause.delete_suffix('.')].include?(row[:evidence]) }
            break unless matches.one?

            domain = matches.first[:proposal][:domain]
            break if seen.include?(domain) || clause.match?(grammar::QUESTIONS)

            text = clause.downcase.tr('’', "'").squeeze(' ')
            return matches.first if text.match?(grammar::AMENDMENT) ||
                                    text.match?(Legion::Extensions::Agentic::Language::PartnerSignals::REVISION)
            break if matches.first.equal?(declined)

            seen << domain
          end
          nil
        end
        private_class_method :correction

        # A reviewed label cannot redirect an explicit task, turn a temporary
        # exception into a default or contradict a readable final instruction.
        def self.compatible?(choice:, text:, **)
          language = Legion::Extensions::Agentic::Language
          literal = language.partner_signals(content: text)
          task = choice[:kind] ? choice[:domain] : choice[:task]
          return false if literal[:domain] != 'general' && literal[:domain] != task
          return false if choice[:scope] != 'turn' && text.downcase.match?(language::PartnerSignals::TEMPORARY)

          return false if choice[:scope] == 'standing' && text.downcase.match?(language::PartnerSignals::PROJECT)

          readings = literal[:preferences] + literal[:signals]
          readings.empty? || readings.first.except(:scope) == choice.except(:scope)
        end
        private_class_method :compatible?

        # A competing priority cannot silently replace a literal one.
        # A review confirming that choice may also supply another focus.
        def self.signals(literal:, reviewed:, key:, **)
          seen = literal.map { |item| key.call(item, :focus) }
          confirmed = reviewed.filter_map { |item| key.call(item, :focus) if item[:kind] == 'preference' }
          priorities = literal.filter_map do |item|
            key.call(item, :kind) if item[:kind] == 'preference' && !confirmed.include?(key.call(item, :focus))
          end
          literal + reviewed.reject do |item|
            # A difficulty in an open subject must not become a standing
            # priority for every other subject classified as "general".
            (item[:domain] == 'general' && item[:scope] != 'turn') ||
              seen.include?(key.call(item, :focus)) || priorities.include?(key.call(item, :kind))
          end
        end

        def self.reconcile!(typed:, revision:, project:, **)
          group, change, declined = revision
          return if group == :signals && (change[:domain] == 'general' || change[:domain] != typed[:domain])

          typed.fetch(group).reject! do |row|
            next false if row.except(:scope) == change.except(:scope)
            next false if declined && row[:focus] == change[:focus]

            scope = project && row[:scope] == 'standing' ? 'project' : row[:scope]
            next false unless scope == change[:scope] && row.values_at(:domain, :task, :operation, :kind) ==
                                                         change.values_at(:domain, :task, :operation, :kind)

            typed[:disputed_focus] = { row[:domain] => row[:focus] } if declined
            true
          end
        end
      end
    end
  end
end
