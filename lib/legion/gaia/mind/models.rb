# frozen_string_literal: true

require 'legion/data/local'
require 'legion/logging/helper'

# Load these models only after the local GAIA migrations have run. Each store
# binds its queries to its own connection, including after a database restart.
module Legion
  module Data
    module Model
      module Local
        module Gaia
          class Installation < Sequel::Model(Legion::Data::Local.connection).Model(:gaia_installation)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local
          end

          class Mind < Sequel::Model(Legion::Data::Local.connection).Model(:gaia_minds)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local
          end

          class Observation < Sequel::Model(Legion::Data::Local.connection).Model(:gaia_observations)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local
          end
        end
      end
    end
  end
end
