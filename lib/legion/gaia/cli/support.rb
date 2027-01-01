# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    module CLI
      module Support
        include Legion::Logging::Helper

        def formatter(**)
          @formatter ||= Legion::CLI::Output::Formatter.new(
            json: json_output?,
            color: !(options[:no_color] || parent_options&.[](:no_color))
          )
        end

        # Both explicit CLI entry points share the authenticated owner client.
        # A submission is an acknowledgment, never a completed review.
        def request_dream(out:, wait: false, history: false, **)
          timing = previous = nil
          if history
            raise Legion::CLI::Error, 'Choose either --history or --wait' if wait

            show_dream_history(out: out, data: owner_request(path: '/api/gaia/dream'))
            return true
          end
          if wait
            timing = dream_wait_settings
            previous = dream_progress[:last_attempt_at]
          end
          receipt = dream_receipt
          receipt[:review] = await_dream(previous: previous, **timing) if receipt[:requested] && wait
          show_dream(out: out, receipt: receipt)
          receipt[:status] != 'unavailable' && receipt.dig(:review, :last_outcome) != 'deferred'
        rescue Legion::CLI::Error => e
          handle_exception(e, level: :warn, operation: :dream_review)
          out.error(e.message)
          false
        end

        def dream_receipt(**)
          receipt = owner_request(path: '/api/gaia/dream', payload: {}, statuses: Legion::CLI::Gaia::DREAM_STATUSES)
          queued = receipt[:status] == 'queued'
          unless receipt[:requested] == queued && receipt[:reason].is_a?(String)
            raise Legion::CLI::Error,
                  'Invalid GAIA review acknowledgment'
          end

          dream_fields(data: receipt.slice(:requested, :status, :reason, :next_due_at))
        end

        def dream_progress(remaining: nil, **)
          report = owner_request(path: '/api/gaia/mind', remaining: remaining)
          activity = report[:activity]
          review = nil
          review = activity[:dream] if activity.is_a?(Hash)
          unless review.is_a?(Hash) && review.key?(:last_attempt_at)
            raise Legion::CLI::Error,
                  'GAIA did not report review progress'
          end

          dream_fields(data: review.slice(:last_attempt_at, :last_outcome, :status, :reason, :next_due_at))
        end

        private

        def show_dream_history(out:, data:, **)
          rows = data[:entries]
          valid = data[:available] == true && rows.is_a?(Array) && data[:reviews].is_a?(Integer) &&
                  data[:reviews] >= rows.size
          raise Legion::CLI::Error, 'Invalid GAIA dream history' unless valid

          entries = rows.map { |entry| dream_history_entry(entry: entry) }
          return out.json({ data: data.slice(:available, :reviews).merge(entries: entries) }) if out.json_mode
          return out.info('No retained dream narration for this context.') if entries.empty?

          entries.each do |entry|
            out.header([entry[:recorded_at], entry[:source], entry[:disposition]].join(' · '))
            out.info(terminal_text(value: entry[:narrative], multiline: true))
          end
        end

        def dream_history_entry(entry:, **)
          valid = entry.is_a?(Hash) && entry[:recorded_at].is_a?(String) && %w[llm
                                                                               mechanical].include?(entry[:source]) &&
                  %w[reviewed proposed].include?(entry[:disposition]) && entry[:categories].is_a?(Array) &&
                  entry[:categories].all? { |field| field.is_a?(String) && field.match?(/\A[a-z_]+\z/) } &&
                  entry[:narrative].is_a?(String) && !entry[:narrative].strip.empty?
          raise Legion::CLI::Error, 'Invalid GAIA dream entry' unless valid

          labels = dream_fields(data: entry.slice(:recorded_at, :source, :disposition))
          labels.merge(entry.slice(:categories, :narrative))
        end

        # The chat tool may relay labels and UTC timestamps, never journal
        # prose, an internal operation ID or another part of the owner report.
        def dream_fields(data:, **)
          data.each do |field, value|
            next if field == :requested || value.nil?

            pattern = field.to_s.end_with?('_at') ? /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z\z/ : /\A[a-z_]{1,48}\z/
            raise Legion::CLI::Error, 'Invalid GAIA review status' unless value.is_a?(String) && pattern.match?(value)
          end
        end

        def dream_wait_settings(**)
          require 'legion/gaia/settings'
          policy = Legion::Settings[:gaia][:channels][:cli]
          Legion::Gaia::Settings.validate_cli!(policy: policy)
          { timeout: policy[:review_wait_timeout].to_f, interval: policy[:review_poll_interval].to_f }
        rescue ArgumentError => e
          raise Legion::CLI::Error, e.message, cause: nil
        end

        def await_dream(previous:, timeout:, interval:, **)
          deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout
          while (remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)).positive?
            review = dream_progress(remaining: remaining)
            remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            break unless remaining.positive?

            # Queue admission may advance the deferral clock before narration.
            active = review[:status] == 'running' || %w[queued narrating].include?(review[:reason])
            newer = review[:last_attempt_at].to_s > previous.to_s
            return review if !active && newer && %w[reviewed proposed deferred].include?(review[:last_outcome])

            sleep([interval, remaining].min)
          end
          raise Legion::CLI::Error, 'Review was queued, but no new attempt was confirmed. Check legion gaia mind.'
        end

        def show_dream(out:, receipt:, **)
          return out.json({ data: receipt }) if out.json_mode

          if receipt[:review]
            result = activity_text(item: receipt[:review], fields: %i[last_outcome last_attempt_at])
            out.info("Latest dream review · #{result}")
          elsif receipt[:requested]
            out.info('Dream review queued. Check legion gaia mind for the result.')
          else
            message = activity_text(item: receipt, fields: %i[status reason next_due_at])
            if receipt[:status] == 'unavailable'
              out.error("Dream review · #{message}")
            else
              out.info("Dream review · #{message}")
            end
          end
        end

        def terminal_text(value:, multiline: false, **)
          value.to_s.gsub(/[[:cntrl:]\u202a-\u202e\u2066-\u2069]/) { |ch| multiline && ch == "\n" ? ch : ' ' }
        end

        def api_get(path)
          prepare_output
          return owner_request(path: path) if options[:identity_token_file] || options[:project]

          http = Net::HTTP.new(options[:host], options[:port])
          http.use_ssl = true if options[:tls]
          http.open_timeout = 3
          http.read_timeout = 5
          response = http.get(path)
          parsed   = Legion::JSON.load(response.body)
          parsed.is_a?(Hash) ? (parsed[:data] || parsed) : nil
        rescue Legion::CLI::Error => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA command rejected') do |failure|
            handle_exception(failure, level: :warn, operation: :gaia_command, error_class: failure.error_class)
          end
          formatter.error(e.message)
          raise SystemExit, 1, cause: nil
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, SocketError,
               Legion::JSON::ParseError => e
          Legion::Exception::PrivateError.isolate(error: e, message: 'GAIA API unavailable') do |failure|
            handle_exception(failure, level: :warn, operation: :gaia_api_read, error_class: failure.error_class)
          end
          nil
        end

        def show_not_running(out)
          if json_output?
            out.json({ started: false, error: 'daemon not running' })
          else
            out.header('GAIA Status')
            out.warn('Legion daemon not running (connection refused)')
          end
        end

        def show_status(out, data)
          out.header('GAIA Status')
          details = {
            'Mode' => (data[:mode] || 'unknown').to_s,
            'Started' => data[:started].to_s,
            'Buffer' => (data[:buffer_depth] || 0).to_s,
            'Sessions' => (data[:sessions] || 0).to_s,
            'Extensions' => "#{data[:extensions_loaded]}/#{data[:extensions_total]} loaded",
            'Phases' => "#{data[:wired_phases]} wired"
          }
          out.detail(details)

          channels_list = data[:active_channels] || []
          out.spacer
          out.header("Active Channels (#{channels_list.size})")
          channels_list.each { |ch| puts "  #{ch}" }

          phases = data[:phase_list] || []
          return if phases.empty?

          out.spacer
          out.header("Wired Phases (#{phases.size})")
          puts "  #{phases.join(', ')}"
        end
      end
    end
  end
end
