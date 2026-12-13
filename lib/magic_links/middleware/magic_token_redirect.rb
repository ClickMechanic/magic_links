require 'erb'
require 'digest'
require 'securerandom'

module MagicLinks
  module Middleware
    class MagicTokenRedirect
      CONFIRMATION_COOKIE = 'magic_links_confirmation'.freeze
      CONFIRMATION_PARAM = 'magic_links_confirmation'.freeze
      CONFIRMATION_TTL = 15 * 60

      def initialize(app)
        @app = app
      end

      def call(env)
        Handler.new(env).handle || app.call(env)
      end

      private

      attr_reader :app

      class Handler
        def initialize(env)
          @request = ActionDispatch::Request.new(env)
        end

        # Redemption is a two-step flow so that following a link (a GET that any site can trigger)
        # never signs the browser in. The auth cookie is only set by a same-origin POST that echoes
        # a nonce held in a SameSite=Strict cookie issued with the confirmation page.
        def handle
          return unless redirect_request?
          return root unless magic_token.present?
          return confirmation_page unless request.post?
          return confirmation_page(403) unless confirmed?

          cookies.delete(CONFIRMATION_COOKIE)
          if scope
            cookies.encrypted[magic_token_key] = {
              value: magic_token.token, expires: cookie_expiry, httponly: true, same_site: :lax
            }
          end
          respond_with_redirect magic_token.target_path
        end

        def root
          respond_with_redirect '/', 'to the home page (token not found)'
        end

        attr_reader :request

        def path
          request.path
        end

        def redirect_request?
          Templates.match?(path)
        end

        def magic_token
          return unless token

          @magic_token ||= MagicToken.find_by(token: token)
        end

        def token
          @token ||= Templates.token_for(path)
        end

        def scope
          magic_token&.scope
        end

        private

        def confirmed?
          same_origin_request? && valid_confirmation_nonce?
        end

        def same_origin_request?
          fetch_site = request.headers['Sec-Fetch-Site']
          return false if fetch_site.present? && fetch_site != 'same-origin'

          origin = request.headers['Origin']
          origin.blank? || origin == request.base_url
        end

        def valid_confirmation_nonce?
          stored = cookies.encrypted[CONFIRMATION_COOKIE]
          submitted = request.POST[CONFIRMATION_PARAM]
          return false unless stored.is_a?(Hash) && submitted.is_a?(String) && submitted.present?
          return false unless ActiveSupport::SecurityUtils.secure_compare(stored['token'].to_s, token_digest)

          ActiveSupport::SecurityUtils.secure_compare(stored['nonce'].to_s, submitted)
        end

        def token_digest
          Digest::SHA256.hexdigest(magic_token.token)
        end

        def confirmation_page(status = 200)
          nonce = SecureRandom.urlsafe_base64(32)
          cookies.encrypted[CONFIRMATION_COOKIE] = {
            value: {'token' => token_digest, 'nonce' => nonce},
            expires: Time.now + CONFIRMATION_TTL,
            httponly: true,
            same_site: :strict,
            path: path
          }
          action = ERB::Util.html_escape(path)
          body = <<~HTML
            <!DOCTYPE html>
            <html>
              <head><meta charset="utf-8"><meta name="robots" content="noindex"><title>Continue</title></head>
              <body>
                <form method="post" action="#{action}">
                  <input type="hidden" name="#{CONFIRMATION_PARAM}" value="#{ERB::Util.html_escape(nonce)}">
                  <button type="submit">Continue</button>
                </form>
              </body>
            </html>
          HTML
          headers = {
            'Content-Type' => 'text/html; charset=utf-8',
            'Cache-Control' => 'no-store',
            'X-Frame-Options' => 'DENY',
            'Content-Security-Policy' => "frame-ancestors 'none'",
            'Referrer-Policy' => 'no-referrer'
          }
          respond_with(status, headers, body)
        end

        def respond_with(status, headers, body)
          ActionDispatch::Response.new(status, headers, body).to_a
        end

        def respond_with_redirect(path, path_desc = '')
          body = %(You are being redirected <a href="#{path}">#{path_desc.present? ? path_desc : path}</a>)
          ActionDispatch::Response.new(302, {'Location' => path}, body).to_a
        end

        def magic_token_key
          "#{scope}_magic_token"
        end

        def cookies
          request.cookie_jar
        end

        def cookie_expiry
          MagicLinks.magic_token_cookie_expiry
        end
      end
    end
  end
end
