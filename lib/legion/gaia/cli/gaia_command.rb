# frozen_string_literal: true

require 'legion/exception'
require 'legion/logging'
require 'legion/logging/helper'
require 'thor'
require 'net/http'
require 'openssl'
require 'securerandom'
require 'legion/json'
require 'legion/cli/connection'
require 'legion/cli/error'
require 'legion/cli/output'
require 'legion/cli/owner_request'

if Legion::CLI.autoload?(:Gaia) || Legion::CLI.const_defined?(:Gaia, false)
  raise LoadError, 'Retire the existing host GAIA command owner before loading this implementation'
end

require 'legion/gaia/cli/support'
require 'legion/gaia/cli/owner_actions'
require 'legion/gaia/cli/presentation'
require 'legion/gaia/cli/research_presentation'
require 'legion/gaia/cli/response'

module Legion
  module CLI
    class Gaia < Thor
      include Legion::Logging::Helper
      include Legion::CLI::OwnerRequest

      OUTCOMES = %w[helpful unhelpful cancelled resolved abandoned disconfirmed kept forgotten retry].freeze
      REVIEW_STAGES = %w[plan work verify].freeze
      REVIEW_APPROACHES = %w[checklist comparison diagnostic_questions draft].freeze
      CITATION_REASONS = %w[missing_evidence conflicting_evidence invalid_citation].freeze
      REFERENCE = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/
      CONCEPT_ID = /\A[0-9a-f]{64}\z/
      REPLACEMENT_BYTES = 320
      DREAM_STATUSES = { '202' => 'queued', '200' => 'not_due', '409' => 'unavailable', '503' => 'unavailable' }.freeze

      def self.exit_on_failure?
        true
      end

      class_option :json,       type: :boolean, default: false, desc: 'Output as JSON'
      class_option :no_color,   type: :boolean, default: false, desc: 'Disable color output'
      class_option :verbose,    type: :boolean, default: false, aliases: ['-V'], desc: 'Verbose logging'
      class_option :config_dir, type: :string,  desc: 'Config directory path'
      class_option :port,       type: :numeric, default: 4567, desc: 'API port'
      class_option :host,       type: :string,  default: '127.0.0.1', desc: 'API host'
      class_option :tls, type: :boolean, default: false, desc: 'Use HTTPS (required for credentials off loopback)'
      class_option :project, type: :string, desc: 'Project name assigned by the daemon to this owner'
      class_option :identity_token_file, type: :string, desc: 'Owner-only file with a Legion human JWT'

      desc 'mind', 'Show your GAIA goals, evidence and preparations'
      def mind(**)
        owner_action do
          data = owner_request(path: '/api/gaia/mind')
          json_output? ? formatter.json(data) : show_mind(data: data)
        end
      end

      desc 'goals', 'List the goals you can inspect in the selected scope'
      def goals(**)
        owner_action do
          data = owner_request(path: '/api/gaia/goals')
          expected = options[:project] ? 'project' : 'standing'
          items = data[:goals]
          unless data[:scope] == expected && items.is_a?(Array) && items.size == data[:count] &&
                 items.all? { |entry| entry.is_a?(Hash) && entry[:id].is_a?(String) && Legion::CLI::Gaia::REFERENCE.match?(entry[:id]) }
            raise Legion::CLI::Error, 'Unexpected GAIA goal list'
          end

          next formatter.json(data) if json_output?

          formatter.header("GAIA #{expected} goals (#{items.size})")
          items.each do |item|
            labels = [goal_status_label(item: item), *item.values_at(:stage, :deliverable, :kind)].compact
            formatter.info(terminal_text(value: "#{item[:id]} [#{labels.join(' · ')}]"))
          end
        end
      end

      # Thor invokes command methods with positional arguments from ARGV.
      # These adapters pass named values into the owner operations.
      desc 'goal GOAL_ID', 'Inspect a goal and any verified work GAIA prepared'
      def goal(goal_id, **)
        inspect_goal(goal_id: goal_id)
      end

      desc 'review GOAL_ID', 'Inspect the research turns and sources behind a goal'
      option :stage, type: :string, desc: 'Show only one stage (plan, work or verify)'
      def review(goal_id, **)
        review_goal(goal_id: goal_id, stage: options[:stage])
      end

      desc 'feedback GOAL_ID OUTCOME', "Give feedback on a goal (#{Legion::CLI::Gaia::OUTCOMES.join(', ')})"
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      option :confirm, type: :boolean, default: false, desc: 'Required to forget a goal'
      def feedback(goal_id, outcome, **)
        record_goal_feedback(goal_id: goal_id, outcome: outcome)
      end

      desc 'concepts', 'List your learned concepts and tentative hypotheses'
      option :limit, type: :numeric, default: 20, desc: 'Show 1 to 100 items'
      def concepts(**)
        owner_action do
          limit = options[:limit]
          unless limit.is_a?(Integer) && limit.between?(
            1, 100
          )
            raise Legion::CLI::Error,
                  'Limit must be a whole number from 1 to 100'
          end

          data = owner_request(path: "/api/gaia/concepts?limit=#{limit}")
          raise Legion::CLI::Error, 'Unexpected GAIA concepts response' unless data[:concepts].is_a?(Array)

          json_output? ? formatter.json(data) : show_concepts(data: data)
        end
      end

      desc 'concept CONCEPT_ID', 'Inspect one item GAIA learned about you'
      def concept(concept_id, **)
        inspect_concept(concept_id: concept_id)
      end

      desc 'confirm CONCEPT_ID', 'Confirm one tentative concept'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      def confirm(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'confirmed')
      end

      desc 'correct CONCEPT_ID', 'Replace one concept with a single line from standard input'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      def correct(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'corrected')
      end

      desc 'reject CONCEPT_ID', 'Tell GAIA this concept is inaccurate'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this feedback'
      def reject(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'rejected')
      end

      desc 'keep CONCEPT_ID', 'Keep this concept and clear a pending forget request'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this request'
      def keep(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'kept')
      end

      desc 'forget CONCEPT_ID', 'Forget this concept after explicit confirmation'
      option :confirm, type: :boolean, default: false, desc: 'Required to forget a concept'
      option :evidence_id, type: :string, desc: 'Stable ID for retrying this request'
      def forget(concept_id, **)
        concept_feedback(id: concept_id, outcome: 'forgotten')
      end

      desc 'status', 'Show GAIA cognitive coordination status'
      def status(**)
        out  = formatter
        data = api_get('/api/gaia/status')

        if data.nil?
          show_not_running(out)
        elsif json_output?
          out.json(data)
        else
          show_status(out, data)
        end
      end
      default_task :status

      desc 'channels', 'List registered GAIA communication channels'
      def channels(**)
        out  = formatter
        data = api_get('/api/gaia/channels')

        if data.nil?
          show_not_running(out)
          return
        end

        if json_output?
          out.json(data)
          return
        end

        channels_list = data[:channels] || []
        out.header("GAIA Channels (#{channels_list.size})")
        if channels_list.empty?
          puts '  No channels registered.'
        else
          channels_list.each do |ch|
            status_str = ch[:started] ? 'active' : 'stopped'
            caps = ch[:capabilities]&.any? ? " [#{ch[:capabilities].join(', ')}]" : ''
            puts "  #{ch[:id]} (#{ch[:type] || 'unknown'}) - #{status_str}#{caps}"
          end
        end
      end

      desc 'buffer', 'Show sensory buffer status'
      def buffer(**)
        out  = formatter
        data = api_get('/api/gaia/buffer')

        if data.nil?
          show_not_running(out)
          return
        end

        unless data.is_a?(Hash) && data[:depth].is_a?(Integer) && data[:depth] >= 0 && [true,
                                                                                        false].include?(data[:empty])
          out.error('GAIA buffer status is unavailable')
          raise SystemExit, 1
        end

        if json_output?
          out.json(data)
          return
        end

        out.header('GAIA Sensory Buffer')
        out.detail({
                     'Depth' => data[:depth].to_s,
                     'Empty' => data[:empty].to_s,
                     'Max Size' => (data[:max_size] || 'unknown').to_s
                   })
      end

      desc 'sessions', 'Show active session count'
      def sessions(**)
        out  = formatter
        data = api_get('/api/gaia/sessions')

        if data.nil?
          show_not_running(out)
          return
        end

        if json_output?
          out.json(data)
          return
        end

        out.header('GAIA Sessions')
        out.detail({
                     'Active Sessions' => (data[:count] || 0).to_s,
                     'System Active' => (data[:active] || false).to_s
                   })
      end

      no_commands do
        include Legion::Gaia::CLI::Support
        include Legion::Gaia::CLI::OwnerActions
        include Legion::Gaia::CLI::Presentation
        include Legion::Gaia::CLI::ResearchPresentation
        include Legion::Gaia::CLI::Response
      end
    end
  end
end
