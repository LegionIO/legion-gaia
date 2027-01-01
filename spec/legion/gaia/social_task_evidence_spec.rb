# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Task-scoped social evidence' do
  include_context 'a verified GAIA partnership'

  def choose(project:, focus:, id:, **)
    Legion::Gaia.observe_turn(identity: person, conversation_id: 'thread', exchange_id: id,
                              content: "The #{focus} check helped.", project: project, channel_id: :api)
  end

  def summary(context:, id:, who: person, **)
    signal = { identity: who, principal_id: who, source_type: :human_direct, conversation_id: 'thread',
               exchange_id: id, context_key: context }
    handler = Legion::Gaia.registry.phase_handlers_for(identity: who).fetch(:social_cognition)
    handler.call(state: {}, signals: [signal], prior_results: {},
                 **signal.slice(:identity, :conversation_id, :exchange_id))
  end

  it 'carries human choices to different actual decisions without borrowing another project or owner' do
    contexts = {}
    { 'first' => 'rollback', 'second' => 'upgrade' }.each do |project, focus|
      2.times do |index|
        result = choose(project: project, focus: focus, id: "#{project}-#{index}")
        expect(result).to include(observed: true)
        contexts[project] = result.fetch(:context_key)
      end
      replay = choose(project: project, focus: focus, id: "#{project}-1")
      expect(replay).to include(observed: false, reason: :duplicate)
      social = summary(context: contexts.fetch(project), id: "#{project}-1")
      expect(social[:task_evidence]).to include(contact_count: 2, choice_count: 2, accepted: 2, check_count: 0)
      expect(social[:reputation_updates]).to be_empty
    end

    expect(summary(context: contexts['first'], id: 'second-1')).not_to have_key(:task_evidence)
    expect(summary(context: contexts['first'], id: 'first-1', who: 'other')).not_to have_key(:task_evidence)
    restart
    expect(Legion::Gaia.decide(identity: person, task: task, project: 'first')).to include(focus: 'rollback')
    expect(Legion::Gaia.decide(identity: person, task: task, project: 'second')).to include(focus: 'upgrade')
    expect(Legion::Gaia.decide(identity: 'other', task: task, project: 'first')[:focus]).to be_nil
  end

  it 'keeps a replayed or foreign technical result out of human choice counts' do
    observed = choose(project: 'first', focus: 'rollback', id: 'one')
    proof = { identity: person, task: task, focus: 'rollback', method: 'contract_diff', success: true,
              project: 'first', evidence_id: 'trial', source: 'verified', verified: true }
    expect(Legion::Gaia.record_method_outcome(**proof)).to include(recorded: true)
    expect(Legion::Gaia.record_method_outcome(**proof)).to include(recorded: false, reason: :duplicate)
    expect(Legion::Gaia.record_method_outcome(**proof, project: 'other', evidence_id: 'different'))
      .to include(recorded: true)
    social = summary(context: observed.fetch(:context_key), id: 'one')
    expect(social[:task_evidence]).to include(contact_count: 1, choice_count: 1, check_count: 1, passed: 1)
    expect(social[:reputation_updates]).to be_empty
  end
end
