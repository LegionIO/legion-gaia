# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/channels/teams/webhook_handler'
require 'legion/gaia/routes'

RSpec.describe 'GAIA private JSON parse logging' do
  def expect_queued_parse_error(queued:, marker:, operation:, backtrace_method:, message:)
    expect(queued.size).to eq(1)
    call = queued.fetch(0)
    expect(call[:method_name]).to eq(:handle_exception)
    expect(call[:keywords]).to include(level: :warn, operation: operation)
    error = call[:arguments].fetch(0)
    expect(error).to be_a(Legion::JSON::ParseError)
    expect(error.message).to eq(message)
    expect(error.backtrace).to include(a_string_including(backtrace_method))
    expect(error.data).to be_nil
    expect(error.cause).to be_nil
    expect(call.inspect).not_to include(marker)
    expect_private_event(error:, marker:)
  end

  def expect_private_event(error:, marker:)
    expect(error.backtrace.join).not_to include(marker)
    event = Legion::Logging::EventBuilder.build_exception(exception: error, level: :warn)
    expect(Legion::JSON.dump(event)).not_to include(marker)
  end

  it 'keeps malformed private route bytes out of the queued logging arguments' do
    marker = 'PrivateMalformedRouteCanary'
    queued = []
    allow(Legion::Logging).to receive(:async_producer?).and_return(true)
    allow(Legion::Logging).to receive(:defer_log_call) { |**call| queued << call }
    request = double('request', body: StringIO.new("{\"content\":\"#{marker}\""))

    expect(Legion::Gaia::Routes.json_object(request: request)).to be_nil
    expect_queued_parse_error(queued: queued, marker: marker, operation: 'gaia.route_input',
                              backtrace_method: 'json_object', message: 'Invalid route JSON')
  end

  it 'keeps malformed private Teams activity bytes out of the queued logging arguments' do
    marker = 'PrivateMalformedTeamsCanary'
    queued = []
    allow(Legion::Logging).to receive(:async_producer?).and_return(true)
    allow(Legion::Logging).to receive(:defer_log_call) { |**call| queued << call }
    handler = Legion::Gaia::Channels::Teams::WebhookHandler.new(adapter: nil)
    malformed = "{\"text\":\"#{marker}\""

    expect(handler.handle(request_body: malformed, auth_header: nil)).to include(status: 400, type: :invalid_payload)
    expect_queued_parse_error(
      queued: queued, marker: marker,
      operation: 'gaia.channels.teams.webhook_handler.parse_activity',
      backtrace_method: 'parse_activity', message: 'Invalid Teams activity'
    )
  end
end
