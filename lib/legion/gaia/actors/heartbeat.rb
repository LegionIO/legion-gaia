# frozen_string_literal: true

module Legion
  module Gaia
    module Actors
      # Retain the constant for existing host diagnostics. There is no
      # constructor or timer here. Only lex-tick may start a heartbeat.
      module Heartbeat
      end
    end
  end
end
