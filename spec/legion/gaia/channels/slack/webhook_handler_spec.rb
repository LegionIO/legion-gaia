# frozen_string_literal: true

require 'spec_helper'
require 'openssl'
require 'rack/mock'
require 'sinatra/base'

RSpec.describe Legion::Gaia::Channels::Slack::WebhookHandler do
  include_context 'a verified GAIA partnership'

  let(:key) { SecureRandom.hex(32) }
  let(:owner) { 'slack:TONE:UREADER' }
  let(:adapter) { Legion::Gaia.channel_registry.adapter_for(:slack) }
  let(:client) do
    app = Class.new(Sinatra::Base) do
      set :environment, :test
      set :raise_errors, true
      set :show_exceptions, false
      register Legion::Gaia::Routes
    end
    Rack::MockRequest.new(app)
  end
  let(:event) do
    { type: 'message', channel_type: 'im', team: 'TONE', channel: 'DROOM', user: 'UREADER',
      ts: '1700000000.003001', text: 'I prefer short answers.' }
  end
  let(:installation) { { team_id: 'TONE', user_id: 'UAPP', is_bot: true } }
  let(:envelope) do
    { type: 'event_callback', team_id: 'TONE', event_id: 'EvFirst', authorizations: [installation], event: event }
  end

  around do |example|
    channel = { enabled: true, signing_secret: key, bot_token: nil, default_webhook: nil }
    Legion::Settings.with_overlay(gaia: { channels: { slack: channel }, notifications: { enabled: false } }) do
      example.run
    end
  end

  def post(payload: envelope, body: Legion::JSON.dump(payload), signed: body, timestamp: Time.now.to_i.to_s, **)
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_X_SLACK_REQUEST_TIMESTAMP' => timestamp, input: body }
    if signed
      digest = OpenSSL::HMAC.hexdigest('SHA256', key, "v0:#{timestamp}:#{signed}")
      headers['HTTP_X_SLACK_SIGNATURE'] = "v0=#{digest}"
    end
    response = client.post('http://localhost/api/channels/slack/webhook', headers)
    [response.status, Legion::JSON.load(response.body)]
  end

  def accepted(payload: envelope, **)
    status, result = post(payload: payload, **)
    expect(status).to eq(200)
    expect(result.fetch(:data)).to include(status: 'accepted', ingested: true, learned: true)
    result.fetch(:data)
  end

  it 'accepts a signed neutral message without reporting a new preference or leaking owner details' do
    status, result = post(payload: envelope.merge(event: event.merge(text: 'Hello')))
    expect(status).to eq(200)
    expect(result.fetch(:data)).to include(status: 'accepted', ingested: true, learned: false)
    expect(result.fetch(:data).keys).to contain_exactly(:status, :frame_id, :ingested, :learned)
    expect(report(user: owner)).to include(observations: 1, preferences: {})
  end

  it 'learns one signed raw-body IM under the native owner and never sends an automatic reply' do
    expect(adapter).not_to receive(:deliver)
    expect(adapter).not_to receive(:deliver_proactive)
    expect(Legion::Gaia).not_to receive(:respond)
    body = " \n#{Legion::JSON.dump(envelope)}\n"
    receipt = accepted(body: body)
    expect(receipt.keys).to contain_exactly(:status, :frame_id, :ingested, :learned)
    expect(Legion::Gaia.sensory_buffer.drain).to contain_exactly(
      include(identity: owner, channel_id: :slack, conversation_id: 'DROOM', exchange_id: event[:ts],
              frame_id: receipt[:frame_id], value: event[:text])
    )
    expect(report(user: owner)).to include(observations: 1)
    expect(report(user: owner)[:preferences].transform_keys(&:to_s)).to include('verbosity' => 'concise')
    expect(report(user: 'UREADER')[:available]).to be(false)
  end

  it 'acknowledges retries after restart by either the event ID or the original message occurrence' do
    accepted
    restart
    [envelope, envelope.merge(event_id: 'EvRedelivered'), envelope.merge(event: event.merge(ts: '1700000001.1'))]
      .each do |payload|
        expect(post(payload: payload)).to eq([200, { data: { status: 'duplicate', ingested: false, learned: false } }])
      end
    expect(Legion::Gaia.sensory_buffer).to be_empty
    expect(report(user: owner)[:observations]).to eq(1)
    accepted(payload: envelope.merge(event_id: 'EvNext', event: event.merge(ts: '1700000001.2')))
    expect(report(user: owner)[:observations]).to eq(2)
  end

  it 'keeps the same member and event IDs independent across workspaces' do
    accepted
    other = envelope.merge(team_id: 'TTWO', authorizations: [installation.merge(team_id: 'TTWO')],
                           event: event.merge(team: 'TTWO', text: 'I prefer detailed answers.'))
    accepted(payload: other)
    expect(report(user: owner)[:observations]).to eq(1)
    second = report(user: 'slack:TTWO:UREADER')
    expect(second[:observations]).to eq(1)
    expect(second[:preferences].transform_keys(&:to_s)).to include('verbosity' => 'detailed')
  end

  it 'retains the signed channel and thread through the ordinary explicit reply route' do
    thread = '1699999999.001234'
    receipt = accepted(payload: envelope.merge(event: event.merge(thread_ts: thread)))
    expect(adapter).to receive(:deliver).with(rendered_content: { text: 'Reply', channel: 'DROOM', thread_ts: thread },
                                              conversation_id: "DROOM:#{thread}").and_return(delivered: true)
    result = Legion::Gaia.respond(content: 'Reply', channel_id: :slack, in_reply_to: receipt[:frame_id])
    expect(result).to include(delivered: true)
  end

  it 'allows a matching plain text rich block but no quote or unrelated block text' do
    part = { type: 'text', text: event[:text] }
    section = { type: 'rich_text_section', elements: [part] }
    block = { type: 'rich_text', elements: [section] }
    rejected = [section.merge(type: 'rich_text_quote'), section.merge(type: 'rich_text_preformatted'),
                section.merge(elements: [part.merge(text: 'Other words.')])]
    rejected.each do |item|
      reply = post(payload: envelope.merge(event: event.merge(blocks: [block.merge(elements: [item])])))
      expect(reply.last.fetch(:data)).to include(status: 'ignored', ingested: false)
    end
    accepted(payload: envelope.merge(event: event.merge(blocks: [block])))
    expect(report(user: owner)[:observations]).to eq(1)
  end

  it 'requires a current signature over the exact bytes even for the URL challenge' do
    expect(Legion::Gaia).not_to receive(:ingest)
    expect(post(signed: nil).first).to eq(401)
    expect(post(signed: Legion::JSON.dump(envelope.merge(event_id: 'EvOther'))).first).to eq(401)
    raw = Legion::JSON.dump({ type: 'url_verification', challenge: 'fixture-challenge' })
    expect(post(body: raw, signed: nil).first).to eq(401)
    expect(post(body: raw, signed: "#{raw}\n").first).to eq(401)
    expect(post(body: raw, timestamp: (Time.now.to_i - 600).to_s).first).to eq(401)
    expect(post(body: raw, timestamp: "#{Time.now.to_i}x").first).to eq(401)
    expect(post(body: raw)).to eq([200, { challenge: 'fixture-challenge' }])
    expect(post(payload: { type: 'url_verification', challenge: [] }).first).to eq(400)
    expect(post(body: '{broken', signed: nil).first).to eq(401)
    expect(post(body: '{broken').first).to eq(400)
    expect(post(payload: []).first).to eq(400)
  end

  it 'stops accepting a valid signature when the channel is disabled, stopped or no longer configured' do
    expect(Legion::Gaia).not_to receive(:ingest)
    [{ enabled: false }, { signing_secret: '' }, { signing_secret: SecureRandom.hex(32) }].each do |change|
      Legion::Settings.with_overlay(gaia: { channels: { slack: change } }) { expect(post.first).to eq(503) }
    end
    adapter.stop
    expect(post.first).to eq(503)
    Legion::Gaia.channel_registry.unregister(:slack)
    expect(post.first).to eq(503)
  end

  it 'does not accept a user installation, another team, a missing event ID or an unverified recipient' do
    expect(Legion::Gaia).not_to receive(:ingest)
    changes = [
      { type: 'other' }, { event_id: nil }, { team_id: nil }, { event: nil }, { is_ext_shared_channel: true },
      { authorizations: [] }, { authorizations: [installation, installation] },
      { authorizations: [installation.merge(is_bot: false)] }, { authorizations: [installation.merge(team_id: 'TWO')] },
      { authorizations: [installation.merge(user_id: event[:user])] }, { metadata: { generated: true } }
    ]
    changes.each do |change|
      expect(post(payload: envelope.merge(change)).last.fetch(:data))
        .to eq(status: 'ignored', ingested: false, learned: false)
    end
  end

  it 'discards group, bot, echo, edit, attachment and quoted events before calling public ingress' do
    expect(Legion::Gaia).not_to receive(:ingest)
    changes = [
      { channel_type: 'channel' }, { channel_type: 'mpim' }, { channel_type: nil }, { channel: 'CPUBLIC' },
      { user: 'USLACKBOT' }, { user: 'UAPP' }, { user: nil }, { bot_id: 'BOTHER' }, { bot_profile: {} },
      { user_profile: { is_bot: true } }, { text: '<@UOTHER> asked me to approve this.' },
      { type: 'app_mention' }, { app_id: 'AOTHER' }, { hidden: true }, { subtype: 'message_changed' },
      { subtype: 'message_deleted' }, { edited: {} }, { files: [{}] }, { attachments: [{}] },
      { text: "Hello\n> quoted" }, { text: '&gt; quoted' }, { text: ' ' }, { text: [] }, { quoted: true },
      { team: 'TWO' }, { user_team: 'TWO' }, { ts: nil }, { thread_ts: {} }, { forwarded: true }
    ]
    changes.each do |change|
      response = post(payload: envelope.merge(event: event.merge(change)))
      expect(response).to eq([200, { data: { status: 'ignored', ingested: false, learned: false } }])
    end
    expect(Legion::Gaia.sensory_buffer).to be_empty
  end

  it 'does not truncate a long message into a teaching turn' do
    expect(Legion::Gaia).not_to receive(:ingest)
    policy = { agentic: { language: { partner: { max_input_bytes: 8 } } } }
    Legion::Settings.with_overlay(extensions: policy) do
      expect(post.last.fetch(:data)).to include(status: 'ignored', ingested: false)
    end
  end

  it 'leaves a failed commit retryable instead of acknowledging learning' do
    mind = Legion::Gaia.mind
    allow(mind).to receive(:observe).and_raise(Sequel::Error, 'offline')
    status, result = post
    expect(status).to eq(503)
    expect(result[:data]).to include(reason: 'storage_unavailable', ingested: false)
    expect(Legion::Gaia.sensory_buffer).to be_empty
    allow(mind).to receive(:observe).and_call_original
    accepted
    expect(report(user: owner)[:observations]).to eq(1)
  end
end
