# frozen_string_literal: true

# Self-registering route module for legion-gaia.
# All routes previously defined in LegionIO/lib/legion/api/gaia.rb now live here
# and are mounted via Legion::API.register_library_routes when legion-gaia boots.
#
# LegionIO/lib/legion/api/gaia.rb is preserved for backward compatibility but guards
# its registration with defined?(Legion::Gaia::Routes) so double-registration is avoided.

require 'digest/sha2'
require 'legion/json'
require 'legion/extensions/agentic/executive/goal_management/helpers/pursuit_request'
require 'legion/gaia/correction'
require 'legion/logging/helper'
require 'legion/extensions/agentic/memory/partner_knowledge'

module Legion
  module Gaia
    module RouteInput
      include Legion::Logging::Helper

      GOAL_OUTCOMES = %w[abandoned resolved disconfirmed helpful unhelpful cancelled kept forgotten retry].freeze
      CONCEPT_OUTCOMES = %w[confirmed rejected corrected kept].freeze
      CONCEPT_ID = /\A[0-9a-f]{64}\z/
      REFERENCE = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/
      CORRELATION_FIELDS = %i[conversation_id exchange_id advisory_id in_reply_to response_exchange_id].freeze
      LOCAL_RECEIPT_FIELDS = %i[ingested observed buffer_depth session_id exchange_id cognitive_outcome learned task
                                interpreted history_changed withdrawal interaction_trace].freeze
      EVIDENCE_FAMILIES = %i[preferences choices priorities vetoes concepts anticipations feedback].freeze
      INTERPRETATION_STATUSES = %i[ineligible unavailable invalid cancelled full rejected queued
                                   interpreted partial offline skipped disabled].freeze
      INGEST_FAILURE_CODES = {
        unauthorized: 403, unauthorized_identity: 403, unattributed_identity: 403,
        not_allowed: 403, worker_mismatch: 403,
        duplicate: 409, ambiguous_legacy_input: 409, identity_blocked: 409,
        contained: 409, learning_paused: 409, policy_changed: 409,
        project_capacity: 409, binding_changed: 409,
        stale_interpretation: 409, invalid_frame: 422, invalid_input: 422, excluded: 422,
        invalid_scope: 422, invalid_event_key: 422,
        no_transport: 503, publish_failed: 503, untrusted_sender: 503, delivery_failed: 503, worker_not_found: 503,
        pending_full: 503, not_started: 503, stale_session: 503,
        router_only: 503, storage_unavailable: 503, not_recorded: 503, unavailable: 503
      }.freeze
      DREAM_REVIEW_CODES = {
        queued: { queued: 202 }.freeze,
        not_due: {
          no_signal: 200, idle_threshold: 200, backoff: 200, transition_pending: 200,
          pending_input: 200, in_flight: 200, unchanged_evidence: 200, no_dream_content: 200
        }.freeze,
        unavailable: {
          invalid_identity: 409, invalid_project: 409, identity_blocked: 409, contained: 409,
          learning_paused: 409, disabled: 409, confirmation_required: 409, stale_dream: 409,
          not_started: 503, router_only: 503, unavailable: 503, storage_unavailable: 503,
          provider_unavailable: 503, scheduler_unavailable: 503, rejected: 503, budget_exhausted: 503, deferred: 503
        }.freeze
      }.freeze

      def channel_info(channel_id:, adapter:, **)
        info = { id: channel_id, started: adapter&.started? || false }
        info[:capabilities] = adapter.capabilities if adapter
        info[:type] = adapter.class.name.split('::').last if adapter
        info
      end

      # Identity middleware owns attribution. Read the same host-issued owner
      # as native inference, without inspecting credentials or request fields.
      def authenticated_identity(env:, **)
        authenticated_owner(env: env)&.fetch(:identity)
      end

      def authenticated_owner(env:, **)
        principal = env['legion.principal']
        return unless principal.respond_to?(:to_caller_hash)

        caller = principal.to_caller_hash
        return unless caller.is_a?(Hash)

        identity = Legion::Gaia::Advisory.human_identity(caller: caller)
        { identity: identity, project: caller.dig(:requested_by, :project) } if identity
      end

      def json_object(request:, **)
        body = Legion::JSON.load(request.body.read)
        body if body.is_a?(Hash)
      rescue Legion::JSON::ParseError => e
        # Parser messages can include private fragments from the submitted turn.
        failure = e.class.new('Invalid route JSON').tap { |error| error.set_backtrace(e.backtrace) }
        handle_exception(failure, level: :warn, operation: 'gaia.route_input')
        nil
      end

      # A router can confirm a Mesh handoff, never the worker's ingestion.
      # Offline retention alone has no consumer and cannot acknowledge a turn.
      def ingest_receipt(result:, frame_id:, **)
        return rejected_receipt(reason: :unavailable) unless result.is_a?(Hash)
        return rejected_receipt(reason: result[:reason]) if result[:reason] || result[:error] || result[:queued]

        if result[:ingested] == true && !result[:routed] && result.fetch(:success, true) == true
          signal_only = result[:status] == :signal_only
          return rejected_receipt(reason: :not_recorded) unless committed_input?(result)

          { status: 200, type: signal_only ? :signal_only : :message_ingested, frame_id: frame_id,
            ingested: true, learned: result[:learned] }
        elsif result[:ingested] == false && result[:routed] == true && result[:success] == true
          { status: 202, type: :message_routed, routed: true, ingested: false }
        else
          rejected_receipt(reason: :unavailable)
        end
      end

      def ingest_data(receipt:, local_result: nil, **)
        case receipt[:status]
        when 200
          details = (local_result || receipt).slice(*LOCAL_RECEIPT_FIELDS)
          if local_result && receipt[:type] == :message_ingested
            changes = local_result[:evidence_changes]
            if changes.is_a?(Array) && (changes.empty? || EVIDENCE_FAMILIES.intersect?(changes))
              details[:evidence_changes] = EVIDENCE_FAMILIES & changes
            end
            status = local_result[:interpretation_status]
            details[:interpretation_status] = status if INTERPRETATION_STATUSES.include?(status)
          end
          if details[:cognitive_outcome].is_a?(Hash)
            details[:cognitive_outcome] = outcome_receipt(details[:cognitive_outcome])
          end
          details.merge(status: receipt[:type] == :signal_only ? 'signal_only' : 'accepted',
                        frame_id: receipt[:frame_id])
        when 202
          { status: 'routed', routed: true, ingested: false }
        else
          { status: receipt[:status] == 503 ? 'unavailable' : 'rejected',
            reason: receipt[:reason], routed: false, ingested: false }
        end
      end

      # The host owns admission. Expose only a recognized disposition and
      # its UTC deadline, never an internal task, reason string or journal.
      def dream_review_receipt(result:, **)
        fallback = { requested: false, status: :unavailable, reason: :unavailable, next_due_at: nil }
        return [503, fallback] unless result.is_a?(Hash)

        code = DREAM_REVIEW_CODES.dig(result[:status], result[:reason])
        return [503, fallback] unless code && result[:requested] == (code == 202)

        due = result[:next_due_at]
        unless due.nil? || (due.is_a?(String) && /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/.match?(due))
          return [503,
                  fallback]
        end

        [code, result.slice(:requested, :status, :reason).merge(next_due_at: due)]
      end

      def goal_feedback?(body:, goal_id:, **)
        return false unless body && direct_turn?(body: body) && GOAL_OUTCOMES.include?(body[:outcome])

        return false unless [goal_id, body[:evidence_id]].all? { |id| valid_reference?(value: id) }

        case body[:outcome]
        when 'forgotten' then body[:confirm] == true && (body.keys - %i[confirm outcome evidence_id]).empty?
        when 'kept', 'retry' then (body.keys - %i[outcome evidence_id]).empty?
        else true
        end
      end

      def goal_review_path?(goal_id:, stage:, **)
        stages = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::PursuitRequest::STAGES
        valid_reference?(value: goal_id) && (stage.nil? || stages.include?(stage))
      end

      # Only the path supplies the concept ID. The owner comes from verified
      # middleware. This endpoint cannot move a concept between projects.
      def concept_feedback(body:, concept_id:, forgetting:, **)
        return unless body && direct_turn?(body: body) && valid_reference?(value: body[:evidence_id])
        return unless concept_id.is_a?(String) && CONCEPT_ID.match?(concept_id)

        evidence = { concept_id: concept_id, evidence_id: body[:evidence_id] }
        if forgetting
          return unless body[:confirm] == true && (body.keys - %i[confirm evidence_id]).empty?

          return evidence.merge(outcome: 'forgotten', confirm: true)
        end

        return unless CONCEPT_OUTCOMES.include?(body[:outcome])
        return unless (body.keys - %i[outcome evidence_id replacement]).empty?

        evidence[:outcome] = body[:outcome]
        if body[:outcome] == 'corrected'
          return unless Legion::Extensions::Agentic::Memory::PartnerKnowledge.valid_value?(value: body[:replacement])

          evidence[:replacement] = body[:replacement]
        elsif body.key?(:replacement)
          return
        end
        evidence
      end

      # Inspect both layers before merging. An outer false must never turn an
      # incognito or replayed observation into a new authenticated human turn.
      def direct_turn?(body:, **)
        return false if Legion::Gaia.excluded_turn?(metadata: body)

        [body, body.fetch(:metadata, {})].all? { |layer| layer.fetch(:content_type, 'text').to_s == 'text' }
      end

      def human_outcome(report:, **)
        return unless report.is_a?(Hash) && report[:confirmation] == 'human_observed'
        return unless Legion::Gaia::PhaseWiring.comparable_outcome?(value: report[:actual])
        return unless report.values_at(:prediction_id, :intention_id).compact.size == 1

        identifiers = [report[:source_exchange_id], report[:prediction_id] || report[:intention_id]]
        return unless identifiers.all? { |id| valid_correlation?(value: id) }

        supported = report[:prediction_id] ? %w[correct incorrect] : %w[completed]
        return unless supported.include?(report[:outcome])

        report.slice(:prediction_id, :intention_id, :source_exchange_id, :outcome, :actual, :confirmation)
      end

      # Gut may consume structured corrections. Never merge caller-supplied keys
      # into the trusted receipt, its owner, its source IDs, or its authority.
      def ingest_metadata(body:, **)
        return if !body[:session_continuity_id].nil? && !valid_correlation?(value: body[:session_continuity_id])

        input = body[:metadata].is_a?(Hash) ? body[:metadata].merge(body) : body
        metadata = input.slice(*CORRELATION_FIELDS)
        return unless metadata.values.all? { |id| valid_correlation?(value: id) }

        metadata.merge!(source_type: :human_direct, salience: Legion::Settings[:gaia][:learning][:route_salience])
        domain = Legion::Gaia::Correction.label(value: input[:domain])
        metadata[:domain] = domain if domain
        correction = Legion::Gaia::Correction.constraint(value: input[:corrected_constraint])
        metadata[:corrected_constraint] = correction if correction
        prediction = Legion::Gaia::PhaseWiring.prediction_claim(request: input[:prediction_request])
        metadata[:prediction_request] = prediction if prediction
        outcome = human_outcome(report: input[:cognitive_outcome])
        report = input[:cognitive_outcome]
        return if report.is_a?(Hash) && report[:confirmation] == 'human_observed' && !outcome

        metadata[:cognitive_outcome] = outcome if outcome
        metadata
      end

      private

      def committed_input?(result)
        return result[:learned] == false && !result[:observed] if result[:status] == :signal_only
        return result[:learned] == true unless result.key?(:observed)

        changes = result[:evidence_changes]
        result[:status] == :accepted && result[:observed] == true && changes.is_a?(Array) &&
          result[:learned] == changes.any?
      end

      def outcome_receipt(outcome)
        receipt = outcome.slice(:recorded, :status, :reason)
        %i[prediction intention].each do |kind|
          row = outcome[kind]
          next unless row.is_a?(Hash)

          receipt[kind] = row.slice(:resolved, :status, :reason, :outcome, :prediction_id, :intention_id)
        end
        receipt
      end

      def rejected_receipt(reason:)
        reason = :unavailable unless INGEST_FAILURE_CODES.key?(reason)
        { status: INGEST_FAILURE_CODES.fetch(reason), type: :message_rejected,
          reason: reason, ingested: false, routed: false }
      end

      def valid_reference?(value:) = value.is_a?(String) && REFERENCE.match?(value)

      def valid_correlation?(value:) = value.is_a?(String) && !value.strip.empty? && value.bytesize <= 256
    end

    module OwnerRoutes
      include Legion::Logging::Helper

      # Only direct HTTP input needs a scoped occurrence. The LLM producer
      # already assigns one, and standing callers keep their historical IDs.
      def owner_input(body:, project:, **)
        metadata = ingest_metadata(body: body)
        return metadata if !metadata || project.nil?

        metadata[:project] = project
        exchange = metadata[:exchange_id]
        return metadata unless exchange
        return unless Legion::Gaia::Mind::Store.valid_id?(value: exchange)

        metadata[:submitted_exchange_id] = exchange
        metadata[:exchange_id] = Digest::SHA256.hexdigest(Legion::JSON.dump(['gaia/ingest', project, exchange]))
        metadata
      end

      def register_owner_route(app:, verb:, path:, **, &handler)
        app.public_send(verb, path) do
          cache_control :private, :no_store
          halt 503, json_error('gaia_unavailable', 'gaia is not started') unless gaia_available?
          owner = Legion::Gaia::Routes.authenticated_owner(env: request.env)
          halt 401, json_error('authentication_required', 'a human principal is required') unless owner
          if verb == :get && !Legion::Gaia.private_capability?(capability: :read)
            halt 409, json_error('contained', 'private state is unavailable')
          end

          instance_exec(owner[:identity], owner[:project], &handler)
        end
      end

      def register_mind_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/mind') do |identity, project|
          conversation = params[:conversation_id]
          query = conversation ? { conversation_id: conversation } : {}
          report = Legion::Gaia::Disclosure.mind_summary(identity: identity, project: project, **query)
          json_response(report, status_code: report[:available] ? 200 : 409)
        end
      end

      def register_question_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/questions/:question_id') do |identity, project|
          id = params[:question_id]
          valid = request.env['QUERY_STRING'].to_s.empty? && request.body&.read(1).to_s.empty? &&
                  params.keys.map(&:to_s).sort == ['question_id'] &&
                  Legion::Gaia::Mind::RetainedQuestion.question_id?(value: id)
          halt 400, json_error('invalid_request', 'use one retained question ID') unless valid

          result = Legion::Gaia.retained_question_status(identity: identity, question_id: id, project: project)
          status_code = if result[:reason] == :not_found
                          404
                        elsif result[:available]
                          200
                        else
                          409
                        end
          fields = %i[available question_id retained_revision source_revision status reason support trace_count]
          json_response(result.slice(*fields), status_code: status_code)
        end
      end

      def register_dream_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/dream') do |identity, project|
          unless params.empty? && request.body&.read(1).to_s.empty?
            halt 400, json_error('invalid_request', 'dream history accepts no parameters')
          end

          report = Legion::Gaia.dream_history(identity: identity, project: project)
          if report[:available]
            entries = report.fetch(:entries).map do |entry|
              entry.slice(:recorded_at, :source, :disposition, :categories, :narrative)
            end
            json_response(report.slice(:available, :reviews).merge(entries: entries))
          else
            json_response(report.slice(:available, :reason), status_code: 409)
          end
        end

        register_owner_route(app: app, verb: :post, path: '/api/gaia/dream') do |identity, project|
          body = Legion::Gaia::Routes.json_object(request: request)
          unless body == {} && params.empty?
            halt 400,
                 json_error('invalid_request', 'dream review requires an empty JSON object and no query parameters')
          end

          result = Legion::Gaia.request_dream_review(identity: identity, project: project)
          code, data = Legion::Gaia::Routes.dream_review_receipt(result: result)
          json_response(data, status_code: code)
        end
      end

      def register_concepts_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/concepts') do |identity, project|
          report = Legion::Gaia::Disclosure.owner_records(identity: identity, project: project)
          halt 409, json_response(report, status_code: 409) unless report[:available]

          page_size = Legion::Settings[:gaia][:knowledge][:concept_page_size]
          limit = (Integer(params[:limit], exception: false) || page_size).clamp(1, 100)
          concepts = Array(report[:concepts]) + Array(report[:hypotheses])
          page = concepts.first(limit)
          json_response({ concepts: page, count: page.size, total: concepts.size })
        end
      end

      def register_goals_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/goals') do |identity, project|
          unless params.empty? && request.body&.read(1).to_s.empty?
            halt 400, json_error('invalid_request', 'goal listing accepts no parameters')
          end

          report = Legion::Gaia::Disclosure.owner_records(identity: identity, project: project)
          halt 409, json_response(report, status_code: 409) unless report[:available]

          goals = (Array(report[:pursuits]) + Array(report[:goals])).map do |entry|
            entry.slice(:id, :status, :stage, :kind, :deliverable, :verified, :evidence_count, :paused, :forget_pending)
          end
          json_response({ scope: project ? 'project' : 'standing', goals: goals, count: goals.size })
        end
      end

      def register_detail_route(app:, **)
        { concept: %i[concepts hypotheses], goal: %i[pursuits goals] }.each do |kind, fields|
          register_owner_route(app: app, verb: :get, path: "/api/gaia/#{kind}s/:#{kind}_id") do |identity, project|
            report = Legion::Gaia::Disclosure.owner_records(identity: identity, project: project)
            halt 409, json_response(report, status_code: 409) unless report[:available]

            id = params[:"#{kind}_id"]
            records = fields.flat_map { |field| Array(report[field]) }
            matches = records.select { |entry| entry[:id] == id }
            halt 404, json_error('not_found', 'unavailable record') unless matches.one?

            json_response({ kind => matches.first })
          end
        end
      end

      def register_goal_review_routes(app:, **)
        base = '/api/gaia/goals/:goal_id/review'
        [base, "#{base}/:stage"].each do |path|
          keys = path == base ? %w[goal_id] : %w[goal_id stage]
          register_owner_route(app: app, verb: :get, path: path) do |identity, project|
            id = params[:goal_id]
            stage = params[:stage]
            unless request.env['QUERY_STRING'].to_s.empty? && request.body&.read(1).to_s.empty? &&
                   params.keys.map(&:to_s).sort == keys &&
                   Legion::Gaia::Routes.goal_review_path?(goal_id: id, stage: stage)
              halt 400, json_error('invalid_request', 'use a goal ID and optionally plan, work or verify')
            end

            report = Legion::Gaia.goal_review(identity: identity, project: project, goal_id: id, stage: stage)
            halt 404, json_error('not_found', 'unavailable goal') if report[:reason] == :not_found
            halt 409, json_error('unavailable', 'goal review unavailable') unless report[:available]

            json_response(report.slice(:goal, :research_status, :research_withheld, :steps))
          end
        end
      end

      def register_concept_feedback_route(app:, **)
        routes = { post: '/api/gaia/concepts/:concept_id/feedback', delete: '/api/gaia/concepts/:concept_id' }
        routes.each do |verb, path|
          register_owner_route(app: app, verb: verb, path: path) do |identity, project|
            body = Legion::Gaia::Routes.json_object(request: request)
            evidence = Legion::Gaia::Routes.concept_feedback(
              body: body, concept_id: params[:concept_id], forgetting: verb == :delete
            )
            halt 400, json_error('invalid_feedback', 'invalid concept feedback or confirmation') unless evidence

            evidence[:project] = project unless project.nil?
            result = Legion::Gaia.record_concept_feedback(identity: identity, **evidence)
            view = Legion::Gaia::Disclosure.feedback_view(result: result, outcome: evidence[:outcome], project: project)
            json_response(view, status_code: view[:recorded] ? 200 : 409)
          end
        end
      end

      def register_goal_feedback_route(app:, **)
        register_owner_route(app: app, verb: :post, path: '/api/gaia/goals/:goal_id/feedback') do |identity, project|
          body = Legion::Gaia::Routes.json_object(request: request)
          goal_id = params[:goal_id]
          unless Legion::Gaia::Routes.goal_feedback?(body: body, goal_id: goal_id)
            halt 400, json_error('invalid_feedback', 'Provide a goal ID, evidence ID and a valid goal outcome')
          end

          evidence = body.slice(:outcome, :evidence_id)
          evidence[:confirm] = true if body[:outcome] == 'forgotten'
          evidence[:project] = project unless project.nil?
          result = Legion::Gaia.record_goal_feedback(identity: identity, goal_id: goal_id, **evidence)
          view = Legion::Gaia::Disclosure.feedback_view(result: result, outcome: body[:outcome], project: project)
          json_response(view, status_code: view[:recorded] ? 200 : 409)
        end
      end

      def register_mind_routes(app:, **)
        register_mind_route(app: app)
        register_question_route(app: app)
        register_dream_route(app: app)
        register_concepts_route(app: app)
        register_goal_review_routes(app: app)
        register_goals_route(app: app)
        register_detail_route(app: app)
        register_concept_feedback_route(app: app)
        register_goal_feedback_route(app: app)
      end
    end

    module Routes
      extend Legion::Gaia::RouteInput
      extend Legion::Gaia::OwnerRoutes

      class << self
        include Legion::Logging::Helper
      end

      # Sinatra supplies its application as a positional registration callback.
      def self.registered(app, **)
        # Hosts can load just this route file before loading the GAIA facade.
        require 'legion/gaia'
        register_helpers(app: app)
        register_endpoints(app: app)
      end

      def self.register_helpers(app:, **)
        app.helpers Legion::Logging::Helper
        app.helpers do
          unless method_defined?(:gaia_available?)
            define_method(:gaia_available?) do
              Legion::Gaia.started?
            end
          end

          unless method_defined?(:gaia_buffer_max_size)
            define_method(:gaia_buffer_max_size) do
              Legion::Settings[:gaia][:tick][:signal_capacity]
            end
          end
        end

        app.helpers do
          unless method_defined?(:json_response)
            define_method(:json_response) do |data, status_code: 200|
              content_type :json
              status status_code
              Legion::JSON.dump({ data: data })
            end
          end

          unless method_defined?(:json_error)
            define_method(:json_error) do |code, message, status_code: nil|
              content_type :json
              status status_code if status_code
              Legion::JSON.dump({ error: { code: code, message: message } })
            end
          end
        end
      end

      def self.register_endpoints(app:, **)
        register_status_route(app: app)
        register_ticks_route(app: app)
        register_channels_route(app: app)
        register_buffer_route(app: app)
        register_sessions_route(app: app)
        register_teams_webhook_route(app: app)
        Legion::Gaia::Channels::Slack::WebhookHandler.register(app: app)
        register_ingest_route(app: app)
        register_bond_terminate_route(app: app)
        register_partner_report_route(app: app)
        register_mind_routes(app: app)
      end

      def self.register_status_route(app:, **)
        app.get '/api/gaia/status' do
          if gaia_available?
            cache_control :private, :no_store
            if Legion::Gaia.private_capability?(capability: :read)
              identity = Legion::Gaia::Routes.authenticated_identity(env: request.env)
            end
            json_response(Legion::Gaia.status(identity: identity))
          else
            json_response({ started: false }, status_code: 503)
          end
        end
      end

      def self.register_ticks_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/ticks') do |identity, project|
          if Legion::Gaia::BondRegistry.blocked?(identity: identity)
            halt 409, json_error('identity_blocked', 'private history is unavailable')
          end

          tick = Legion::Settings[:gaia][:tick]
          limit = (params[:limit] || tick[:history_limit]).to_i.clamp(1, tick[:history_capacity])
          page = Legion::Gaia.tick_page(identity: identity, project: project, conversation_id: params[:conversation_id],
                                        limit: limit)
          json_response(page)
        end
      end

      def self.register_channels_route(app:, **)
        app.get '/api/gaia/channels' do
          halt 503, json_error('gaia_unavailable', 'gaia is not started') unless gaia_available?

          registry = Legion::Gaia.channel_registry
          return json_response({ channels: [] }) unless registry

          channels = registry.active_channels.map do |ch_id|
            adapter = registry.adapter_for(ch_id)
            Legion::Gaia::Routes.channel_info(channel_id: ch_id, adapter: adapter)
          end

          json_response({ channels: channels, count: channels.size })
        end
      end

      def self.register_buffer_route(app:, **)
        app.get '/api/gaia/buffer' do
          halt 503, json_error('gaia_unavailable', 'gaia is not started') unless gaia_available?

          depth = Legion::Gaia.sensory_buffer&.size || 0
          json_response({
                          depth: depth,
                          empty: depth.zero?,
                          max_size: gaia_buffer_max_size
                        })
        end
      end

      def self.register_sessions_route(app:, **)
        app.get '/api/gaia/sessions' do
          halt 503, json_error('gaia_unavailable', 'gaia is not started') unless gaia_available?

          store = Legion::Gaia.session_store
          json_response({
                          count: store&.size || 0,
                          active: gaia_available?
                        })
        end
      end

      def self.register_teams_webhook_route(app:, **)
        app.post '/api/channels/teams/webhook' do
          cache_control :private, :no_store
          body = request.body.read

          adapter = Legion::Gaia::Routes.teams_adapter
          unless adapter
            log.warn 'API POST /api/channels/teams/webhook returned 503: teams adapter not available'
            halt 503, json_response({ error: 'teams adapter not available' }, status_code: 503)
          end

          result = Legion::Gaia::Channels::Teams::WebhookHandler.new(adapter: adapter).handle(
            request_body: body,
            auth_header: request.env['HTTP_AUTHORIZATION']
          )
          if result[:status] != 200 && !%i[message_routed message_rejected].include?(result[:type])
            log.warn "Teams webhook rejected status=#{result[:status]}"
            halt result[:status], json_response({ error: result[:type], detail: result[:detail] },
                                                status_code: result[:status])
          end

          log.info "Teams webhook status=#{result[:status]}"
          json_response(Legion::Gaia::Routes.ingest_data(receipt: result), status_code: result[:status])
        end
      end

      # The host may delegate only the exact Teams webhook. WebhookHandler
      # still requires and validates the Bot Framework bearer on every POST.
      def self.authenticates_teams_webhook?(**)
        adapter = teams_adapter
        adapter.is_a?(Legion::Gaia::Channels::TeamsAdapter) && !adapter.app_id.to_s.strip.empty?
      end

      def self.teams_adapter(**)
        # Middleware can ask about webhook authentication before registration.
        require 'legion/gaia'
        Legion::Gaia.channel_registry&.adapter_for(:teams)
      end

      def self.register_ingest_route(app:, **)
        register_owner_route(app: app, verb: :post, path: '/api/gaia/ingest') do |identity, project|
          body = Legion::Gaia::Routes.json_object(request: request)
          halt 400, json_error('invalid_input', 'expected a JSON object') unless body
          unless Legion::Gaia::Routes.direct_turn?(body: body)
            halt 422, json_error('ineligible_turn', 'expected an original human text turn with learning enabled')
          end
          content = body[:content]
          unless content.is_a?(String) && !content.strip.empty?
            halt 400, json_error('missing_content', 'text content is required')
          end
          metadata = Legion::Gaia::Routes.owner_input(body: body, project: project)
          halt 400, json_error('invalid_input', 'invalid turn identifiers') unless metadata

          frame = Legion::Gaia::InputFrame.new(
            content: content, channel_id: :api, content_type: :text,
            auth_context: { principal_id: identity },
            principal_id: identity,
            session_continuity_id: body[:session_continuity_id],
            metadata: metadata
          )

          result = Legion::Gaia.ingest(input_frame: frame)
          receipt = Legion::Gaia::Routes.ingest_receipt(result: result, frame_id: frame.id)
          log.info "GAIA ingest status=#{receipt[:status]}"
          data = Legion::Gaia::Routes.ingest_data(receipt: receipt, local_result: result)
          json_response(data, status_code: receipt[:status])
        end
      end

      def self.register_bond_terminate_route(app:, **)
        register_owner_route(app: app, verb: :delete, path: '/api/gaia/bond/:identity') do |identity|
          unless params[:identity] == identity
            halt 403, json_error('identity_mismatch', 'authenticated owner is required')
          end

          result = Legion::Gaia::DeathProtocol.terminate_bond!(identity: identity, confirm: true)
          json_response(result)
        end
      end

      def self.register_partner_report_route(app:, **)
        register_owner_route(app: app, verb: :get, path: '/api/gaia/partner/:identity/report') do |identity|
          unless [identity, 'me'].include?(params[:identity])
            halt 403, json_error('identity_mismatch', 'authenticated owner is required')
          end

          result = Legion::Gaia::Disclosure.report(identity: identity)
          json_response(result, status_code: result[:available] == false ? 409 : 200)
        end
      end

      class << self
        private :register_helpers, :register_endpoints,
                :register_owner_route, :register_mind_route, :register_dream_route,
                :register_question_route,
                :register_goal_feedback_route, :register_goal_review_routes, :register_mind_routes,
                :register_concepts_route, :register_detail_route, :register_concept_feedback_route,
                :register_status_route, :register_ticks_route, :register_channels_route,
                :register_buffer_route, :register_sessions_route, :register_teams_webhook_route,
                :register_ingest_route, :register_bond_terminate_route, :register_partner_report_route
      end
    end
    private_constant :RouteInput, :OwnerRoutes
  end
end
