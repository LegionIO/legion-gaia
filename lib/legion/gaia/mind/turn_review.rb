# frozen_string_literal: true

require 'legion/gaia/mind/deferred_condition'
require 'legion/gaia/mind/reviewed_choice'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Distinguish a completed empty reading from a rejected proposal. Only
      # a queued interpretation can continue an interrupted priority review.
      module TurnReview
        extend Legion::Logging::Helper

        EMPTY = ::Ractor.make_shareable(
          { domain: 'general', topic: '', cues: [], preferences: [], concepts: [], signals: [], relevant_ids: [] }
        )

        def self.read(view:, result:, review:, **)
          return unless view[:status] == :queued && view[:reader].eligible?

          raw = result[:data]
          return unless raw.is_a?(Hash)
          return unless raw.slice(:direction, :work_request).values.all? do |item|
            item.is_a?(Hash) && item.values.all? { |value| value == '' }
          end
          return :neutral if !review && raw.except(:direction, :work_request) == EMPTY
          return unless review && raw.values_at(:preferences, :concepts, :relevant_ids).all? { |list| list == [] }
          return unless raw[:signals].is_a?(Array) && raw[:clarification].nil?

          Legion::Gaia::Mind::TurnReview::Priority.candidate(raw:, review:)
        end

        def self.result(view:, review:, proof:, reading:, **)
          turn = Legion::Gaia::Mind::ReviewedChoice.read(view:, review:, proof:)
          turn = turn.merge(work_revision: view[:work_revision]) if view[:work_revision]
          data = view.slice(:policy, :revision, :conversation, :dialogue_anchor)
          data[:empty_reading] = true if reading == :neutral
          if reading.is_a?(Legion::Gaia::Mind::TurnReview::Priority) && proof&.dig(:success) && reading.approved?(turn:)
            data[:priority] = reading
          end
          data.merge!(Legion::Gaia::Mind::DeferredCondition.reviewed(view:, review:, proof:, turn:))
          data.merge!(status: proof && !proof[:success] ? :partial : :interpreted, reason: proof&.dig(:reason), turn:)
        end

        # Keep the selected fields only. No quotation, previous response or
        # dialogue is passed to the deferred writer as part of this proof.
        class Priority
          include Legion::Logging::Helper
          extend Legion::Logging::Helper

          def self.candidate(raw:, review:, **)
            choices = review.dig(:input, :candidates)
            return unless choices&.one? && raw[:signals].one? && choices.first[:group] == 'signals'

            signal = choices.first[:proposal]
            return unless signal[:kind] == 'preference' && signal[:domain] == raw[:domain]
            return unless signal.keys.sort == %i[domain focus kind scope] && signal[:domain] != 'general'
            return unless %w[standing project].include?(signal[:scope])

            new(signal:)
          end

          def initialize(signal:)
            @signal = ::Ractor.make_shareable(signal, copy: true)
          end
          private_class_method :new

          # Language has already checked the complete vote and exact quotation.
          def approved?(turn:, **)
            turn[:signals] == [@signal] && turn[:domain] == @signal[:domain] &&
              turn.values_at(:preferences, :concepts, :relevant_ids).all? { |items| items == [] } &&
              turn.values_at(:direction, :requested_goal_id, :work_revision, :clarification, :withdrawal,
                             :reaction).none?
          end

          def eligible?(input:, rows:, **)
            key = input[:interpretation_key]
            scope = input[:scope] == Legion::Gaia::Mind::Experience::GLOBAL ? 'standing' : 'project'
            return false unless input[:evidence_changes] == [] && key[:domain] == @signal[:domain]
            return false unless scope == @signal[:scope]

            rows[0...-1].all? do |row|
              row[:empty_reading] && !row[:unresolved_task] &&
                row.values_at(:domain, :observed_domain) == %w[general general]
            end
          end

          def retained?(profile:, token:, **)
            decision = profile.decide(task: @signal[:domain])
            decision.values_at(:reason, :focus) == [:explicit_priority, @signal[:focus]] &&
              decision[:evidence_ids].count("#{token}.0") == 1
          end
        end
      end
    end
  end
end
