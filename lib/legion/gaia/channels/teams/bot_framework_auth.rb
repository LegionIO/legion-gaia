# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'openssl'
require 'base64'
require 'timeout'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    module Channels
      module Teams
        module BotFrameworkAuth
          extend Legion::Logging::Helper

          OPENID_METADATA_URL = 'https://login.botframework.com/v1/.well-known/openidconfiguration'
          BOT_FRAMEWORK_ISSUER = 'https://api.botframework.com'
          EMULATOR_ISSUER = 'https://sts.windows.net/d6d49420-f39b-4df7-a1dc-d59a935871db/'

          module_function

          def validate_token(bearer = nil, app_id:, token: bearer, allow_emulator: false, **)
            return { valid: false, error: :missing_token } if token.nil? || token.empty?

            parts = token.split('.')
            return { valid: false, error: :malformed_jwt } unless parts.size == 3

            header = decode_jwt_segment(segment: parts[0])
            payload = decode_jwt_segment(segment: parts[1])

            return { valid: false, error: :decode_failed } unless header && payload

            validation = validate_claims(payload: payload, app_id: app_id, allow_emulator: allow_emulator)
            return validation unless validation[:valid]

            return { valid: false, error: :invalid_signature } unless signature_valid?(header: header, parts: parts)

            {
              valid: true,
              claims: payload,
              entra_oid: payload[:oid],
              app_id: payload[:appid] || payload[:azp],
              tenant_id: payload[:tid],
              service_url: payload[:serviceurl]
            }
          end

          def validate_claims(claims = nil, app_id:, payload: claims, allow_emulator: false, **)
            return check_expiry(payload: payload) unless token_time_valid?(payload: payload)
            return check_issuer(payload: payload) unless issuer_valid?(payload: payload, allow_emulator: allow_emulator)
            return { valid: false, error: :invalid_audience, audience: payload[:aud] } unless payload[:aud] == app_id

            { valid: true }
          end

          def extract_identity(event = nil, activity: event, **)
            from = activity['from'] || activity[:from] || {}
            channel_tenant = activity.dig('channelData', 'tenant', 'id') || activity.dig(:channelData, :tenant, :id)
            conversation_tenant = activity.dig('conversation', 'tenantId') || activity.dig(:conversation, :tenantId)
            return if channel_tenant && conversation_tenant && channel_tenant != conversation_tenant

            {
              aad_object_id: from['aadObjectId'] || from[:aadObjectId],
              user_id: from['id'] || from[:id],
              user_name: from['name'] || from[:name],
              tenant_id: channel_tenant || conversation_tenant
            }
          end

          def decode_jwt_segment(encoded = nil, segment: encoded, **)
            decoded = decode_base64url(segment: segment)
            return unless decoded

            data = Legion::JSON.load(decoded)
            data if data.is_a?(Hash)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'gaia.channels.teams.bot_framework_auth.decode_jwt_segment')
            nil
          end

          def signature_valid?(metadata = nil, segments = nil, header: metadata, parts: segments, **)
            return false unless header[:alg] == 'RS256'

            public_key = public_key_for(header: header)
            return false unless public_key

            signature = decode_base64url(segment: parts[2])
            return false unless signature

            signing_input = parts[0, 2].join('.')
            public_key.verify(OpenSSL::Digest.new('SHA256'), signature, signing_input)
          rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::OpenSSLError,
                 Net::ProtocolError, Net::HTTPBadResponse, Legion::JSON::ParseError, URI::InvalidURIError => e
            handle_exception(e, level: :warn, operation: 'gaia.channels.teams.bot_framework_auth.signature_valid')
            false
          end

          def public_key_for(metadata = nil, header: metadata, **)
            kid = header[:kid]
            return nil if kid.to_s.empty?

            key = jwks_keys.find { |candidate| candidate[:kid] == kid }
            return nil unless key

            certificate = Array(key[:x5c]).first
            return nil unless certificate

            OpenSSL::X509::Certificate.new(Base64.decode64(certificate)).public_key
          end

          def jwks_keys(**)
            jwks_mutex.synchronize do
              now = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              policy = Legion::Settings[:gaia][:channels][:teams]
              Legion::Gaia::Settings.validate_teams!(policy: policy)
              ttl = policy[:jwks_cache_ttl]
              cache = @jwks_cache
              return cache[:keys] if cache && cache[:expires_at] > now && now - cache[:fetched_at] < ttl

              metadata = fetch_json(url: OPENID_METADATA_URL)
              jwks_uri = metadata[:jwks_uri]
              keys = fetch_json(url: jwks_uri).fetch(:keys, [])
              @jwks_cache = ttl.positive? ? { keys: keys, fetched_at: now, expires_at: now + ttl } : nil
              keys
            end
          end

          def fetch_json(location = nil, url: location, **)
            uri = URI(url)
            response = Net::HTTP.get_response(uri)
            raise IOError, "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

            Legion::JSON.load(response.body)
          end

          def decode_base64url(encoded = nil, segment: encoded, **)
            remainder = segment.length % 4
            padded = remainder.zero? ? segment : segment + ('=' * (4 - remainder))
            Base64.urlsafe_decode64(padded)
          rescue ArgumentError => e
            # The Base64 decoder rejects malformed input from untrusted tokens.
            handle_exception(e, level: :warn, operation: 'gaia.channels.teams.bot_framework_auth.decode_base64url')
            nil
          end

          def token_time_valid?(claims = nil, payload: claims, **)
            now = Time.now.to_i
            return false if payload[:exp] && payload[:exp].to_i < now
            return false if payload[:nbf] && payload[:nbf].to_i > now + 300

            true
          end

          def check_expiry(claims = nil, payload: claims, **)
            now = Time.now.to_i
            return { valid: false, error: :token_expired } if payload[:exp] && payload[:exp].to_i < now

            { valid: false, error: :token_not_yet_valid }
          end

          def issuer_valid?(claims = nil, emulator = nil, payload: claims, allow_emulator: emulator, **)
            issuer = payload[:iss]
            valid_issuers = [BOT_FRAMEWORK_ISSUER]
            valid_issuers << EMULATOR_ISSUER if allow_emulator
            valid_issuers.any? { |valid_issuer| issuer_matches?(issuer: issuer, valid_issuer: valid_issuer) }
          end

          def check_issuer(claims = nil, _allow_emulator = nil, payload: claims, **)
            { valid: false, error: :invalid_issuer, issuer: payload[:iss] }
          end

          def issuer_matches?(actual = nil, expected = nil, issuer: actual, valid_issuer: expected, **)
            return false if issuer.to_s.empty?

            prefix = valid_issuer.end_with?('/') ? valid_issuer : "#{valid_issuer}/"
            issuer == valid_issuer || issuer.start_with?(prefix)
          end

          def jwks_mutex(**)
            @jwks_mutex ||= Mutex.new
          end
        end
      end
    end
  end
end
