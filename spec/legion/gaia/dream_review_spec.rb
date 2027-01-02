# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tempfile'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/language/runners/dream'
require 'legion/extensions/agentic/self/reflection'

RSpec.describe Legion::Gaia, 'approved local dream checks' do
  include_context 'a verified GAIA partnership'

  let(:project) { 'orchard' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:prompts) { [] }
  let(:during_narration) { [] }
  let(:reference) { approval(file: 'release_review.md') }
  let(:check) { approval(file: 'release_check.json', purpose: :release_check) }
  let(:jobs) { [] }

  before do
    allow(Legion::LLM).to receive(:chat) do |caller:, message: nil, messages: nil, **|
      expect(caller).to include(extension: 'lex-agentic-language')
      expect(db.in_transaction?).to be(false)
      prompt = narrator_prompt(message:, messages:)
      prompts << Legion::JSON.load(prompt)
      during_narration.shift&.call
      narration(text: "I wonder whether upgrade should come first on attempt #{prompts.length}.")
    end
  end

  def approval(file:, identity: person, project: self.project, purpose: :reference, **)
    path = File.realpath(File.expand_path("../../fixtures/#{file}", __dir__))
    described_class.source_approval(identity: identity, project: project, path: path, purpose: purpose,
                                    approved: true, **).tap { |row| expect(row).to include(approved: true) }
  end

  def with_sources(*rows, &)
    Legion::Settings.with_overlay(extensions: { knowledge: { approved_sources: rows } }, &)
  end

  def with_revised_check(trials:, **)
    path = File.expand_path('../../fixtures/release_stale_fixture.json', __dir__)
    document = Legion::JSON.load(File.read(path))
    document.fetch(:trials).first(trials).each { |trial| trial.fetch(:required) << 'new_field' }
    root = File.expand_path('../../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    Tempfile.create(['release-trials', '.json'], root) do |file|
      file.write(Legion::JSON.dump(document))
      file.flush
      grant = described_class.source_approval(identity: person, project: project, approved: true,
                                              path: File.realpath(file.path), purpose: :release_check)
      expect(grant).to include(approved: true)
      yield grant
    end
  end

  def teach
    submit(text: 'For releases, always check rollback first.', project: project)
    report(project: project).fetch(:selected_goal)
  end

  def context_state
    key = store.digest(parts: ['project', project])
    store.read(identity: person).fetch(:contexts).find { |row| row[:key] == key }
  end

  # The second goal contributes checks alongside the real release agenda.
  # Leave approval, packing, journaling and Executive admission on their normal paths.
  def active_pursuit(criteria:, steps: [], **)
    need = { id: 'sample', topic: 'Records', source: 'explicit', kind: 'need', value: 'Review the dates.' }
    pursuit = { need_id: need[:id], status: 'active', stage: 'work', objective: 'Compare dates.',
                criteria: criteria, steps: steps }
    allow(described_class.mind).to receive(:dream_profile).and_wrap_original do |read, **args|
      profile = read.call(**args)
      next unless profile

      partner = profile.partnership
      combined = partner.report.merge(concepts: [need], pursuits: [pursuit], selected_pursuit: pursuit)
      allow(partner).to receive(:report).and_return(combined)
      profile
    end
  end

  def review
    host = described_class.registry.tick_host_for(identity: person)
    host.set_mode(mode: :dormant_active)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    described_class.heartbeat { |**job| jobs << job }
  ensure
    allow(Legion::LLM).to receive(:started?).and_return(false)
  end

  def fail_review_save
    live = described_class.instance_variable_get(:@mind_store)
    allow(live).to receive(:persist_state!).and_wrap_original do |operation, **args|
      operation.call(**args)
      next unless args[:state][:contexts].any? { |context| context[:dream_reviews]&.any? }

      raise IOError, 'synthetic failure after the SQLite write'
    end
  end

  def run_reserved_review
    host = described_class.registry.tick_host_for(identity: person)
    host.set_mode(mode: :dormant_active)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    submitted = []
    described_class.heartbeat(schedule_dream: true) { |**job| submitted << job }
    expect(submitted).to contain_exactly(include(kind: :dream))
    Legion::Extensions::Agentic::Language::Runners::Dream.review(operation_id: submitted.first.fetch(:operation_id))
  ensure
    allow(Legion::LLM).to receive(:started?).and_return(false)
  end

  def expect_no_credit
    expect(context_state[:dream_reviews]).to be_nil
    expect(context_state[:pending_release_check]).to be_nil
    expect(report(project: project).dig(:activity, :dream)).to include(reviews: 0, reason: :backoff)
    clock = described_class.registry.tick_host_for(identity: person).idle_clock
    expect(clock).to include(last_dream_completed_at: nil, last_dream_deferred_at: an_instance_of(Integer))
  end

  it 'retains one accepted Dream inquiry locally without manufacturing a human observation' do
    teach
    question = 'What evidence would confirm the rollback order?'
    inquiry = {
      question: question,
      objective: 'Compare the available rollback ordering evidence.',
      countercheck: 'Look for a contradictory sequence in the accepted review.'
    }
    curiosity = instance_double('Curiosity runner')
    allow(described_class.registry).to receive(:curiosity_for).and_return(curiosity)
    allow(curiosity).to receive(:generate_wonder)
      .with(question: question, gap_type: :unknown, source_trace_ids: []).and_return(
        wonder_id: '6b043c86-ad2a-4124-9776-d7025537ab18', question: question, domain: 'release_review',
        source_trace_ids: [], salience: 0.8, information_gain: 0.9, attempts: 0, resolved: false
      )
    allow(described_class.mind).to receive(:commit_review).and_wrap_original do |commit, entry:, **options|
      commit.call(entry: entry.merge(inquiry: inquiry), **options)
    end

    observations = report(project: project)[:observations]
    expect(review.dig(:results, :dream_narration, :success)).to be(true)
    row = context_state.fetch(:retained_questions).find { |item| item[:question] == question }
    expect(row).to include(question: question, score: 0.84,
                           source: include(kind: 'wonder', domain: 'release_review', source_trace_ids: []))
    expect(report(project: project)[:observations]).to eq(observations)
  end

  it 'retains one bounded accepted narrative question when no inquiry triple is present' do
    teach
    question = 'What evidence would confirm the rollback order?'
    curiosity = instance_double('Curiosity runner')
    allow(described_class.registry).to receive(:curiosity_for).and_return(curiosity)
    allow(curiosity).to receive(:generate_wonder)
      .with(question: question, gap_type: :unknown, source_trace_ids: []).and_return(
        wonder_id: '418fc925-8637-45ce-a259-aa96557f5120', question: question, domain: 'release_review',
        source_trace_ids: [], salience: 0.7, information_gain: 0.8, attempts: 0, resolved: false
      )
    allow(described_class.mind).to receive(:commit_review).and_wrap_original do |commit, entry:, **options|
      commit.call(entry: entry.except(:inquiry).merge(narrative: "#{question} The review remains tentative."),
                  **options)
    end

    expect(review.dig(:results, :dream_narration, :success)).to be(true)
    row = context_state.fetch(:retained_questions).find { |item| item[:question] == question }
    expect(row).to include(question: question, score: 0.74,
                           source: include(kind: 'wonder', domain: 'release_review', source_trace_ids: []))
  end

  it 'accepts an opaque retained-question binding in private review history' do
    entry = {
      at: 1, disposition: 'reviewed', fingerprints: { questions: 'a' * 64 }, revision: 'b' * 64,
      scope: 'c' * 64, source: 'llm',
      retained_question: { id: '6b043c86-ad2a-4124-9776-d7025537ab18', revision: 'd' * 64 }
    }

    expect(Legion::Gaia::Mind::DreamReview.valid_history?(context: { dream_reviews: [entry] })).to be(true)
    expect(Legion::JSON.dump(entry)).not_to include('question text', 'source_trace_ids')
  end

  it 'carries only the opaque retained-question binding into an accepted review receipt' do
    source = { kind: 'wonder', wonder_id: '6b043c86-ad2a-4124-9776-d7025537ab18', domain: 'release_review',
               source_trace_ids: ['trace-17'] }
    dream = { scope: 'a' * 64, revision: 'b' * 64,
              retained_question: { source: source, id: source[:wonder_id], revision: 'c' * 64 } }
    entry = { fingerprints: { questions: 'd' * 64 }, source: 'llm' }
    receipt = described_class.mind.send(:dream_receipt, dream: dream, entry: entry, proposal: nil,
                                                        profile: double('profile'))

    expect(receipt[:retained_question]).to eq(id: source[:wonder_id], revision: 'c' * 64)
    expect(Legion::JSON.dump(receipt)).not_to include('trace-17', 'question text')
  end

  it 'distinguishes a repeated narration in the tracked callback while preserving the direct receipt' do
    teach
    repeated = narration(text: 'I should compare both rollback plans.')
    allow(Legion::LLM).to receive(:chat).and_return(repeated)
    expect(run_reserved_review).to include(status: :reviewed)
    decisions = []
    allow(described_class).to receive(:finish_dream).and_wrap_original do |operation, **args|
      operation.call(**args).tap { |result| decisions << result }
    end
    expect(run_reserved_review).to eq(success: false, status: :deferred)
    expect(decisions).to contain_exactly({ success: false, status: :skipped, reason: :repeated_dream })
    expect(context_state[:dream_reviews].size).to eq(1)
    expect(report(project: project).dig(:activity, :dream)).to include(reason: :backoff)
  end

  %i[review run_reserved_review].each do |dispatch|
    it "rolls back the check, completion and journal together after a failed #{dispatch} write" do
      with_sources(reference, check) do
        teach
        fail_review_save
        expect(public_send(dispatch)).to include(success: false, status: :failed)
        expect_no_credit
        expect(jobs).to be_empty
        restart
        expect_no_credit
        expect(IndividualityDemo.idle_tick&.dig(:status)).not_to eq(:checked)
        expect(review.dig(:results, :dream_narration)).to include(success: true, source: :llm)
        expect(prompts.last[:previous_narrations]).to be_empty
        expect(context_state[:pending_release_check]).to include(focus: 'rollback')
        expect(context_state[:dream_reviews]).to contain_exactly(include(disposition: 'proposed'))
      end
    end
  end

  it 'withholds the journal and any check when the host no longer recognizes this dream' do
    with_sources(reference, check) do
      teach
      host = described_class.registry.tick_host_for(identity: person)
      allow(host).to receive(:acknowledge_dream!).and_return(success: false, reason: :stale_dream)
      expect(review).to include(success: false)
      expect_no_credit
      allow(host).to receive(:acknowledge_dream!).and_call_original
      expect(review.dig(:results, :dream_narration)).to include(success: true)
      expect(prompts.last[:previous_narrations]).to be_empty
    end
  end

  it 'reconsiders the exact approved check after journaling, independently of generated prose' do
    with_sources(reference, check) do
      goal = teach
      expect(goal).to include(domain: task, focus: 'rollback', status: 'active')
      expect(context_state[:pending_release_check]).to be_nil
      expect(review.dig(:results, :dream_narration)).to include(source: :llm, success: true)
      expect(prompts.first.dig(:current, :questions)).to contain_exactly(a_string_including('approved', 'rollback'))
      expect(prompts.first.dig(:current, :next_checks)).to contain_exactly(a_string_including('previous reader'))
      expect(prompts.first[:reflection]).to eq(tentative: true, field: 'next_checks', index: 0)
      expect(context_state[:pending_release_check]).to include(goal_id: goal[:id], revision: goal[:revision],
                                                               focus: 'rollback', id: a_kind_of(String))
      expect(context_state[:outcomes]).to be_empty
      expect(report(project: project)).to include(observations: 1, selected_goal: goal)
      expect(jobs.size).to eq(1)
      exposed = Legion::JSON.dump([jobs, prompts, context_state])
      private_data = [reference[:path], reference[:document_id], check[:document_id], 'Dandelion', person,
                      'release_private_queue', 'release_private_jobs']
      private_data.each { |token| expect(exposed).not_to include(token) }
    end
  end

  context 'when the person requested checks on a verified checklist' do
    let(:questions) { ['Did the next report reach the queue?', 'Did a standalone run also fail?'] }
    let(:need) do
      { id: 'request', kind: 'need', topic: 'Report', value: 'Prepare my recovery checklist.', source: 'explicit',
        deliverable_requirement: { format: 'checklist', criteria: questions }, evidence_ids: ['accepted'] }
    end
    let(:turn) do
      { id: 'work', stage: 'work', status: 'observed', outcome: 'drafted', provided_to: ['work'], current_draft: true,
        tool: Legion::Extensions::Agentic::Executive::SYNAPSE_REFLECTION, sources: [{ id: 17, digest: 'a' * 64 }],
        summary: 'Synapse confirmed 0 successes and 2 failures for this operation in the last hour.' }
    end
    let(:pursuit) do
      { id: 'goal', revision: 4, need_id: need[:id], evidence_ids: ['accepted'], verified: true,
        status: 'ready', stage: 'feedback', deliverable: 'checklist', objective: 'Prepare a recovery checklist.',
        research: [turn.slice(:id, :tool, :sources)], review_basis: 'model_and_text_checks', replans: 1 }
    end
    let(:work) { pursuit.except(:research).merge(research_status: 'recorded', research_turns: [turn]) }
    let(:others) { [] }
    let(:earlier) { [] }
    let(:needs) { [] }
    let(:second) do
      { id: 'unrelated', kind: 'need', topic: 'Library', value: 'Prepare the archive index.', source: 'explicit',
        deliverable_requirement: { format: 'checklist', criteria: ['Can the catalogue find every book?'] },
        evidence_ids: ['separate'] }
    end

    # Start at the two scoped owner reads. Keep approval, narration, packing,
    # the current-context comparison and the journal on their ordinary paths.
    def attach_work
      allow(described_class.mind).to receive(:dream_profile).and_wrap_original do |read, **args|
        profile = read.call(**args)
        next unless profile

        partner = profile.partnership
        data = partner.report.merge(concepts: needs + [need], pursuits: earlier + [pursuit] + others)
        allow(partner).to receive(:report).and_return(data)
        allow(partner).to receive(:reviewed_goals) do |goal_ids:|
          goal_ids.map { |id| id == pursuit[:id] ? work : earlier.find { |row| row[:id] == id } }
        end
        profile
      end
    end

    def ordinary_checklist
      submit(text: 'I prefer short answers.', project: project)
      attach_work
      expect(run_reserved_review).to include(success: true)
      prompts.fetch(0).fetch(:current)
    end

    it 'retains the exact questions, a failed earlier review and the separate operation count on one request' do
      current = ordinary_checklist
      expect(current[:next_checks]).to eq(questions)
      expect(prompts.first[:reflection]).to eq(tentative: true, field: 'next_checks', index: 0)
      expect(current[:outcomes]).to include(include('checklist text'), include('earlier draft failed review'))
      expect(current[:tool_observations]).to eq(["During drafting, #{turn[:summary]}"])
      expect(Legion::JSON.dump(current)).not_to include('sources', 'accepted', 'a' * 64)
      expect(context_state[:pending_release_check]).to be_nil
      expect(context_state[:dream_reviews]).to contain_exactly(include(disposition: 'reviewed'))
      expect(Legion::LLM).to have_received(:chat).once
    end

    it 'does not infer a failed review from two failed operations' do
      pursuit[:replans] = 0
      current = ordinary_checklist
      expect(current[:next_checks]).to eq(questions)
      expect(current[:outcomes]).not_to include(include('failed review'))
    end

    def earlier_product
      needs << second
      earlier << pursuit.merge(id: 'another', need_id: 'unrelated', evidence_ids: ['separate'],
                               objective: 'Review the archive index.', research: nil)
    end

    def previous_method
      feedback = [{ approach: 'draft', observations: 1, latest_helpful: false }]
      allow(described_class.mind).to receive(:add_dream_feedback!) do |evidence:, **|
        described_class.mind.send(:fit_feedback!, feedback:, evidence:)
      end
    end

    it 'follows the already selected need even when it was not the newest statement' do
      needs << second
      current = ordinary_checklist
      expect(current[:observations]).to eq(['Report (explicit need) Prepare my recovery checklist.',
                                            'Library (explicit need) Prepare the archive index.'])
      expect(current[:next_checks]).to eq(questions)
      expect(current[:tool_observations]).to eq(["During drafting, #{turn[:summary]}"])
    end

    it 'allows a separate ready product without borrowing its question' do
      earlier_product
      expect(ordinary_checklist[:next_checks]).to eq(questions)
    end

    it 'withholds checks when two distinct needs would render as the same observation' do
      needs << second.merge(topic: need[:topic], value: need[:value])
      current = ordinary_checklist
      expect(current[:observations]).to include('Report (explicit need) Prepare my recovery checklist.')
      expect(current).not_to have_key(:next_checks)
    end

    it 'does not take over the agenda when a different task is active' do
      earlier_product
      earlier.first.merge!(status: 'active', stage: 'work', verified: false)
      expect(ordinary_checklist).not_to have_key(:next_checks)
    end

    it 'rejects a stale selection after another product has taken priority' do
      earlier_product
      snapshot = { pursuits: earlier + [pursuit], selected_pursuit: earlier.first }
      expect(Legion::Gaia::Mind::GoalSources.distinct_review?(pursuit:, report: snapshot)).to be(false)
    end

    it 'does not attribute a shared question to one of two needs' do
      second[:deliverable_requirement][:criteria] = [questions.first.upcase]
      needs << second
      expect(ordinary_checklist).not_to have_key(:next_checks)
    end

    it 'holds the additional questions when two needs share the same supporting event' do
      needs << second.merge(evidence_ids: need[:evidence_ids])
      expect(ordinary_checklist).not_to have_key(:next_checks)
    end

    it 'does not reuse a source attached to two ready drafts even under different call IDs' do
      earlier_product
      earlier.first[:research] = [pursuit[:research].first.merge(id: 'another-call')]
      expect(ordinary_checklist).not_to have_key(:next_checks)
    end

    it 'keeps the requested checks ahead of earlier method feedback when all material fits' do
      earlier_product
      previous_method
      current = ordinary_checklist
      prior = 'Before reusing draft, check whether another approach fits the current need.'
      expect(current[:next_checks]).to eq(questions + [prior])
      expect(current[:outcomes]).to include('The person rated the draft approach unhelpful.')
      expect(prompts.first[:reflection]).to eq(tentative: true, field: 'next_checks', index: 0)
      expect(Legion::LLM).to have_received(:chat).once
    end

    it 'keeps previous feedback intact when only some of the extra checks would fit' do
      previous_method
      policy = { agentic: { language: { narrator: { dream_item_limit: 2 } } } }
      current = Legion::Settings.with_overlay(extensions: policy) { ordinary_checklist }
      expect(current[:next_checks]).to contain_exactly(include('Before reusing draft'))
      expect(current[:outcomes]).to include('The person rated the draft approach unhelpful.')
      expect(current[:tool_observations]).to eq(["During drafting, #{turn[:summary]}"])
      expect(current[:outcomes].size).to eq(2)
    end

    it 'withholds the questions for an active goal using the same need' do
      others << pursuit.merge(id: 'different', status: 'active', stage: 'work', verified: false, research: nil)
      expect(ordinary_checklist).not_to have_key(:next_checks)
    end

    it 'requires the current need to retain the evidence that supported this goal' do
      need[:evidence_ids] = ['replacement']
      current = ordinary_checklist
      expect(current).not_to have_key(:next_checks)
      expect(current[:outcomes].size).to eq(1)
    end

    it 'compares the exact approved source digest even if the call, operation and source IDs match' do
      pursuit[:research].first[:sources] = [{ id: 17, digest: 'b' * 64 }]
      expect(ordinary_checklist).not_to have_key(:next_checks)
    end

    it 'does not credit an approval lost while the ordinary narration was in flight' do
      submit(text: 'I prefer short answers.', project: project)
      attach_work
      during_narration << -> { work[:research_withheld] = true }
      expect(run_reserved_review).to include(success: false, status: :stale)
      expect(context_state[:dream_reviews]).to be_nil
      expect(Legion::LLM).to have_received(:chat).once
    end

    it 'withholds both the questions and the review explanation when only part would fit' do
      policy = { agentic: { language: { narrator: { dream_item_limit: 1 } } } }
      current = Legion::Settings.with_overlay(extensions: policy) { ordinary_checklist }
      expect(current).not_to have_key(:next_checks)
      expect(current[:outcomes].size).to eq(1)
    end

    it 'keeps a concurrent release tied to its approved local reference and exact check' do
      with_sources(reference, check) do
        goal = teach
        attach_work
        expect(run_reserved_review).to include(success: true)
        current = prompts.first.fetch(:current)
        expect(current[:next_checks]).to eq([Legion::Gaia::Mind::Preparation::STEPS.fetch('rollback')])
        expect(current[:outcomes]).not_to include(include('earlier draft'))
        expect(context_state[:pending_release_check]).to include(goal_id: goal[:id], revision: goal[:revision])
      end
    end

    it 'does not replace a missing local approval with a grant from another project' do
      with_sources(approval(file: 'release_review.md', project: 'another'), check) do
        teach
        attach_work
        expect(run_reserved_review).to include(success: true)
        expect(prompts.first.dig(:current, :next_checks) & questions).to be_empty
        expect(context_state[:pending_release_check]).to be_nil
      end
    end
  end

  it 'keeps an approved release check alongside the distinct steps of another active pursuit' do
    with_sources(reference, check) do
      goal = teach
      criterion = 'Compare the dates.'
      step = 'Review the sample.'
      active_pursuit(criteria: [criterion], steps: [criterion, step])
      expect(review.dig(:results, :dream_narration)).to include(success: true)
      current = prompts.fetch(0).fetch(:current)
      expect(current[:next_checks]).to eq([criterion, step, Legion::Gaia::Mind::Preparation::STEPS.fetch('rollback')])
      expect(context_state[:pending_release_check]).to include(goal_id: goal[:id], revision: goal[:revision])
      receipt = context_state.fetch(:dream_reviews).fetch(0)
      expect(receipt[:fingerprints]).to eq(current.transform_values { |items| store.digest(parts: items) })
      expect(receipt[:disposition]).to eq('proposed')
      expect(Legion::LLM).to have_received(:chat).once
    end
  end

  it 'accepts the release check when the prompt budget skips an oversized intervening step' do
    with_sources(reference, check) do
      goal = teach
      criterion = '日付を確認する。'
      active_pursuit(criteria: [criterion], steps: ['記録' * 150])
      limits = { dream_prompt_bytes: 512 }
      Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: limits } } }) { review }
      current = prompts.fetch(0).fetch(:current)
      expect(current[:questions]).to contain_exactly(a_string_including('approved', 'rollback'))
      expect(current[:next_checks]).to eq([criterion, Legion::Gaia::Mind::Preparation::STEPS.fetch('rollback')])
      expect(context_state[:pending_release_check]).to include(goal_id: goal[:id])
    end
  end

  it 'cannot authorize a release from a pursuit check when only the approved question survived' do
    with_sources(reference, check) do
      teach
      active_pursuit(criteria: ['Compare the dates.'])
      limits = { dream_item_limit: 1 }
      Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: limits } } }) { review }
      current = prompts.fetch(0).fetch(:current)
      expect(current[:questions]).to contain_exactly(a_string_including('approved', 'rollback'))
      expect(current[:next_checks]).to eq(['Compare the dates.'])
      expect(context_state[:pending_release_check]).to be_nil
      expect(context_state[:dream_reviews]).to contain_exactly(include(disposition: 'reviewed'))
    end
  end

  it 'rejects a mixed review whose pursuit changed during narration' do
    with_sources(reference, check) do
      teach
      steps = ['Compare the dates.']
      active_pursuit(criteria: [], steps: steps)
      during_narration << -> { steps << 'Verify the time zone.' }
      expect(review).to include(status: :skipped, reason: :stale_dream)
      expect(context_state[:pending_release_check]).to be_nil
      expect(context_state[:dream_reviews]).to be_nil
      expect(jobs).to be_empty
    end
  end

  it 'does not treat a matching pursuit step as a release agenda' do
    with_sources(reference, check) do
      submit(text: 'I prefer short answers.', project: project)
      step = Legion::Gaia::Mind::Preparation::STEPS.fetch('rollback')
      active_pursuit(criteria: [step])
      expect(review.dig(:results, :dream_narration)).to include(success: true)
      expect(prompts.fetch(0).dig(:current, :next_checks)).to eq([step])
      expect(prompts.fetch(0).fetch(:current)).not_to have_key(:questions)
      expect(context_state[:pending_release_check]).to be_nil
    end
  end

  it 'rejects a receipt when the check digest omits part of the packed input' do
    with_sources(reference, check) do
      teach
      active_pursuit(criteria: ['Compare the dates.'])
      allow(described_class.mind).to receive(:commit_review).and_wrap_original do |commit, entry:, **args|
        step = Legion::Gaia::Mind::Preparation::STEPS.fetch('rollback')
        partial = entry[:fingerprints].merge(next_checks: store.digest(parts: [step]))
        commit.call(entry: entry.merge(fingerprints: partial), **args)
      end
      expect(review).to include(success: false, status: :stale)
      expect(context_state[:pending_release_check]).to be_nil
      expect(context_state[:dream_reviews]).to be_nil
    end
  end

  it 'recovers one check for Executive, retiring it independently of subsequent narrations' do
    with_sources(reference, check) do
      goal = teach
      review
      restart
      expect(IndividualityDemo.idle_tick).to include(success: true, status: :checked)
      measurements = context_state.fetch(:release_measurements)
      expect(measurements.size).to eq(4)
      expect(measurements).to all(include(source: 'verified', task: task, focus: 'rollback'))
      expect(context_state[:pending_release_check]).to be_nil
      expect(described_class.decide(identity: person, project: project, task: task))
        .to include(method: 'fixture_replay')
      expect(report(project: project).dig(:activity, :work)).to include(focus: 'rollback', method: 'fixture_replay')
      review
      expect(prompts.last.dig(:current, :outcomes)).not_to be_empty
      expect(prompts.last.dig(:current, :next_checks)).to include(a_string_including('replay a representative fixture'))
      expect(context_state[:pending_release_check]).to be_nil
      expect(context_state[:release_measurements]).to eq(measurements)
      expect(report(project: project)).to include(observations: 1, selected_goal: goal)
    end
    expect(described_class.decide(identity: person, project: project, task: task)[:method]).to be_nil
    expect(report(project: project).dig(:activity, :work)).not_to have_key(:method)
  end

  it 'remeasures changed approvals on one relationship without adding votes or stranding a restored grant' do
    renewed = approval(file: 'release_check.json', purpose: :release_check)
    changed = approval(file: 'release_stale_fixture.json', purpose: :release_check)
    guide = approval(file: 'release_review.md')
    ids = nil
    teach
    trials = [[reference, check, true], [reference, check, false], [reference, renewed, true],
              [guide, renewed, true], [reference, changed, true], [reference, changed, false],
              [reference, check, true], [reference, changed, true], [reference, check, true]]
    trials.each do |manual, source, expected|
      with_sources(manual, source) do
        expect(review.dig(:results, :dream_narration)).to include(success: true)
        expect(context_state.key?(:pending_release_check)).to eq(expected)
        job = jobs.shift
        result = job ? Legion::Extensions::Agentic::Executive::Runners::Goals.advance(**job) : {}
        expect(result[:status] == :checked).to eq(expected)
        decision = described_class.decide(identity: person, project: project, task: task)
        method = source == changed ? 'contract_diff' : 'fixture_replay'
        expect(decision[:method]).to eq(method)
        expect(decision.dig(:scores, method)).to include(attempts: 2, successes: 2)
        ids ||= decision[:method_evidence_ids].sort
        expect(ids.size).to eq(4)
        expect(decision[:method_evidence_ids].sort).to eq(ids)
        expect(context_state[:release_measurements].map { |item| item[:id] }.sort).to eq(ids)
        expect(report(project: project)[:observations]).to eq(1)
      end
      restart
      expect(described_class.decide(identity: person, project: project, task: task)[:scores]).to be_empty
    end
  end

  it 'retries an interrupted first comparison after restart without reviving retired measurements' do
    runner = Legion::Extensions::Agentic::Executive::Runners::Goals
    with_sources(reference, check) do
      teach
      review
      Legion::Settings.with_overlay(extensions: { knowledge: { enabled: false } }) do
        expect(runner.advance(**jobs.shift)).to include(status: :stale)
        expect(context_state).not_to have_key(:release_measurements)
      end
      restart
      review
      expect(runner.advance(**jobs.shift)).to include(status: :checked)
      expect(context_state[:release_measurements].size).to eq(4)

      # Simulate the bounded snapshot rolling over while retaining the durable event marks.
      store.update(identity: person) do |state, _|
        state[:contexts].first.delete(:release_measurements)
        { recorded: true }
      end
      restart
      review
      expect(context_state).not_to have_key(:pending_release_check)
      expect(context_state).not_to have_key(:release_measurements)
    end
  end

  [1, 2].each do |changed|
    it "remeasures only overlapping observations on return after #{changed} of two trials change" do
      teach
      with_revised_check(trials: changed) do |alternate|
        [check, alternate, check, alternate, check].each_with_index do |source, index|
          with_sources(reference, source) do
            review
            pending = index < 2 || changed == 1
            expect(context_state.key?(:pending_release_check)).to eq(pending)
            job = jobs.shift
            result = job ? Legion::Extensions::Agentic::Executive::Runners::Goals.advance(**job) : {}
            expect(result[:status] == :checked).to eq(pending)
            decision = described_class.decide(identity: person, project: project, task: task)
            expect(decision[:method]).to eq(source == check ? 'fixture_replay' : 'contract_diff')
            expect(decision[:method_evidence_ids].uniq.size).to eq(4)
            expect(context_state[:release_measurements].size).to eq(index.zero? ? 4 : 4 + (2 * changed))
          end
          restart
        end
      end
    end
  end

  it 'explains the private clock and pending work immediately after a restart without waking a job' do
    with_sources(reference, check) do
      teach
      active = report(project: project).fetch(:activity)
      expect(active[:dream]).to include(status: :waiting, reason: :idle_threshold, last_attempt_at: nil)
      expect(active[:work][:active_goals]).to eq(1)
      review
      restart
      status = report(project: project).fetch(:activity)
      expect(status[:dream]).to include(status: :waiting, reason: :backoff, last_outcome: :proposed, reviews: 1)
      expect(status[:dream][:evidence_counts]).to include(questions: 1, next_checks: 1)
      expect(Time.iso8601(status[:dream][:next_due_at])).to be > Time.iso8601(status[:dream][:last_attempt_at])
      expect(status[:work]).to include(status: :eligible, reason: :release_check, pending_measurements: 1)
      expect(context_state).to have_key(:pending_release_check)
      expect(report(project: 'other').dig(:activity, :dream)).to include(reason: :no_signal, reviews: 0)
      expect(status[:work]).to include(focus: 'rollback')
      labels_removed = status.merge(work: status[:work].except(:focus))
      expect(Legion::JSON.dump(labels_removed)).not_to include('rollback', 'Dandelion', 'fingerprints', 'operation_id',
                                                               'goal_id', 'fixture', 'content', 'previous reader')
      expect(Legion::LLM).to have_received(:chat).once
    end
    expect(report(project: project).dig(:activity, :dream, :reviews)).to eq(0)
  end

  it 'audits only the live goal’s distinct original events in this project and conversation' do
    text = 'For releases, always check rollback first.'
    submit(text: text, thread: 'prior', project: project)
    submit(text: text, project: 'another')
    submit(text: text, project: project, id: 'first')
    submit(text: text, project: project, id: 'second')
    runners = described_class.registry.runner_instances_for(identity: person)
    memory = runners.fetch(:Memory_Traces)
    scope = { agent_id: agent, identity: person }
    sources = memory.retrieve_by_domain(domain_tag: "partner:#{person}", **scope).fetch(:traces)
    original = sources.find { |trace| trace.dig(:content_payload, :exchange_id) == 'first' }
    payload = original.fetch(:content_payload)
    [payload, payload.merge(generation: 'f' * 64)].each do |data|
      memory.store_trace(type: :episodic, domain_tags: original[:domain_tags], content_payload: data, **scope)
    end
    expect(runners.fetch(:Memory_Consolidation)).not_to receive(:hebbian_link)
    result = review
    audit = result.dig(:results, :memory_audit)
    expect(audit).to include(status: :completed, count: 2, related: true)
    expect(audit).not_to have_key(:traces)
    expect(result.dig(:results, :association_walk, :reason)).to eq(:existing_evidence)
    expect(report(project: project)[:observations]).to eq(4)
    exposed = Legion::JSON.dump([prompts, jobs, audit])
    [payload[:event_id], payload[:generation], original[:trace_id], text].each do |value|
      expect(exposed).not_to include(value)
    end
  end

  it 'selects the goal source before the memory limit even after unrelated project activity and restart' do
    teach
    key = store.digest(parts: ['project', project])
    3.times { |index| submit(text: 'An unrelated conversation.', project: 'elsewhere', id: "noise-#{index}") }
    restart
    context = described_class.mind.dream_context(identity: person, context_key: key)
    memory = described_class.registry.runner_instances_for(identity: person).fetch(:Memory_Traces)
    Legion::Settings.with_overlay(gaia: { knowledge: { memory_audit_limit: 1 } }) do
      cue = context.fetch(:memory_cue)
      expect(Legion::Gaia::DreamMemory.audit(runner: memory, identity: person, context_key: key, cue: cue))
        .to eq(success: true, count: 1, related: false)
      other = store.digest(parts: %w[project elsewhere])
      expect(Legion::Gaia::DreamMemory.audit(runner: memory, identity: person, context_key: other, cue: cue))
        .to include(status: :skipped, reason: :no_candidates)
    end
  end

  it 'retains the last accepted evidence digest across restart only while there is nothing left to check' do
    submit(text: 'I prefer short answers.', project: project)
    expect(review.dig(:results, :dream_narration, :success)).to be(true)
    expect(review.dig(:results, :dream_narration)).to include(status: :skipped, reason: :unchanged_evidence)
    restart
    described_class.heartbeat
    expect(review.dig(:results, :dream_narration, :reason)).to eq(:unchanged_evidence)
    expect(prompts.size).to eq(1)
    submit(text: 'I prefer detailed answers.', project: project)
    expect(review.dig(:results, :dream_narration, :success)).to be(true)
    expect(prompts.last.dig(:current, :preferences)).to include(a_string_including('detailed'))
    expect(prompts.last[:previous_narrations]).to be_empty
    expect(prompts.size).to eq(2)
    expect(report(project: project)[:observations]).to eq(2)
  end

  it 'keeps the goal readable when a historical snapshot has only fingerprints or its journal is stale' do
    teach
    review
    expect(context_state.fetch(:dream_narrations).fetch(:texts).size).to eq(1)
    %i[old stale].each do |kind|
      store.update(identity: person) do |state, _|
        context = state[:contexts].fetch(0)
        if kind == :old
          context.delete(:dream_narrations)
        else
          context.fetch(:dream_narrations)[:texts] = ['A note from a different review.']
        end
        { recorded: true }
      end
      restart
      expect(review.dig(:results, :dream_narration)).to include(success: true)
      expect(prompts.last[:previous_narrations]).to be_empty
      expect(report(project: project).dig(:selected_goal, :focus)).to eq('rollback')
    end
  end

  it 'reads scoped narration with current limits after restart without scheduling or changing the mind' do
    teach
    review
    review
    restart
    state = store.read(identity: person)
    before = described_class.tick_count
    expect(Legion::LLM).not_to receive(:chat)
    expect(Legion::LLM).not_to receive(:structured)
    empty = { available: true, reviews: 0, entries: [] }
    expect(described_class.dream_history(identity: person)).to eq(empty)
    expect(described_class.dream_history(identity: 'someone-else', project: project)).to eq(empty)
    expect(described_class.dream_history(identity: person, project: 'other')).to eq(empty)

    scope = { identity: person, project: project }
    history = described_class.dream_history(**scope)
    expect(history).to include(available: true, reviews: 2)
    notes = history.fetch(:entries)
    expect(notes.map { |entry| entry[:narrative] }).to match([include('attempt 1'), include('attempt 2')])
    expect(notes.last).to include(source: 'llm', disposition: 'reviewed', categories: include(:questions))
    stamp = context_state[:dream_reviews].last[:at]
    expect(notes.last[:recorded_at]).to eq(Time.at(0, stamp, :microsecond).utc.iso8601(6))
    Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { dream_history_limit: 1 } } } }) do
      expect(described_class.dream_history(**scope)).to include(reviews: 1, entries: [notes.last])
    end
    Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { dream_narrative_bytes: 8 } } } }) do
      expect(described_class.dream_history(**scope)).to include(reviews: 2, entries: [])
    end
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(described_class.dream_history(**scope)).to eq(available: false, reason: :learning_paused)
    end
    expect(store.read(identity: person)).to eq(state)
    expect(described_class.tick_count).to eq(before)
  end

  it 'retires narrative text from the previous check on a correction even when the user later switches back' do
    teach
    review
    expect(context_state).to have_key(:dream_narrations)
    submit(text: 'For releases, always check upgrade first.', project: project)
    expect(context_state).not_to have_key(:dream_narrations)
    expect(described_class.dream_history(identity: person, project: project)[:entries]).to be_empty
    submit(text: 'For releases, always check rollback first.', project: project)
    restart
    expect(review.dig(:results, :dream_narration)).to include(success: true)
    expect(prompts.last[:previous_narrations]).to be_empty
    expect(report(project: project).dig(:selected_goal, :focus)).to eq('rollback')
  end

  it 'keeps approved bootstrap sources dormant until an actual human selects this project' do
    with_sources(reference, check) do
      expect(described_class.bootstrap_owner(identity: person, project: project))
        .to include(success: true, observations: 0)
      restart
      expect(described_class.heartbeat[:identity]).to be_nil
      expect(prompts).to be_empty
      expect(context_state).not_to have_key(:pending_release_check)
      expect(store.read(identity: person)).not_to have_key(:idle_schedule)
    end
  end

  it 'changes only the scoped question for an approved reference without measurement permission' do
    other = approval(file: 'release_review.md', identity: 'another-reader')
    elsewhere = approval(file: 'release_check.json', purpose: :release_check, project: 'elsewhere')
    with_sources(other, elsewhere) do
      teach
      review
      expect(prompts.last.dig(:current, :questions).first).not_to include('approved')
    end
    with_sources(reference, elsewhere) do
      review
      expect(prompts.last.dig(:current, :questions).first).to include('approved')
      expect(prompts.last[:previous_narrations]).to be_empty
      expect(context_state[:pending_release_check]).to be_nil
      expect(context_state[:outcomes]).to be_empty
      expect(report(project: project)[:observations]).to eq(1)
    end
  end

  it 'discards an in-flight proposal if its reference expires during narration' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    temporary = approval(file: 'release_review.md', expires_at: (now + 30).iso8601)
    with_sources(temporary, check) do
      teach
      during_narration << -> { now += 31 }
      expect(review).to eq(status: :skipped, reason: :stale_dream)
      expect(context_state[:pending_release_check]).to be_nil
      expect(jobs).to be_empty
      review
      expect(prompts.last[:previous_narrations]).to be_empty
      expect(prompts.last.dig(:current, :questions).first).not_to include('approved')
    end
  end

  it 'requires both the rendered check and a successful journal append' do
    with_sources(reference, check) do
      teach
      Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { dream_item_bytes: 50 } } } }) do
        review
        expect(prompts.last[:current]).not_to have_key(:next_checks)
        expect(context_state[:pending_release_check]).to be_nil
      end
      Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { max_journal_size: 0 } } } }) do
        review
        expect(context_state[:pending_release_check]).to be_nil
      end
      Legion::Settings.with_overlay(gaia: { learning: { pursue_goals: false } }) do
        review
        expect(context_state[:pending_release_check]).to be_nil
      end
    end
  end
end
