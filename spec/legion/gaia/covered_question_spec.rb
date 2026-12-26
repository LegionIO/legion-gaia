# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::StandingProfile do
  subject(:profile) { described_class.new }

  let(:cue) { { kind: 'question', domain: 'general', scope: 'turn', focus: 'compatibility' } }
  let(:turn) { { signals: [cue], relevant_ids: ['rule'] } }
  let(:decision) { { focus: cue[:focus], task: cue[:domain], reason: :current_request } }
  let(:need) { { kind: 'need', source: 'explicit', id: 'rule', evidence_ids: ['origin'] } }
  let(:items) { [{ kind: 'fact', fact_id: 'rule', source_ids: ['origin'] }] }

  def covered?(proposal: decision, request: turn, context: items, check: nil, facts: [need])
    profile.covered_question?(decision: proposal, turn: request, items: context, suggestion: check, recall: facts)
  end

  it 'omits an unearned procedure when a reviewed check or an applied reference covers the question' do
    expect(covered?).to be(true)
    expect(covered?(context: [], check: { field: 'turn_direction' })).to be(true)
    expect(covered?(context: [])).to be(false)
    expect(covered?(context: [{ kind: 'fact', fact_id: 'other' }])).to be(false)
    expect(covered?(context: [{ kind: 'onboarding' }])).to be(false)
  end

  it 'preserves a useful procedure for an inferred or incomplete reference' do
    expect(covered?(facts: [need.merge(source: 'inferred', confidence: 0.71)])).to be(false)
    expect(covered?(facts: [need.merge(kind: 'interest')])).to be(false)
    expect(covered?(facts: [need.merge(kind: 'preference')])).to be(false)
    expect(covered?(facts: [need.merge(kind: 'opportunity')])).to be(false)
    expect(covered?(facts: [need.merge(evidence_ids: ['other'])])).to be(false)
    expect(covered?(facts: [])).to be(false)
    expect(covered?(request: turn.merge(relevant_ids: []))).to be(false)
  end

  it 'keeps a current preference and a confirmed priority about the same subject' do
    preference = cue.merge(kind: 'preference')
    expect(covered?(request: turn.merge(signals: [preference]))).to be(false)
    expect(covered?(request: turn.merge(signals: [cue, preference]))).to be(false)
    expect(covered?(request: turn.merge(signals: [cue, cue.merge(kind: 'accepted')]))).to be(false)
    expect(covered?(proposal: decision.merge(goal: { explicit: true }))).to be(false)
    expect(covered?(proposal: decision.merge(reason: :explicit_priority))).to be(false)
    expect(covered?(proposal: decision.merge(reason: :observed_choices))).to be(false)
  end

  it 'retains an earned method, a different task and a focus with no matching question' do
    expect(covered?(proposal: decision.merge(method: 'fixture_replay'))).to be(false)
    expect(covered?(proposal: decision.merge(method: 'contract_diff'))).to be(false)
    expect(covered?(proposal: decision.merge(method_evidence_ids: ['attempt']))).to be(false)
    expect(covered?(proposal: decision.merge(task: 'release_review'))).to be(false)
    expect(covered?(proposal: decision.merge(focus: 'upgrade'))).to be(false)
    expect(covered?(request: turn.merge(signals: []))).to be(false)
  end
end
