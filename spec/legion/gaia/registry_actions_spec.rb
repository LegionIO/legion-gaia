# frozen_string_literal: true

require 'spec_helper'
require 'rack/mock'
require 'sinatra/base'
require 'legion/extensions/agentic/inference/prediction'
require 'legion/extensions/agentic/executive/volition'

RSpec.describe Legion::Gaia::Routes, 'live owner confirmations' do
  include_context 'a verified GAIA partnership'

  let(:principal) { Struct.new(:to_caller_hash) }
  let(:client) do
    app = Class.new(Sinatra::Base) do
      set :environment, :test
      set :raise_errors, true
      set :show_exceptions, false
      register Legion::Gaia::Routes
    end
    Rack::MockRequest.new(app)
  end

  def owner(identity: person, project: nil, **)
    claims = { requested_by: { type: :human, principal_id: identity, project: project }.compact }
    { 'legion.principal' => principal.new(claims) }
  end

  def post(id:, thread: 'room', scope: {}, status: 200, **data)
    payload = { content: 'PrivateActionMarker', conversation_id: thread, exchange_id: id }.merge(data)
    env = owner(**scope).merge('CONTENT_TYPE' => 'application/json', input: Legion::JSON.dump(payload))
    response = client.post('http://localhost/api/gaia/ingest', env)
    expect(response.status).to eq(status)
    Legion::JSON.load(response.body)[:data]
  end

  def read_mind(thread: 'room', **scope)
    response = client.get("http://localhost/api/gaia/mind?conversation_id=#{thread}&project=spoofed", owner(**scope))
    expect(response.status).to eq(200)
    Legion::JSON.load(response.body).fetch(:data)
  end

  def actions(thread: 'room', **scope)
    summary = read_mind(thread: thread, **scope).fetch(:pending_actions)
    expect(summary[:lifetime]).to eq('current_session')
    expect(Legion::JSON.dump(summary)).not_to include('PrivateActionMarker', 'SecretPrediction', 'expected_outcome')
    summary.fetch(:items)
  end

  def issue(id:, scope: {})
    request = { domain: 'review', description: 'SecretPrediction', expected_outcome: true }
    post(id: id, scope: scope, prediction_request: request, project: 'forged')
    result = Legion::Gaia.heartbeat
    expect(result.dig(:results, :prediction_engine)).to include(outcome_verifiable: true)
    actions(**scope).find { |item| item[:prediction_id] && item[:source_exchange_id] == id }
  end

  def confirm(item, outcome:, actual:, id: SecureRandom.uuid, **)
    report = item.slice(:prediction_id, :intention_id, :source_exchange_id)
    report.merge!(outcome: outcome, actual: actual, confirmation: 'human_observed')
    post(id: id, cognitive_outcome: report, **)&.fetch(:cognitive_outcome, nil)
  end

  def resolve(project:, goal_id:, status:)
    data = Legion::JSON.dump({ outcome: 'resolved', evidence_id: 'shared-evidence' })
    headers = owner(project: project).merge('CONTENT_TYPE' => 'application/json', input: data)
    response = client.post("http://localhost/api/gaia/goals/#{goal_id}/feedback", headers)
    expect(response.status).to eq(status)
    Legion::JSON.load(response.body).fetch(:data)
  end

  it 'keeps identical client input and feedback labels independent between trusted projects across a restart' do
    goals = {}
    %w[north south].zip(%w[rollback upgrade]).each do |project, focus|
      receipt = post(id: 'same', scope: { project: project }, project: 'other',
                     content: "For releases, always check #{focus} first.")
      expect(receipt).to include(exchange_id: 'same', learned: true)
      Legion::Gaia.heartbeat
      goal = report(project: project).fetch(:selected_goal)
      goals[project] = goal.fetch(:id)
      url = "http://localhost/api/gaia/goals/#{goal[:id]}"
      detail = client.get(url, owner(project: project))
      expect(detail.status).to eq(200)
      expect(Legion::JSON.load(detail.body).dig(:data, :goal))
        .to include(scope: 'project', focus: focus, evidence_count: 1)
      expect(client.get(url, owner(project: 'unused')).status).to eq(404)
      expect(resolve(project: 'unused', goal_id: goal[:id], status: 409)).to include(recorded: false)
      expect(resolve(project: project, goal_id: goal[:id], status: 200))
        .to include(recorded: true, goal: include(id: goal[:id], status: 'completed'))
    end
    restart
    goals.each do |project, id|
      expect(post(id: 'same', scope: { project: project }, status: 409)).to include(reason: 'duplicate')
      expect(resolve(project: project, goal_id: id, status: 409)).to include(reason: 'duplicate')
    end
    expect(report[:observations]).to eq(2)
  end

  it 'honors an existing unqualified feedback marker only in its original proven scope' do
    post(id: 'before', scope: { project: 'north' }, content: 'For releases, always check rollback first.')
    Legion::Gaia.heartbeat
    previous = report(project: 'north').fetch(:selected_goal)
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    # Earlier hosts wrote the unsuffixed marker while operating on a project.
    prior = store.feedback(identity: person, kind: 'goal', evidence_id: 'shared-evidence',
                           outcome: 'resolved', confirm: false) do |state, token|
      profile = Legion::Gaia::Mind::Experience.new(store: store, state: state, project: 'north')
      profile.agenda.conclude(goal_id: previous[:id], kind: 'resolved', token: token)
    end
    expect(prior[:recorded]).to be(true)
    restart
    %w[north south].each do |project|
      post(id: 'later', scope: { project: project }, content: 'For releases, always check upgrade first.')
      Legion::Gaia.heartbeat
      goal = report(project: project).fetch(:selected_goal)
      status = project == 'north' ? 409 : 200
      answer = resolve(project: project, goal_id: goal[:id], status: status)
      expect(answer[:recorded]).to be(project == 'south')
      expect(answer[:reason]).to eq('duplicate') if project == 'north'
    end
  end

  it 'rejects a legacy project retry before interpretation and admits an independently bound project' do
    submit(id: 'old', thread: 'room', project: 'north', text: 'hello')
    restart
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).not_to receive(:structured)
    expect(post(id: 'old', scope: { project: 'north' }, status: 409)).to include(reason: 'duplicate')
    allow(Legion::LLM).to receive(:started?).and_return(false)
    expect(post(id: 'old', scope: { project: 'south' })).to include(observed: true, learned: false, exchange_id: 'old')
    expect(report[:observations]).to eq(2)
  end

  it 'leaves a historical occurrence uncredited if its project evidence has expired' do
    %w[old recent].each { |id| submit(id: id, thread: 'room', project: 'north', text: 'hello') }
    restart
    expect(post(id: 'old', scope: { project: 'north' }, status: 409)).to include(reason: 'ambiguous_legacy_input')
    expect(report[:observations]).to eq(2)
  end

  it 'distinguishes standing records from the authenticated project without exposing its private goal' do
    scope = { project: 'private-project' }
    post(id: 'standing', content: 'For releases, always check rollback first.')
    Legion::Gaia.heartbeat
    post(id: 'project', scope: scope, content: 'For releases, always check upgrade first.')
    Legion::Gaia.heartbeat

    standing = read_mind
    expect(standing.dig(:activity, :work)).to include(active_goals: 1, focus: 'rollback')
    expect(standing).not_to have_key(:scopes)
    current = read_mind(**scope)
    expect(current[:scopes]).to include(goals: 'standing', decision: 'standing', activity: 'current_project')
    expect(current.dig(:activity, :work)).to include(active_goals: 1, focus: 'upgrade')
    expect(current[:selected_goal]).to eq(standing[:selected_goal])
    expect(current[:decision]).to eq(standing[:decision])
    expect(Legion::JSON.dump(current)).not_to include('private-project', 'always check upgrade')
    expect(read_mind(project: 'unused').dig(:activity, :work).slice(:focus, :method)).to be_empty
    Legion::Settings.with_overlay(gaia: { learning: { pursue_goals: false } }) do
      expect(read_mind(**scope).dig(:activity, :work).slice(:focus, :method)).to be_empty
    end
    post(id: 'withdraw', scope: scope, content: 'Stop checking upgrade for releases.')
    withdrawn = read_mind(**scope)
    expect(withdrawn.dig(:activity, :work).slice(:focus, :method)).to be_empty
    expect(withdrawn[:selected_goal]).to eq(standing[:selected_goal])
  end

  it 'grades two independent predictions in reverse order and rejects retries without exposing observations' do
    first = issue(id: 'one')
    second = issue(id: 'two')
    expect(first[:outcomes]).to eq(%w[correct incorrect])
    expect(first[:prediction_id]).not_to eq(second[:prediction_id])
    expect(confirm(second, outcome: 'incorrect', actual: false, id: 'second-report')[:prediction])
      .to include(resolved: true, outcome: 'incorrect')
    confirm(second, outcome: 'incorrect', actual: false, id: 'second-report', status: 409)
    expect(confirm(second, outcome: 'incorrect', actual: false)[:prediction]).to include(reason: 'already_resolved')
    expect(actions.select { |item| item[:prediction_id] }).to eq([first])
    expect(confirm(first, outcome: 'correct', actual: true)[:prediction]).to include(resolved: true, outcome: 'correct')
    expect(actions.none? { |item| item[:prediction_id] }).to be(true)
  end

  it 'limits views and receipts to the original person, project, conversation and source turn' do
    scope = { project: 'north' }
    claim = issue(id: 'one', scope: scope)
    expect(claim).to include(source_exchange_id: 'one')
    expect(actions(project: 'south')).to be_empty
    expect(actions(project: 'forged')).to be_empty
    expect(actions(project: 'north', thread: 'other')).to be_empty
    [{ project: 'south' }, { project: 'north', identity: 'other-reader' }].each do |other|
      result = confirm(claim, outcome: 'correct', actual: true, scope: other)
      expect(result[:prediction]).to include(reason: 'unmatched_outcome')
      expect(actions(**other)).to be_empty
    end
    wrong_thread = confirm(claim, outcome: 'correct', actual: true, scope: scope, thread: 'other')
    expect(wrong_thread[:prediction]).to include(reason: 'unmatched_outcome')
    wrong_source = confirm(claim.merge(source_exchange_id: 'another'), outcome: 'correct', actual: true, scope: scope)
    expect(wrong_source[:prediction]).to include(reason: 'unmatched_outcome')
    expect(confirm(claim, outcome: 'correct', actual: true, scope: scope)[:prediction]).to include(resolved: true)
  end

  it 'accepts one exact active intention without reporting its private goal text' do
    issue(id: 'one')
    item = actions.find { |action| action[:intention_id] }
    expect(item).to include(outcomes: ['completed'], max_remaining_ticks: be_positive)
    reply = confirm(item, outcome: 'completed', actual: 'PrivateActionMarker')
    expect(reply[:intention]).to eq(status: 'completed', intention_id: item[:intention_id])
    expect(confirm(item, outcome: 'completed', actual: true)[:intention]).to include(reason: 'already_resolved')
    expect(actions).not_to include(item)
  end

  it 'rejects a partial scalar grade and a contradicted grade, then expires at the actual prediction horizon' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    claim = issue(id: 'one')
    confirm(claim, outcome: 'partial', actual: false, status: 400)
    expect(confirm(claim, outcome: 'correct', actual: false)[:prediction])
      .to include(reason: 'outcome_comparison_mismatch')
    expect(actions).to include(claim)
    now = Time.iso8601(claim.fetch(:expires_at)) + 1
    expect(actions).not_to include(claim)
    expect(confirm(claim, outcome: 'correct', actual: true)[:prediction]).to include(resolved: false, reason: 'expired')
  end

  it 'expires explicit claims at service restart while retaining the accepted observation' do
    claim = issue(id: 'one')
    expect(actions).not_to be_empty
    restart
    expect(actions).to be_empty
    expect(report[:observations]).to eq(1)
    expect(confirm(claim, outcome: 'correct', actual: true)[:prediction]).to include(reason: 'unmatched_outcome')
  end
end
