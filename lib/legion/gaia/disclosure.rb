# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/apollo/local'
require 'legion/gaia/tracker_persistence'
require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/gaia/mind/goal_sources'
require 'legion/gaia/mind/preparation'

module Legion
  module Gaia
    # The HTTP views and disclosure use the same projection. A concept's
    # evidence count is useful to its owner. Its source turns and private
    # matching cues stay inside the learning store.
    module MindDisclosure
      include Legion::Logging::Helper

      SUMMARY_FIELDS = %i[available storage observations preferences task_preferences capability imprint
                          anticipations fingerprint personality].freeze
      DECISION_FIELDS = %i[task focus method reason status scores choice reasons].freeze
      PREPARATION_FIELDS = %i[goal_id revision task focus question first_check method evidence_count attempts
                              successes status].freeze
      CONCEPT_FIELDS = %i[id kind scope topic value source confidence forget_pending hold_capacity paused].freeze
      GOAL_FIELDS = %i[id kind domain focus method content status revision explicit reason origin priority
                       next_action topic objective benefit stage approach attempts verified steps criteria replans
                       outcome why constraint_count forget_pending hold_capacity paused review_basis].freeze
      UNDERSTANDING_FIELDS = %i[status reason interpreted fallback].freeze
      PROJECT_SCOPES = { goals: 'standing', decision: 'standing', activity: 'current_project',
                         bootstrap: 'current_project', pending_actions: 'current_project' }.freeze
      PROJECT_GOAL_LABELS = {
        status: %w[proposed active blocked completed abandoned ready].freeze,
        stage: %w[plan work verify feedback closed].freeze,
        kind: %w[prevention skill_gap inquiry preparation].freeze,
        outcome: %w[helpful unhelpful resolved cancelled forgotten retry].freeze
      }.freeze

      def mind_summary(identity:, project: nil, conversation_id: nil, **)
        return { available: false, reason: :contained } unless Legion::Gaia.private_capability?(capability: :read)

        query = { conversation_id: conversation_id }.compact
        report = Legion::Gaia.mind_report(identity: identity, **(project ? {} : query))
        return report.slice(:available, :reason) unless report[:available] == true

        view = report.slice(*SUMMARY_FIELDS)
        unless project.nil?
          current = Legion::Gaia.mind_report(identity: identity, project: project, **query)
          return current.slice(:available, :reason) unless current[:available] == true

          view[:scopes] = PROJECT_SCOPES
        end
        fields = conversation_id ? %i[activity bootstrap pending_actions] : %i[activity bootstrap]
        view.merge!((current || report).slice(*fields))
        view[:understanding] = report[:understanding].slice(*UNDERSTANDING_FIELDS) if report[:understanding].is_a?(Hash)
        view[:decision] = report[:decision]&.slice(*DECISION_FIELDS) if report.key?(:decision)
        if report.key?(:preparations)
          view[:preparations] = Array(report[:preparations]).map { |row| row.slice(*PREPARATION_FIELDS) }
        end
        view[:vetoes] = Array(report[:vetoes]).map { |row| row.slice(:domain, :focus) } if report.key?(:vetoes)
        relationship_view(report: report, view: view)
      end

      # Dedicated owner controls address one project at a time. Its records
      # expose only the IDs needed for action, recognized labels and counts.
      def owner_records(identity:, project: nil, **)
        return mind_summary(identity: identity) if project.nil?
        return { available: false, reason: :contained } unless Legion::Gaia.private_capability?(capability: :read)

        report = Legion::Gaia.mind_report(identity: identity, project: project)
        return report.slice(:available, :reason) unless report[:available]

        view = { available: true }
        %i[concepts hypotheses].each do |key|
          view[key] = Array(report[key]).filter_map { |row| project_concept(row: row, tentative: key == :hypotheses) }
        end
        %i[goals pursuits].each do |key|
          view[key] = Array(report[key]).filter_map { |row| project_goal(row: row) }
        end
        view
      end

      def concept_view(row:, tentative:, **)
        return unless row.is_a?(Hash) && row[:scope].to_s == 'standing'
        return if row[:project] || !row[:topic].is_a?(String) || !row[:value].is_a?(String)

        view = row.slice(*CONCEPT_FIELDS)
        view[:tentative] = tentative
        view[:evidence_count] = evidence_count(row: row)
        view
      end

      def goal_view(row:, **)
        return unless row.is_a?(Hash)
        return if row[:project] || row[:scope].to_s == 'project'

        view = row.slice(*GOAL_FIELDS)
        view = view.except(:reason, :next_action, :review_basis) if row[:reason].to_s == 'unsupported_details'
        view.merge!(requirement_fields(row:))
        view[:evidence_count] = evidence_count(row: row) if row.key?(:evidence_ids) || row.key?(:evidence_count)
        view.delete(:content) if row[:stage]
        view[:artifact] = row[:artifact].slice(:title, :body) if verified_artifact?(row: row)
        view
      end

      def feedback_view(result:, outcome:, project: nil, **)
        view = result.slice(:recorded, :reason)
        return view unless result[:recorded] == true
        return view if %w[forgotten kept].include?(outcome.to_s)
        return view unless Legion::Gaia.private_capability?(capability: :read)

        if result[:goal]
          # A mutation receipt may predate a new hold on a prerequisite.
          # Only the current scoped read can disclose the draft.
          view[:goal] = project ? project_goal(row: result[:goal]) : goal_view(row: result[:goal])&.except(:artifact)
        elsif result[:concept]
          row = result[:concept]
          tentative = row[:tentative] == true
          view[:concept] = if project
                             project_concept(row: row, tentative: tentative)
                           else
                             concept_view(row: row, tentative: tentative)
                           end
        end
        view.compact
      end

      private

      def project_record(row:)
        return unless row.is_a?(Hash) && row[:id].is_a?(String) && row[:id].match?(/\A[0-9a-f]{64}\z/)
        return if row[:scope] && row[:scope].to_s != 'project'

        view = { id: row[:id], scope: 'project', evidence_count: evidence_count(row: row) }
        %i[forget_pending hold_capacity paused verified].each do |field|
          view[field] = row[field] if [true, false].include?(row[field])
        end
        view
      end

      def project_concept(row:, tentative:)
        view = project_record(row: row)
        return unless view && row[:scope].to_s == 'project'
        return unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::KINDS.include?(row[:kind])

        view.merge(kind: row[:kind], tentative: tentative)
      end

      def project_goal(row:)
        view = project_record(row: row)
        return unless view

        view.merge!(requirement_fields(row:))
        PROJECT_GOAL_LABELS.each do |field, allowed|
          view[field] = row[field] if allowed.include?(row[field])
        end
        signals = Legion::Extensions::Agentic::Language::PartnerSignals
        view[:focus] = row[:focus] if signals::FOCI.key?(row[:focus])
        view[:domain] = row[:domain] if signals::DOMAINS.include?(row[:domain])
        view[:method] = row[:method] if Legion::Gaia::Mind::Preparation::METHODS.key?(row[:method])
        view
      end

      # A project can expose the kind of check and its availability without
      # copying a claim, a document label or a review transcript.
      def requirement_fields(row:)
        fields = row.slice(:requires_evidence, :requires_review).select { |_, required| required == true }
        formats = Legion::Extensions::Agentic::Memory::PartnerKnowledge::APPROACHES
        fields[:deliverable] = row[:deliverable] if formats.include?(row[:deliverable])
        fields[:source_status] = 'withheld' if row[:source_status] == 'withheld'
        fields[:review_status] = 'withheld' if row[:review_status] == 'withheld'
        reason = row[:reason].to_s
        fields.merge!(Legion::Gaia::Mind::GoalSources.detail_fields(row:)) if reason == 'unsupported_details'
        fields[:reason] = reason.to_sym if fields[:requires_review] && %w[missing_review
                                                                          invalid_review].include?(reason)
        fields
      end

      def relationship_view(report:, view:)
        %i[concepts hypotheses].each do |key|
          next unless report.key?(key)

          view[key] = Array(report[key]).filter_map { |row| concept_view(row: row, tentative: key == :hypotheses) }
        end
        %i[goals pursuits].each do |key|
          next unless report.key?(key)

          view[key] = Array(report[key]).filter_map { |row| goal_view(row: row) }
        end
        filter_pending_goals(report: report, view: view)
        view
      end

      def filter_pending_goals(report:, view:)
        goals = Array(view[:goals]) + Array(view[:pursuits])
        pending = goals.filter_map { |goal| goal[:id] if goal[:forget_pending] || goal[:paused] }
        %i[selected_goal selected_pursuit].each do |key|
          next unless report.key?(key)

          candidate = goal_view(row: report[key])
          pending << candidate[:id] if candidate && (candidate[:forget_pending] || candidate[:paused])
          view[key] = candidate && pending.include?(candidate[:id]) ? nil : candidate
        end
        view[:preparations]&.reject! { |item| pending.include?(item[:goal_id]) }
      end

      def verified_artifact?(row:)
        return false if row[:forget_pending] || row[:paused]
        return false if row.values_at(:source_status, :review_status).include?('withheld')

        artifact = row[:artifact]
        row[:verified] == true && %w[ready completed].include?(row[:status].to_s) &&
          %w[feedback closed].include?(row[:stage].to_s) && artifact.is_a?(Hash) &&
          artifact[:title].is_a?(String) && artifact[:body].is_a?(String)
      end

      def evidence_count(row:)
        return row[:evidence_count] if row[:evidence_count].is_a?(Integer) && row[:evidence_count] >= 0

        Array(row[:evidence_ids]).compact.uniq.length
      end
    end

    module Disclosure
      extend Legion::Gaia::MindDisclosure

      class << self
        include Legion::Logging::Helper
      end

      module_function

      # Full partner model report — what the agent knows, how it was earned, what stays local.
      # Principal-bound: caller reads ONLY their own partner model.
      #
      # @param identity [String] the partner identity key
      # @return [Hash]
      def report(identity:, **)
        identity_str = identity.to_s
        return { available: false, reason: :missing_identity } if identity_str.strip.empty?
        return { available: false, reason: :contained } unless Legion::Gaia.private_capability?(capability: :read)

        if Legion::Gaia::BondRegistry.blocked?(identity: identity_str)
          return { available: false, reason: :identity_blocked }
        end

        mind = mind_summary(identity: identity_str)
        return mind if mind[:reason] == :contained

        {
          identity: identity_str,
          mind: mind,
          bond_state: fetch_bond_state(identity: identity_str),
          behavioral_synapses: fetch_behavioral_synapses(identity: identity_str),
          preferences: fetch_preferences(identity: identity_str),
          calibration_weights: fetch_calibration_weights(identity: identity_str),
          imprint_state: fetch_imprint_state(identity: identity_str, mind: mind),
          prediction_accuracy: fetch_prediction_accuracy(identity: identity_str),
          attribution: Legion::Gaia::ResponseAttribution.status_for(identity: identity_str),
          data_locality: data_locality(mind: mind),
          termination_available: true,
          deletion_scope: :gaia_managed_state
        }
      end

      # --- private section ---

      def data_locality(mind:, **)
        apollo = Legion::Apollo::Local.started?
        {
          partner_store: apollo ? :apollo_local : :memory_only,
          mind_store: mind[:available] ? mind[:storage] : :unavailable,
          external_processing: :deployment_dependent,
          explanation: 'Learned concepts, goals and verified drafts use a separate local store when available. ' \
                       'A suggested deletion pauses use of the item. Choose keep or explicitly confirm forgetting. ' \
                       'The configured model provider may process conversation excerpts and selected guidance. ' \
                       'Deleting GAIA state cannot guarantee deletion from provider records or backups.'
        }
      end
      private_class_method :data_locality

      def fetch_bond_state(identity:, **)
        entry = Legion::Gaia::BondRegistry.entry(identity: identity)
        return nil unless entry

        {
          bond: entry[:bond],
          strength: entry[:strength],
          origin: entry[:origin],
          reinforcement_count: entry[:reinforcement_count],
          since: entry[:since],
          preferred_channel: entry[:preferred_channel],
          lifecycle_state: Legion::Gaia::BondRegistry.bond_state(identity: identity)
        }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'disclosure.fetch_bond_state')
        nil
      end

      def fetch_behavioral_synapses(identity:, **)
        all = Legion::Gaia::BehavioralSynapse.all_for(identity: identity)
        return nil if all.empty?

        all.map do |entry|
          mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: entry[:confidence].to_f)
          {
            id: entry[:id],
            domain: entry[:domain],
            directive: entry[:directive],
            confidence: entry[:confidence],
            autonomy_mode: mode,
            status: entry[:status],
            origin: entry[:origin],
            consecutive_successes: entry[:consecutive_successes],
            consecutive_failures: entry[:consecutive_failures],
            last_reinforced_at: entry[:last_reinforced_at]
          }
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'disclosure.fetch_behavioral_synapses')
        nil
      end

      def fetch_preferences(identity:, **)
        Legion::Gaia::PartnerModel.preferences_for(identity: identity)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'disclosure.fetch_preferences')
        nil
      end

      def fetch_calibration_weights(identity:, **)
        runner = Legion::Gaia.calibration_runner_for(identity: identity, create: false)
        return nil unless runner

        result = runner.calibration_weights(identity: identity, agent_id: Legion::Gaia.agent_id)
        result.is_a?(Hash) && result[:success] == true ? result[:weights] : nil
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'disclosure.fetch_calibration_weights')
        nil
      end

      def fetch_imprint_state(identity:, mind: nil, **)
        return unless Legion::Gaia.private_capability?(capability: :read)
        return if identity.to_s.strip.empty? || Legion::Gaia::BondRegistry.blocked?(identity: identity)

        imprint = if mind.nil?
                    Legion::Gaia.mind_imprint(identity: identity)
                  elsif mind.is_a?(Hash) && mind[:available]
                    mind[:imprint]
                  end
        return imprint if imprint.is_a?(Hash)

        # A plugin may provide a scoped imprint even when the private store
        # is offline. The default coldstart runner only has node-wide data.
        runners = Legion::Gaia.registry&.runner_instances_for(identity: identity) || {}
        runner = runners.values.find do |candidate|
          Legion::Gaia::PhaseWiring.supports_keyword?(
            runner: candidate, method_name: :imprint_state_for, keyword: :identity
          )
        end
        runner&.imprint_state_for(identity: identity)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'disclosure.fetch_imprint_state')
        nil
      end

      def fetch_prediction_accuracy(identity:, **)
        runner = Legion::Gaia::Anticipation.inference_runner(identity: identity)
        agent_id = Legion::Gaia.agent_id
        return if agent_id.to_s.empty?
        return unless %i[identity agent_id].all? do |key|
          Legion::Gaia::PhaseWiring.supports_keyword?(runner: runner, method_name: :prediction_accuracy, keyword: key)
        end

        result = runner.prediction_accuracy(identity: identity, agent_id: agent_id)
        return unless result.is_a?(Hash) && result[:total_outcomes].is_a?(Integer) && result[:total_outcomes].positive?
        return unless result[:accuracy].is_a?(Numeric) && result[:accuracy].between?(0, 1)

        result.slice(:accuracy, :total_outcomes)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'disclosure.fetch_prediction_accuracy')
        nil
      end

      private_class_method :fetch_bond_state, :fetch_behavioral_synapses, :fetch_preferences,
                           :fetch_calibration_weights, :fetch_prediction_accuracy
    end
    private_constant :MindDisclosure
  end
end
