# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'current task priorities' do
  include_context 'a verified GAIA partnership'

  let(:question) { 'Could you review this patch for missing tests?' }
  let(:human) { "The release contained a bug. #{question}" }

  before do
    submit(text: 'For code reviews, I chose benchmarks over regression tests.', id: 'choice')
    submit(text: 'For code reviews, the benchmarks helped us.', id: 'feedback')
    submit(text: 'For debugging, I prefer reproduction steps.', id: 'debug')
    submit(text: 'For releases, I prefer rollback.', id: 'release')
  end

  def ask(text:, id:, **)
    input = { conversation_id: "thread-#{id}", exchange_id: id }
    result = described_class.observe_turn(identity: person, content: text, **input)
    expect(result).to include(observed: true)
    directions = directives(id: id, thread: input[:conversation_id])
    [result[:task], directions.select { |line| line.start_with?('Prioritize ') }]
  end

  def provide_review(quote: question, approved: true, domain: 'code_review', **)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      data = if input[:candidates]
               votes = input[:candidates].map { |item| { ref: item.fetch(:ref), supported: approved } }
               { checks: votes }
             else
               signal = { kind: 'question', domain: domain, scope: 'turn', focus: 'tests', alternative: '',
                          evidence: quote }
               { domain: 'code_review', topic: '', cues: [], relevant_ids: [], preferences: [],
                 signals: quote ? [signal] : [], concepts: [],
                 direction: { check: '', countercheck: '', evidence: '', ref: '' } }
             end
      narration(text: Legion::JSON.dump(data))
    end
  end

  it 'retains the applicable first check across a restart and a change of punctuation' do
    restart
    a = ask(text: 'Please review this patch. It fixes a bug in the parser.', id: 'sentence')
    b = ask(text: 'Please review this patch: It fixes a bug in the parser.', id: 'heading')
    expect(a).to eq(b)
    expect(a).to match(['code_review', [a_string_including('Prioritize performance')]])
    expect(ask(text: 'The PR changed the release. Debug this bug.', id: 'reverse')).to match(
      ['debugging', [a_string_including('Prioritize reproduction steps')]]
    )
  end

  it 'keeps a status update from invoking a workflow and preserves the next actual request' do
    expect(ask(text: 'The PR is closed.', id: 'status')).to eq(['general', []])
    expect(ask(text: 'Despues de cerrar el PR fui al parque.', id: 'park')).to eq(['general', []])
    expect(ask(text: 'Review my PR.',
               id: 'request')).to match(['code_review', [a_string_including('Prioritize performance')]])
  end

  it 'uses a supported current question without changing the earlier work preference' do
    provide_review
    expect(ask(text: human, id: 'check')).to match(['code_review', [a_string_including('Prioritize tests')]])
    expect(described_class.decide(identity: person,
                                  task: 'code_review')).to include(
                                    focus: 'performance', reason: :observed_choices
                                  )
    expect(ask(text: 'Can we ship? Review this patch.', id: 'conflict')).to eq(['general', []])
  end

  it 'withholds misleading advice after a denied review or an incomplete binding' do
    [{ approved: false }, { quote: 'review this patch' }, { quote: nil },
     { domain: 'general' }].each_with_index do |options, index|
      provide_review(**options)
      expect(ask(text: human, id: "uncertain-#{index}")).to eq(['general', []])
    end
  end
end
