# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/executive/runners/goals'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/self/reflection'

RSpec.describe Legion::Gaia, 'verified private release checks' do
  include_context 'a verified GAIA partnership'

  let(:project) { 'reader-update' }
  let(:clock) { { now: Time.now.utc } }
  let(:timing) { Legion::Settings[:extensions][:tick] }
  let(:runner) { Legion::Extensions::Agentic::Executive::Runners::Goals }
  let(:verifier) { Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:reference) { approval('release_review.md', purpose: :reference) }
  let(:checks) { approval('release_check.json') }
  let(:narrations) { [] }

  before do
    clock
    allow(Time).to receive(:now) { clock[:now] }
    allow(Legion::LLM).to receive(:chat) do |caller:, message: nil, messages: nil, **|
      expect(caller[:extension]).to eq('lex-agentic-language')
      expect(db.in_transaction?).to be(false)
      narrations << narrator_prompt(message:, messages:)
      narration(text: "Review #{narrations.size} needs a measured compatibility check.")
    end
  end

  def approval(file, purpose: :release_check, **)
    path = File.realpath(File.expand_path("../../fixtures/#{file}", __dir__))
    described_class.source_approval(identity: person, project: project, path: path, approved: true,
                                    purpose: purpose, **).tap { |row| expect(row).to include(approved: true) }
  end

  def with_approval(*rows, &)
    Legion::Settings.with_overlay(extensions: { knowledge: { approved_sources: rows } }, &)
  end

  def choice
    described_class.decide(identity: person, project: project, task: task)
  end

  def release_context
    key = store.digest(parts: ['project', project])
    store.read(identity: person).fetch(:contexts).find { |row| row[:key] == key }
  end

  # Advance the real idle clock. The narration is the only model boundary.
  def next_job
    submit(text: 'For releases, always check rollback first.', project: project)
    clock[:now] += timing[:active_timeout]
    expect(described_class.heartbeat).to include(identity: person, mode: :sentinel)
    clock[:now] += timing[:sentinel_to_dream_threshold]
    allow(Legion::LLM).to receive(:started?).and_return(true)
    job = nil
    tick = described_class.heartbeat { |**args| job = args }
    expect(tick.dig(:results, :dream_narration)).to include(source: :llm, success: true)
    expect(job.keys).to contain_exactly(:tick, :started_at, :prepare_only, :operation_id)
    job
  ensure
    allow(Legion::LLM).to receive(:started?).and_return(false)
  end

  it 'changes the next method from scoped observations, commits once and keeps raw artifacts out of the job' do
    with_approval(reference, checks) do
      job = next_job
      expect(choice[:scores]).to be_empty
      expect(release_context).to have_key(:pending_release_check)
      expect(verifier).to receive(:measure).once.and_wrap_original do |perform, **inputs|
        expect(db.in_transaction?).to be(false)
        reader = Thread.new { report(project: project) }
        expect(reader.join(4)&.value).to include(observations: 1)
        perform.call(**inputs)
      end
      receipt = runner.advance(**job, task_id: 347, success: false, method: 'contract_diff', owner: 'other')
      expect(receipt).to eq(success: true, status: :checked, check: { status: :checked })
      expect(choice).to include(method: 'fixture_replay', focus: 'rollback')
      expect(choice[:scores]['fixture_replay']).to include(attempts: 2, successes: 2)
      expect(choice[:scores]['contract_diff']).to include(attempts: 2, successes: 0)
      ids = choice[:method_evidence_ids]
      expect(ids.uniq.size).to eq(4)
      expect(release_context).not_to have_key(:pending_release_check)
      expect(runner.advance(**job)).not_to include(status: :checked)
      expect(report(project: project)[:observations]).to eq(1)
      expect(release_context[:outcomes]).to be_empty
      public_values = Legion::JSON.dump([job, receipt, narrations, release_context])
      markers = [reference[:document_id], checks[:document_id], checks[:path],
                 'Dandelion', 'release_private_queue', 'release_private_jobs']
      markers.each do |term|
        expect(public_values).not_to include(term)
      end
      expect(described_class.decide(identity: person, project: 'another', task: task)[:scores]).to be_empty
      expect(described_class.decide(identity: 'other', project: project, task: task)).to include(status: :abstained)
      restart
      expect(choice).to include(method: 'fixture_replay', method_evidence_ids: ids)
      expect(runner.advance(**job)).to eq(success: false, status: :stale)
    end
    with_approval(reference) do
      expect(choice[:scores]).to be_empty
      expect(report(project: project)[:preparations]).to be_empty
    end
    with_approval(checks) { expect(choice[:scores]).to be_empty }
  end

  it 'follows the contract when the fixture is stale, with the same human input and narration' do
    with_approval(reference, approval('release_stale_fixture.json')) do
      expect(runner.advance(**next_job)).to include(status: :checked)
      restart
      expect(choice).to include(method: 'contract_diff', focus: 'rollback')
      expect(choice[:scores]['fixture_replay']).to include(attempts: 2, successes: 0)
      expect(choice[:scores]['contract_diff']).to include(attempts: 2, successes: 2)
      expect(report(project: project)[:observations]).to eq(1)
    end
  end

  it 'withholds work without two current approvals even if the task supplies an owner and verdict' do
    with_approval(reference) do
      expect(verifier).not_to receive(:measure)
      receipt = runner.advance(**next_job, success: true, verified: true, claim: checks, owner: person)
      expect(receipt).not_to include(status: :checked)
      expect(choice[:scores]).to be_empty
      expect(release_context).not_to have_key(:pending_release_check)
    end
  end

  it 'abstains when multiple data sources claim the same release direction' do
    with_approval(reference, checks, approval('release_stale_fixture.json')) do
      expect(runner.advance(**next_job)).not_to include(status: :checked)
      expect(choice[:scores]).to be_empty
    end
  end

  it 'rejects a source removed between journal acknowledgment and execution' do
    job = with_approval(reference, checks) { next_job }
    expect(release_context).to have_key(:pending_release_check)
    with_approval(reference) do
      expect(verifier).not_to receive(:measure)
      expect(runner.advance(**job)).to include(success: false, status: :stale)
    end
    with_approval(reference, checks) { expect(choice[:scores]).to be_empty }
  end

  it 'discards a completed comparison when its authority expires before commit' do
    expiry = clock[:now] + timing[:active_timeout] + timing[:sentinel_to_dream_threshold] + 10
    with_approval(reference, approval('release_check.json', expires_at: expiry.iso8601)) do
      job = next_job
      expect(verifier).to receive(:measure).and_wrap_original do |perform, **inputs|
        perform.call(**inputs).tap { clock[:now] = expiry + 1 }
      end
      expect(runner.advance(**job)).to include(success: false, status: :stale)
      expect(release_context).not_to have_key(:release_measurements)
      expect(release_context).not_to have_key(:pending_release_check)
      expect(choice[:scores]).to be_empty
    end
  end

  it 'withdraws a queued comparison immediately when a human stops the selected work' do
    with_approval(reference, checks) do
      job = next_job
      expect(release_context).to have_key(:pending_release_check)
      submit(text: 'Stop checking rollback for releases.', project: project)
      expect(release_context).not_to have_key(:pending_release_check)
      expect(verifier).not_to receive(:measure)
      expect(runner.advance(**job)).to include(success: false, status: :stale)
      expect(choice[:scores]).to be_empty
    end
  end

  it 'keeps malformed private source bytes out of the actual queued logging arguments' do
    active = described_class.mind
    marker = 'PrivateMalformedReleaseCanary'
    queued = []
    allow(Legion::Logging).to receive(:async_producer?).and_return(true)
    allow(Legion::Logging).to receive(:defer_log_call) { |**call| queued << call }
    expect(active.send(:checked_document, text: "{\"private\":#{marker}}", focus: 'rollback')).to be_nil
    expect(queued.size).to eq(1)
    call = queued.first
    expect(call[:method_name]).to eq(:handle_exception)
    expect(call[:keywords]).to include(level: :warn, operation: 'gaia.release_check.read')
    error = call[:arguments].fetch(0)
    expect(error).to be_a(Legion::JSON::ParseError)
    expect(error.message).to eq('Invalid release check document')
    expect(error.backtrace).to include(a_string_including('checked_document'))
    expect(error.data).to be_nil
    expect(error.cause).to be_nil
    expect([error.inspect, call[:keywords].inspect, *error.backtrace].join).not_to include(marker)
    event = Legion::Logging::EventBuilder.build_exception(exception: error, level: :warn)
    expect(Legion::JSON.dump(event)).not_to include(marker)
  end

  it 'reads only the exact version-two release grammar and projects no occurrence or observation reference' do
    path = File.expand_path('../../fixtures/release_check_v2.json', __dir__)
    document = Legion::JSON.load(File.read(path))
    active = described_class.mind
    decoded = active.send(:checked_document, text: Legion::JSON.dump(document), focus: 'rollback')
    expected = {
      required: %w[id owner], fixture_fields: ['id'], contract_fields: %w[id region], stages: %w[fixture contract]
    }
    expect(decoded).to include(version: 2, document: document, prediction_inputs: [expected])
    expect(Legion::JSON.dump(decoded.fetch(:prediction_inputs))).not_to include('occurrence-1', 'observation-1')

    [document.merge(v: 1), document.merge(v: 3),
     document.merge(trials: [document[:trials].first] * 2)].each do |invalid|
      expect(active.send(:checked_document, text: Legion::JSON.dump(invalid), focus: 'rollback')).to be_nil
    end
  end
end
