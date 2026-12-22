# frozen_string_literal: true

require 'legion/logging/helper'

# Two ways to check a release. Each reads a different source of evidence.
# GAIA selects the direction and method. Only this example executes the local check.
module ReleaseChecks
  METHODS = %w[fixture_replay contract_diff].freeze
  DIRECTIONS = { 'upgrade' => %i[old new].freeze, 'rollback' => %i[new old].freeze }.freeze
  RELEASE = {
    old: { payload: { queue: 'jobs' }.freeze, fields: [:queue].freeze }.freeze,
    new: { payload: { queue_name: 'jobs' }.freeze, fields: [:queue_name].freeze }.freeze
  }.freeze

  class << self
    include Legion::Logging::Helper
  end

  module_function

  def missing(method:, required:, payload:, fields:, **)
    case method
    when 'fixture_replay'
      required.each { |key| payload.fetch(key) { return key } }
      nil
    when 'contract_diff'
      (required - fields).first
    else
      raise "Unexpected verification method #{method.inspect}"
    end
  end

  def check(focus:, method:, **)
    writer, reader = DIRECTIONS.fetch(focus)
    input = RELEASE.fetch(writer)
    missing(method: method, required: RELEASE.fetch(reader).fetch(:fields),
            payload: input.fetch(:payload), fields: input.fetch(:fields))
  end

  # In the last historical incident the reader failed on :retry. Either an
  # archived sample or the published contract was stale. Grade each prediction
  # against the observed incident, without supplying GAIA a preferred method.
  def cases(history:, **)
    stale = {
      'stale-contract' => { payload: { attempts: 3 }, fields: [:retry] },
      'stale-sample' => { payload: { retry: 3 }, fields: [:attempts] }
    }.fetch(history)
    [
      [nil, { required: [:priority], payload: { priority: 2 }, fields: [:priority] }],
      [:timeout, { required: [:timeout], payload: { ttl: 60 }, fields: [:ttl] }],
      [:retry, stale.merge(required: [:retry])]
    ]
  end

  def practice(identity:, history:, **)
    DIRECTIONS.each_key do |focus|
      cases(history: history).each_with_index do |(observed, inputs), index|
        METHODS.each do |method|
          predicted = missing(method: method, required: inputs.fetch(:required),
                              payload: inputs.fetch(:payload), fields: inputs.fetch(:fields))
          result = Legion::Gaia.record_method_outcome(
            identity: identity, task: 'release_review', focus: focus, method: method,
            success: predicted == observed, evidence_id: "#{focus}-#{index}-#{method}",
            source: 'verified', verified: true
          )
          raise "Check outcome refused: #{result[:reason]}" unless result[:recorded]
        end
      end
    end
  end

  def replay_receipt(identity:, **)
    result = Legion::Gaia.record_method_outcome(
      identity: identity, task: 'release_review', focus: 'upgrade', method: 'fixture_replay',
      evidence_id: 'upgrade-0-fixture_replay', success: true, source: 'verified', verified: true
    )
    raise 'A method outcome was learned twice' unless !result[:recorded] && result[:reason] == :duplicate
  end
end
