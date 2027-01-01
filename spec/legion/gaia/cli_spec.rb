# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tempfile'

RSpec.describe 'The dormant GAIA command owner' do
  host_library = File.join(GaiaCliContract::HOST, 'lib')
  raise 'Qualified immutable Host CLI test input is missing' unless File.directory?(host_library)

  $LOAD_PATH.unshift(host_library)
  require 'legion/gaia/cli'

  let(:command) { Legion::CLI::Gaia }
  let(:id) { '2' * 64 }
  let(:goal) { { id: 'goal-1', status: 'active', stage: 'plan', scope: 'standing', verified: false } }
  let(:http) { instance_double(Net::HTTP) }
  let(:response) { instance_double(Net::HTTPResponse, code: '200', body: Legion::JSON.dump({ data: payload })) }
  let(:payload) { {} }
  let(:token) { @token }

  around do |example|
    Tempfile.create('gaia-cli-token') do |file|
      file.write("header.payload.signature\n")
      file.flush
      @token = file.path
      example.run
    end
  end

  before do
    allow(Net::HTTP).to receive(:new).and_return(http)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:request).and_return(response)
  end

  def invoke(*arguments)
    command.start([*arguments, '--identity-token-file', token, '--json', '--no-color'])
  end

  def output_for(*)
    previous = $stdout
    $stdout = StringIO.new
    invoke(*)
    $stdout.string
  ensure
    $stdout = previous
  end

  it 'keeps every original command, option, alias, default, helper visibility and help output' do
    original = File.join(GaiaCliContract::HOST, 'lib/legion/cli/gaia_command.rb')
    contract = File.join(GaiaCliContract::ROOT, 'spec/support/cli_contract.rb')
    script = <<~RUBY
      require #{contract.inspect}
      require #{original.inspect}
      puts Legion::JSON.dump(GaiaCliContract.projection(command_class: Legion::CLI::Gaia))
    RUBY
    output, errors, status = GaiaCliContract.capture(script:)
    expect(status.exitstatus).to eq(0), errors
    current = Legion::JSON.load(Legion::JSON.dump(GaiaCliContract.projection(command_class: command)))
    expect(current).to eq(Legion::JSON.load(output))
    original_help, errors, status = GaiaCliContract.capture(
      script: "require #{original.inspect}; Legion::CLI::Gaia.start(ARGV)", arguments: %w[help --no-color]
    )
    expect(status.exitstatus).to eq(0), errors
    moved_help, errors, status = GaiaCliContract.capture(
      script: "require 'legion/gaia/cli'; Legion::CLI::Gaia.start(ARGV)", arguments: %w[help --no-color]
    )
    expect(status.exitstatus).to eq(0), errors
    expect(moved_help).to eq(original_help)
  end

  it 'keeps normal library require separate from CLI loading, registration and boot' do
    script = <<~RUBY
      require 'legion/gaia'
      cli = $LOADED_FEATURES.any? { |file| file.end_with?('/legion/gaia/cli.rb', '/legion/cli/gaia_command.rb') }
      result = { started: Legion::Gaia.started?, mind: !Legion::Gaia.mind.nil?, cli: cli }
      puts 'GAIA_REQUIRE_RESULT=' + Legion::JSON.dump(result)
    RUBY
    output, errors, status = GaiaCliContract.capture(script:)
    expect(status.exitstatus).to eq(0), errors
    receipts = output.lines.grep(/\AGAIA_REQUIRE_RESULT=/)
    expect(receipts.size).to eq(1)
    expect(Legion::JSON.load(receipts.first.delete_prefix('GAIA_REQUIRE_RESULT=')))
      .to eq(started: false, mind: false, cli: false)
  end

  it 'refuses to load over the original owner without changing that implementation' do
    original = File.join(GaiaCliContract::HOST, 'lib/legion/cli/gaia_command.rb')
    script = <<~RUBY
      require #{original.inspect}
      begin
        require 'legion/gaia/cli'
        abort 'Conflicting owner was accepted'
      rescue LoadError => error
        abort error.message unless error.message.include?('existing host GAIA command owner')
      end
      helpers = $LOADED_FEATURES.any? { |file| file.include?('/legion/gaia/cli/') }
      puts Legion::JSON.dump({ owner: Legion::CLI::Gaia.instance_method(:mind).source_location.first,
                               helpers: helpers })
    RUBY
    output, errors, status = GaiaCliContract.capture(script:)
    expect(status.exitstatus).to eq(0), errors
    expect(Legion::JSON.load(output)).to eq(owner: original, helpers: false)
  end

  it 'retains separate dormant grouped and interactive binding declarations' do
    expect(Legion::Gaia::CLI::GROUP_COMMANDS).to eq([
                                                      { path: %w[ai gaia], command_class: command,
                                                        description: 'GAIA cognitive coordination' }
                                                    ])
    expect(Legion::Gaia::CLI::INTERACTIVE_COMMANDS).to eq([
                                                            { path: ['gaia'], command_class: command,
                                                              description: 'Inspect your GAIA goals and give feedback' }
                                                          ])
    expect(Legion::Gaia.started?).to be(false)
    expect(Legion::CLI).not_to respond_to(:register_library_commands)
  end

  it 'keeps rendered evidence, withholding, selections and artifacts identical to the original owner' do
    original = File.join(GaiaCliContract::HOST, 'lib/legion/cli/gaia_command.rb')
    ready = goal.merge(status: 'ready', stage: 'feedback', verified: true, approach: 'draft',
                       objective: 'Compare readers', evidence_count: 2, review_basis: 'model_and_text_checks',
                       artifact: { title: 'Comparison', body: "First condition\nSecond condition" })
    withheld = ready.merge(verified: false, deliverable: 'checklist', reason: 'unsupported_details',
                           review_status: 'withheld', next_action: 'retry')
    selection = { basis: 'revised_after_feedback', reviewed_approach: 'checklist', verified_results: 2,
                  helpful: 0, unhelpful: 2, latest_outcome: 'unhelpful' }
    turn = { id: '8' * 64, stage: 'work', attempt: 1, round: 1, action: 'tool',
             tool: 'legion-knowledge-query-retrieve', question: 'Which condition changed?', status: 'observed',
             duration_ms: 12, outcome: 'drafted', provided_to: %w[research work], summary: 'Compare both conditions.',
             sources: [{ id: 'source-1', digest: 'a' * 64 }] }
    report = { goal: ready.merge(selection:), research_status: 'recorded', research_withheld: false,
               steps: [{ stage: 'work', status: 'completed', turns: [turn] }] }
    cases = [
      [%w[mind], { observations: 4, selected_pursuit: ready, pursuits: [ready, withheld.merge(id: 'goal-2')],
                   goals: [], preferences: { verbosity: 'concise' }, preparations: [],
                   understanding: { status: 'partial', reason: 'invalid_output', interpreted: 1, fallback: 2 } }],
      [%w[goal goal-1], { goal: ready }], [%w[goal goal-1], { goal: withheld }],
      [%w[goal goal-1], { goal: ready.merge(paused: true) }], [%w[review goal-1], report],
      [%w[review goal-1], report.merge(goal: withheld, research_status: 'withheld', steps: [])]
    ]
    cases.each do |arguments, payload|
      baseline, errors, status = GaiaCliContract.render(entry: original, arguments:, payload:)
      expect(status.exitstatus).to eq(0), errors
      expected = Legion::JSON.load(baseline)
      expect(expected[:status]).to eq(0), expected[:output]
      actual, errors, status = GaiaCliContract.render(entry: 'legion/gaia/cli', arguments:, payload:)
      expect(status.exitstatus).to eq(0), errors
      expect(Legion::JSON.load(actual)).to eq(expected)
    end
  end

  it 'keeps the original read commands and response shapes on their owner routes' do
    concept = { id:, kind: 'preference', value: 'Compare readers', tentative: true }
    cases = [
      [%w[mind], '/api/gaia/mind', { observations: 0, goals: [], preferences: {} }, nil],
      [%w[goals], '/api/gaia/goals', { scope: 'standing', goals: [goal], count: 1 }, nil],
      [%w[goal goal-1], '/api/gaia/goals/goal-1', { goal: }, goal],
      [%w[review goal-1], '/api/gaia/goals/goal-1/review', { goal:, research_status: 'none', steps: [] }, nil],
      [%w[concepts --limit 2], '/api/gaia/concepts?limit=2', { concepts: [concept], total: 1 }, nil],
      [['concept', id], "/api/gaia/concepts/#{id}", { concept: }, concept],
      [%w[status], '/api/gaia/status', { started: true, mode: 'agent' }, nil],
      [%w[channels], '/api/gaia/channels', { channels: [], count: 0 }, nil],
      [%w[buffer], '/api/gaia/buffer', { depth: 0, empty: true, max_size: 32 }, nil],
      [%w[sessions], '/api/gaia/sessions', { count: 0, active: false }, nil]
    ]
    cases.each do |arguments, path, data, expected|
      allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: }))
      expect(Legion::JSON.load(output_for(*arguments))).to eq(expected || data)
      expect(http).to have_received(:request).with(have_attributes(path:)).at_least(:once)
    end
    expect(http).to have_received(:request).exactly(cases.size).times do |request|
      expect(request.method).to eq('GET')
      expect(request.body).to be_nil
      expect(request['Authorization']).to eq('Bearer header.payload.signature')
    end
  end

  it 'keeps every original mutation command, positional adapter, receipt and exact payload' do
    allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true } }))
    cases = { 'confirm' => 'confirmed', 'reject' => 'rejected', 'keep' => 'kept', 'correct' => 'corrected' }
    previous = $stdin
    cases.each do |name, outcome|
      $stdin = StringIO.new("受付向けに要約する\n")
      result = Legion::JSON.load(output_for(name, id, '--evidence-id', 'receipt'))
      expect(result).to eq(recorded: true, outcome:, concept_id: id, evidence_id: 'receipt')
    end
    expect(Legion::JSON.load(output_for('forget', id, '--confirm', '--evidence-id', 'receipt')))
      .to include(recorded: true, outcome: 'forgotten', evidence_id: 'receipt')
    expect(Legion::JSON.load(output_for('feedback', 'goal-1', 'resolved', '--evidence-id', 'receipt')))
      .to eq(recorded: true, evidence_id: 'receipt')
    requests = []
    expect(http).to(have_received(:request).exactly(6).times) do |request|
      requests << request
    end
    expect(requests.first(4).map(&:path)).to eq(["/api/gaia/concepts/#{id}/feedback"] * 4)
    bodies = requests.first(4).map { |row| Legion::JSON.load(row.body) }
    expect(bodies).to eq([
                           { evidence_id: 'receipt', outcome: 'confirmed' },
                           { evidence_id: 'receipt', outcome: 'rejected' },
                           { evidence_id: 'receipt', outcome: 'kept' },
                           { evidence_id: 'receipt', outcome: 'corrected', replacement: '受付向けに要約する' }
                         ])
    expect(requests.last(2).map(&:method)).to eq(%w[DELETE POST])
    expect(Legion::JSON.load(requests[-2].body)).to eq(evidence_id: 'receipt', confirm: true)
    expect(Legion::JSON.load(requests.last.body)).to eq(outcome: 'resolved', evidence_id: 'receipt')
  ensure
    $stdin = previous
  end

  it 'confirms the project through the original owner before writing without a selector in the body' do
    allow(response).to receive(:body).and_return(Legion::JSON.dump({ data: { recorded: true } }))
    allow(response).to receive(:[]).with('X-Legion-Project').and_return('orchard')
    result = Legion::JSON.load(output_for('feedback', 'goal-1', 'retry', '--project', 'orchard',
                                          '--evidence-id', 'receipt'))
    expect(result).to eq(recorded: true, evidence_id: 'receipt')
    requests = []
    expect(http).to(have_received(:request).twice) do |request|
      requests << request
    end
    expect(requests.map(&:method)).to eq(%w[HEAD POST])
    expect(requests.map(&:path)).to eq(['/api/gaia/status', '/api/gaia/goals/goal-1/feedback'])
    expect(requests.map { |row| row['X-Legion-Project'] }.uniq).to eq(['orchard'])
    expect(requests.map { |row| row['Authorization'] }.uniq).to eq(['Bearer header.payload.signature'])
    expect(Legion::JSON.load(requests.last.body)).to eq(outcome: 'retry', evidence_id: 'receipt')
  end

  it 'keeps denied cleartext credentials and forgetting checks before a write' do
    expect(Legion::CLI::Connection).not_to receive(:identity_token)
    expect(http).not_to receive(:request)
    expect { invoke('mind', '--host', 'other.example') }.to raise_error(SystemExit)
    expect { invoke('forget', id) }.to raise_error(SystemExit)
    expect { invoke('concept', '../other') }.to raise_error(SystemExit)
  end
end
