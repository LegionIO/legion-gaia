# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    module CLI
      module OwnerActions
        include Legion::Logging::Helper

        private

        def inspect_goal(goal_id:, **)
          owner_action do
            validate_reference!(id: goal_id)
            data = owner_request(path: "/api/gaia/goals/#{goal_id}")
            item = owner_item(data: data, key: :goal, id: goal_id)
            item = item.except(:artifact) unless verified_work?(item: item)
            json_output? ? formatter.json(item) : show_goal(item: item)
          end
        end

        def review_goal(goal_id:, stage:, **)
          owner_action do
            validate_reference!(id: goal_id)
            if stage && !Legion::CLI::Gaia::REVIEW_STAGES.include?(stage)
              raise Legion::CLI::Error, 'Choose plan, work or verify for --stage'
            end

            path = ["/api/gaia/goals/#{goal_id}/review", stage].compact.join('/')
            guidance = if options[:project]
                         "Check its status with legion gaia goal #{goal_id} --project #{options[:project]}"
                       else
                         'Check its status with legion gaia mind.'
                       end
            data = owner_request(path: path, conflict: "Research is unavailable for this goal. #{guidance}")
            goal = owner_item(data: data, key: :goal, id: goal_id)
            expected = options[:project] ? 'project' : 'standing'
            raise Legion::CLI::Error, 'GAIA returned a different research scope' unless goal[:scope] == expected
            raise Legion::CLI::Error, 'Research for this goal is on hold.' if paused?(item: goal)

            validate_review!(data: data, stage: stage)
            json_output? ? formatter.json(data) : show_review(goal: goal, data: data)
          end
        end

        def record_goal_feedback(goal_id:, outcome:, **)
          owner_action do
            validate_reference!(id: goal_id)
            unless Legion::CLI::Gaia::OUTCOMES.include?(outcome)
              raise Legion::CLI::Error, "Choose one of #{Legion::CLI::Gaia::OUTCOMES.join(', ')}"
            end

            payload = { outcome: outcome, evidence_id: evidence_id }
            payload[:confirm] = confirmation! if outcome == 'forgotten'
            data = owner_request(path: "/api/gaia/goals/#{goal_id}/feedback", payload: payload)
            verify_recorded!(data: data)
            if json_output?
              formatter.json(data.merge(evidence_id: payload[:evidence_id]))
            else
              formatter.success("Recorded #{outcome} for #{goal_id} (#{payload[:evidence_id]})")
            end
          end
        end

        def inspect_concept(concept_id:, **)
          owner_action do
            validate_concept!(id: concept_id)
            data = owner_request(path: "/api/gaia/concepts/#{concept_id}")
            item = owner_item(data: data, key: :concept, id: concept_id)
            json_output? ? formatter.json(item) : show_concept(item: item)
          end
        end

        def json_output?
          options[:json] || parent_options&.[](:json)
        end

        def owner_action
          prepare_output
          yield
        rescue Legion::CLI::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA command rejected') do |failure|
            handle_exception(failure, level: :warn, operation: :gaia_command, error_class: failure.error_class)
          end
          formatter.error(e.message)
          raise SystemExit, 1, cause: nil
        end

        def validate_reference!(id:, **)
          unless id.is_a?(String) && Legion::CLI::Gaia::REFERENCE.match?(id)
            raise Legion::CLI::Error, 'Invalid goal or evidence ID'
          end

          id
        end

        def validate_concept!(id:, **)
          return if id.is_a?(String) && Legion::CLI::Gaia::CONCEPT_ID.match?(id)

          raise Legion::CLI::Error, 'Use a full concept ID from the personal report'
        end

        def evidence_id
          validate_reference!(id: options[:evidence_id] || SecureRandom.uuid)
        end

        def confirmation!
          raise Legion::CLI::Error, 'Forgetting requires --confirm' unless options[:confirm] == true

          options[:confirm]
        end

        def owner_item(data:, key:, id:, **)
          item = data[key]
          raise Legion::CLI::Error, 'GAIA returned a different item' unless item.is_a?(Hash) && item[:id] == id

          item
        end

        def verify_recorded!(data:, **)
          raise Legion::CLI::Error, 'Feedback was not recorded' unless data[:recorded] == true
        end

        def concept_feedback(id:, outcome:, **)
          owner_action do
            validate_concept!(id: id)
            payload = { evidence_id: evidence_id }
            path = "/api/gaia/concepts/#{id}"
            if outcome == 'forgotten'
              payload[:confirm] = confirmation!
            else
              path += '/feedback'
              payload[:outcome] = outcome
            end
            data = owner_request(path: path, payload: payload, delete: outcome == 'forgotten') do
              payload[:replacement] = read_replacement if outcome == 'corrected'
            end
            verify_recorded!(data: data)
            # Return an acknowledgment only. Replacement text belongs to the owner.
            if json_output?
              formatter.json({ recorded: true, outcome: outcome, concept_id: id, evidence_id: payload[:evidence_id] })
            else
              formatter.success("Concept #{outcome} (#{payload[:evidence_id]})")
            end
          end
        end

        def read_replacement
          limit = Legion::CLI::Gaia::REPLACEMENT_BYTES + 3
          input = if $stdin.tty?
                    require 'io/console'
                    $stderr.print 'Replacement (hidden)> '
                    line = $stdin.noecho { $stdin.gets(limit) }
                    $stderr.puts
                    line
                  else
                    $stdin.read(limit)
                  end
          value = input.to_s.dup.force_encoding(Encoding::UTF_8).chomp
          valid = value.valid_encoding? && value.bytesize.between?(1, Legion::CLI::Gaia::REPLACEMENT_BYTES) &&
                  value.match?(/\S/) && !value.match?(/[[:cntrl:]]/)
          unless valid
            raise Legion::CLI::Error,
                  "Use one nonempty UTF-8 line of at most #{Legion::CLI::Gaia::REPLACEMENT_BYTES} bytes"
          end

          value
        rescue IOError, SystemCallError
          raise Legion::CLI::Error, 'Could not read the replacement', cause: nil
        end
      end
    end
  end
end
