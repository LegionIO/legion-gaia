# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'In-band delivery of prepared relationship work' do
  include_context 'a verified GAIA partnership'

  def delivery_counts(identity:, **)
    Legion::Gaia::ResponseAttribution.status_for(identity: identity).slice(:pending, :completed, :uncertain)
  end

  def assert_no_outreach(**)
    expect(Legion::Gaia.output_router.notification_gate.pending_count).to eq(0)
    expect(Legion::Gaia.proactive_dispatcher.pending_buffer).to be_empty
    expect(Legion::Gaia.proactive_dispatcher.dispatches_today).to eq(0)
  end

  it 'keeps a single prepared check for its owner and project through idle passes and a destination change' do
    expect(Legion::Gaia::Proactive).not_to receive(:send_notification)
    expect(Legion::Gaia.channel_registry).not_to receive(:deliver)
    2.times do |index|
      submit(text: 'We keep breaking rollback on releases.', project: 'blue', id: "source-#{index}")
    end
    gate = Legion::Gaia.output_router.notification_gate
    gate.update_presence(availability: 'DoNotDisturb')
    3.times do
      IndividualityDemo.idle_tick
      assert_no_outreach
    end
    before = report(project: 'blue')
    expect(before[:preparations]).to contain_exactly(hash_including(focus: 'rollback', status: 'prepared'))
    check = before[:preparations].first.fetch(:question)
    expect(before[:observations]).to eq(2)

    Legion::Gaia::BondRegistry.register(identity: 'reader-2', role: :partner, priority: :primary,
                                        preferred_channel: :cli, channel_identity: 'second-destination',
                                        strength: 1.0)
    gate.update_presence(availability: 'Available')
    3.times do
      IndividualityDemo.idle_tick
      assert_no_outreach
    end
    expect(report(project: 'blue')[:preparations]).to eq(before[:preparations])

    restart
    expect(Legion::Gaia.channel_registry).not_to receive(:deliver)
    submit(text: 'Can we ship?', id: 'other-owner', user: 'reader-2', project: 'blue')
    expect(directives(id: 'other-owner', user: 'reader-2').join).not_to include(check)
    submit(text: 'Can we ship?', id: 'other-project', project: 'red')
    expect(directives(id: 'other-project').join).not_to include(check)
    submit(text: 'Can we ship?', id: 'matching', project: 'blue')
    expect(directives(id: 'matching').count { |text| text.include?(check) }).to eq(1)
    expect(delivery_counts(identity: person)).to eq(pending: 0, completed: 0, uncertain: 0)
    expect(delivery_counts(identity: 'reader-2')).to eq(pending: 0, completed: 0, uncertain: 0)
    assert_no_outreach
  end

  it 'keeps a preparation hidden under a live pause or withdrawal' do
    submit(text: 'For releases, always check rollback first.', project: 'active', id: 'rule')
    IndividualityDemo.idle_tick
    question = report(project: 'active')[:preparations].first.fetch(:question)
    submit(text: 'Can we ship?', project: 'active', id: 'current')
    expect(directives(id: 'current').join).to include(question)
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(directives(id: 'current').join).not_to include(question)
    end
    Legion::Gaia::BondRegistry.record_bond_state!(identity: person, state: :revoked)
    expect(directives(id: 'current').join).not_to include(question)
    assert_no_outreach
  end
end
