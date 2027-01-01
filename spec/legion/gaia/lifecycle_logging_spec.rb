# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'lifecycle logging' do
  include_context 'a verified GAIA partnership'

  it 'records a grant and its removal after publication and keeps the calling context' do
    events = []
    active = described_class.mind
    allow(active.log).to receive(:info) do |message = nil, **, &event|
      text = message || event.call
      next unless text.match?(/action=(approve|revoke)_reference /)

      expect(db.in_transaction?).to be(false)
      expect(Legion::Logging::Helper.current_log_method).to eq('reference_review')
      events << text
    end
    text = 'An approved source.'
    active.with_log_context(:reference_review) do
      grant = active.approve_reference(identity: person, approved: true, content: text,
                                       sha256: Digest::SHA256.hexdigest(text))
      id = grant.fetch(:document_id)
      expect(active.revoke_reference!(identity: person, document_id: id)).to include(revoked: true)
      expect(active.revoke_reference!(identity: person, document_id: id)).to include(revoked: false)
      expect(events).to eq(["[gaia] action=approve_reference approved=true document_id=#{id}",
                            "[gaia] action=revoke_reference revoked=true document_id=#{id}"])
    end
  end

  it 'reports a refused barrier as a warning without reporting completed erasure' do
    protocol = Legion::Gaia::DeathProtocol
    allow(Legion::Apollo::Local).to receive(:write_entry).and_call_original
    allow(Legion::Apollo::Local).to receive(:write_entry).with(hash_including(tags: include('gaia_lifecycle')))
                                                         .and_return(success: false)
    warning = /terminated=false durable=false duration_ms=\d+ reason=barrier_not_persisted/
    expect(protocol.log).to receive(:warn).with(warning)
    expect(protocol.log).not_to receive(:info)
    expect(protocol.terminate_bond!(identity: person, confirm: true))
      .to include(terminated: false, reason: :barrier_not_persisted)
  end
end
