# frozen_string_literal: true

require 'forwardable'
require 'legion/logging/helper'
require 'legion/gaia/bond_registry'

module Legion
  module Gaia
    # Persistence observes the same registry that ingress and advisory use.
    module BondTracker
      extend Legion::Logging::Helper
      extend SingleForwardable

      def_delegators Legion::Gaia::BondRegistry, :dirty?, :dirty_revision, :mark_clean!, :to_apollo_entries,
                     :from_apollo
    end
  end
end
