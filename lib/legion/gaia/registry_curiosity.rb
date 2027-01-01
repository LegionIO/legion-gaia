# frozen_string_literal: true

require 'legion/gaia/phase_wiring'
require 'legion/logging/helper'

module Legion
  module Gaia
    module RegistryCuriosity
      include Legion::Logging::Helper

      def curiosity_for(identity:, context_key:, generation: nil, **)
        scope = scope_for(identity: identity)
        runner = scope[:runners][:Curiosity_Curiosity]
        Legion::Gaia::PhaseWiring.curiosity_owner(runner: runner, identity: identity, context_key: context_key,
                                                  generation: generation, receivers: scope[:phase_state][:curiosity])
      end
    end
  end
end
