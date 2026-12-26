# frozen_string_literal: true

require 'legion/json'

RSpec.describe Legion::Gaia::Channels::Teams::WebhookHandler do
  let(:adapter) { Legion::Gaia::Channels::TeamsAdapter.new(app_id: 'test-app-id') }
  subject(:handler) { described_class.new(adapter: adapter) }

  before { allow(adapter).to receive(:validate_inbound).with(token: 'verified-token').and_return({ valid: true }) }

  let(:message_activity) do
    {
      'id' => 'act-1',
      'type' => 'message',
      'text' => 'hello',
      'serviceUrl' => 'https://smba.trafficmanager.net/teams/',
      'from' => { 'id' => 'user-1', 'name' => 'Alice', 'aadObjectId' => 'oid-1' },
      'recipient' => { 'id' => 'bot-1' },
      'conversation' => { 'id' => 'conv-1', 'tenantId' => 'tid-1' },
      'channelData' => { 'tenant' => { 'id' => 'tid-1' } },
      'entities' => []
    }
  end

  describe '#handle' do
    context 'with a prior delivered response' do
      include_context 'a verified GAIA partnership'

      let(:person) { 'teams:tid-1:oid-1' }

      it 'accepts a verified neutral message while keeping it distinct from signal-only input' do
        body = Legion::JSON.dump(message_activity.merge('text' => 'Hello'))
        receipt = handler.handle(request_body: body, auth_header: 'Bearer verified-token')
        expect(receipt).to include(status: 200, type: :message_ingested, ingested: true, learned: false)
        expect(report).to include(observations: 1, preferences: {})
      end

      it 'correlates a native reply once without treating its new activity ID as the old response' do
        2.times { submit(text: 'The rollback check helped.', thread: 'conv-1') }
        submit(text: 'Can we ship?', id: 'decision', thread: 'conv-1')
        offer = advice(id: 'decision', thread: 'conv-1')
        receipt = { adjustment_ids: offer.fetch(:partner_directives).map { |item| item[:id] },
                    conversation_id: 'conv-1', exchange_id: 'decision', response_id: 'bot-activity',
                    delivery_status: :sent, context_key: offer.dig(:selected, :context_key) }
        result = Legion::Gaia.record_response_applied(identity: person, advisory_id: offer.fetch(:advisory_id),
                                                      applied: receipt)
        expect(result).to include(recorded: true, durable: true)

        activity = message_activity.merge('text' => 'The rollback check did not help.', 'replyToId' => 'bot-activity')
        options = { request_body: Legion::JSON.dump(activity), auth_header: 'Bearer verified-token' }
        expect(Legion::Gaia).not_to receive(:respond)
        expect(handler.handle(**options)).to include(status: 200, ingested: true, learned: true)
        expect(Legion::Gaia.partner_observations.last).to include(identity: person, in_reply_to: 'bot-activity',
                                                                  observed_exchange_id: 'act-1')
        expect(handler.handle(**options)).to include(status: 409, ingested: false, reason: :duplicate)
        expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)).to include(completed: 1)
        expect(report).to include(observations: 4, selected_goal: nil)
      end
    end

    context 'with message activity' do
      it 'translates and returns success' do
        expect(Legion::Gaia).to receive(:ingest).once.and_return(ingested: true, learned: true)
        result = handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token')
        expect(result[:status]).to eq(200)
        expect(result[:type]).to eq(:message_ingested)
        expect(result[:frame_id]).to be_a(String)
      end

      it 'reports accepted handoff without implying worker-side ingestion or disclosing identifiers' do
        allow(Legion::Gaia).to receive(:ingest).and_return(
          success: true, routed: true, ingested: false, worker_id: 'private', frame_id: 'private', identity: 'private'
        )
        result = handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token')
        expect(result).to eq(status: 202, type: :message_routed, routed: true, ingested: false)
      end

      it 'requires a definite learning receipt or an explicit signal-only disposition' do
        [{ ingested: true }, { ingested: true, learned: false }, { ingested: true, learned: nil }].each do |result|
          allow(Legion::Gaia).to receive(:ingest).and_return(result)
          expect(handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token'))
            .to include(status: 503, ingested: false, reason: :not_recorded)
        end
        allow(Legion::Gaia).to receive(:ingest).and_return(ingested: true, learned: false, status: :signal_only)
        receipt = handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token')
        expect(receipt).to include(status: 200, type: :signal_only, ingested: true, learned: false)
        expect(Legion::Gaia::Routes.ingest_data(receipt: receipt)).to include(status: 'signal_only', learned: false)
      end

      it 'never acknowledges an unconfirmed, inconsistent, or locally retained message' do
        failures = [
          nil, {}, { ingested: 'yes' }, { success: false, ingested: true, learned: true },
          { routed: true, ingested: false }, { routed: true, success: false, ingested: false },
          { routed: true, success: true, ingested: true }, { routed: false, ingested: false, reason: 'private' },
          { routed: false, ingested: false, queued: true, reason: :worker_not_found, identity: 'private' }
        ]
        failures.each do |failure|
          allow(Legion::Gaia).to receive(:ingest).and_return(failure)
          result = handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token')
          expect(result).to include(status: 503, type: :message_rejected, ingested: false, routed: false)
          expect(result.keys).to contain_exactly(:status, :type, :reason, :ingested, :routed)
          expect(%i[worker_not_found unavailable]).to include(result[:reason])
        end
      end

      it 'keeps authorization, policy and input rejections separate from transport failures' do
        { unauthorized: 403, not_allowed: 403, identity_blocked: 409, excluded: 422,
          invalid_frame: 422, stale_session: 503, not_started: 503 }.each do |reason, status|
          allow(Legion::Gaia).to receive(:ingest).and_return(ingested: false, reason: reason)
          result = handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token')
          expect(result).to eq(status: status, type: :message_rejected, reason: reason, ingested: false, routed: false)
        end
      end

      it 'parses JSON string body' do
        json_body = Legion::JSON.dump(message_activity)
        expect(Legion::Gaia).to receive(:ingest) do |input_frame:, **|
          expect(input_frame.authenticated_identity).to eq('teams:tid-1:oid-1')
          expect(input_frame.metadata).to include(conversation_id: 'conv-1', tenant_id: 'tid-1', exchange_id: 'act-1')
          { ingested: true, learned: true }
        end
        result = handler.handle(request_body: json_body, auth_header: 'Bearer verified-token')
        expect(result[:status]).to eq(200)
        expect(result[:type]).to eq(:message_ingested)
      end
    end

    context 'with conversationUpdate activity' do
      let(:update_activity) do
        message_activity.merge(
          'type' => 'conversationUpdate',
          'membersAdded' => [{ 'id' => 'user-2' }],
          'membersRemoved' => []
        )
      end

      it 'returns conversation update response' do
        result = handler.handle(request_body: update_activity, auth_header: 'Bearer verified-token')
        expect(result[:status]).to eq(200)
        expect(result[:type]).to eq(:conversation_update)
        expect(result[:members_added]).to eq(1)
        expect(result[:members_removed]).to eq(0)
      end

      it 'stores conversation reference' do
        handler.handle(request_body: update_activity, auth_header: 'Bearer verified-token')
        ref = adapter.conversation_store.conversation(conversation_id: 'conv-1')
        expect(ref).not_to be_nil
      end
    end

    context 'with invoke activity' do
      let(:invoke_activity) do
        message_activity.merge('type' => 'invoke', 'name' => 'adaptiveCard/action')
      end

      it 'returns invoke response' do
        result = handler.handle(request_body: invoke_activity, auth_header: 'Bearer verified-token')
        expect(result[:status]).to eq(200)
        expect(result[:type]).to eq(:invoke)
        expect(result[:activity_type]).to eq('adaptiveCard/action')
      end
    end

    context 'with unknown activity type' do
      let(:unknown_activity) { message_activity.merge('type' => 'typing') }

      it 'returns ignored response' do
        result = handler.handle(request_body: unknown_activity, auth_header: 'Bearer verified-token')
        expect(result[:status]).to eq(200)
        expect(result[:type]).to eq(:ignored)
      end
    end

    context 'with invalid payload' do
      it 'returns error for unparseable body' do
        result = handler.handle(request_body: 'not json at all {{{')
        expect(result[:status]).to eq(400)
        expect(result[:type]).to eq(:invalid_payload)
      end
    end

    context 'when translation fails' do
      it 'returns bad request instead of auth failure' do
        allow(adapter).to receive(:translate_inbound).and_return(nil)
        result = handler.handle(request_body: message_activity, auth_header: 'Bearer verified-token')
        expect(result[:status]).to eq(400)
        expect(result[:type]).to eq(:translate_failed)
      end
    end

    context 'with auth validation' do
      before { allow(adapter).to receive(:validate_inbound).and_call_original }

      it 'rejects missing auth when an app_id is configured' do
        result = handler.handle(request_body: message_activity)
        expect(result[:status]).to eq(401)
        expect(result[:type]).to eq(:missing_auth)
      end

      it 'rejects a token without the Bearer authentication scheme before translation' do
        expect(adapter).not_to receive(:translate_inbound)
        expect(Legion::Gaia).not_to receive(:ingest)
        result = handler.handle(request_body: message_activity, auth_header: 'verified-token')
        expect(result).to eq(status: 401, type: :auth_failed, detail: :invalid_bearer)
      end

      it 'rejects invalid token when auth_header provided' do
        result = handler.handle(request_body: message_activity, auth_header: 'Bearer invalid-token')
        expect(result[:status]).to eq(401)
        expect(result[:type]).to eq(:auth_failed)
      end

      it 'cannot bypass authentication by omitting app configuration' do
        unauthenticated = described_class.new(adapter: Legion::Gaia::Channels::TeamsAdapter.new)
        expect(Legion::Gaia).not_to receive(:ingest)
        result = unauthenticated.handle(request_body: message_activity)
        expect(result).to include(status: 401, type: :auth_failed, detail: :no_app_id)
      end
    end
  end
end
