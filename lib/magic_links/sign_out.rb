# frozen_string_literal: true
module MagicLinks
  module SignOut
    def self.clear_magic_token_cookies(cookies, scopes)
      Array(scopes).each { |scope| cookies.delete(MagicLinks.magic_token_cookie_key(scope)) }
    end

    # Warden's before_logout callbacks only run for scopes loaded in the current
    # request, so a logout of all scopes would miss a magic-token-only sign-in.
    module WardenProxy
      def logout(*scopes)
        MagicLinks::SignOut.clear_magic_token_cookies(cookies, scopes.empty? ? Devise.mappings.keys : scopes)
        super
      end
    end

    # Devise::SessionsController#destroy returns early, without calling
    # sign_out, when no user is stored in the session.
    module SessionsController
      extend ActiveSupport::Concern

      included do
        prepend_before_action :clear_magic_token_cookies, only: :destroy
      end

      private

      def clear_magic_token_cookies
        scopes = Devise.sign_out_all_scopes ? Devise.mappings.keys : resource_name
        MagicLinks::SignOut.clear_magic_token_cookies(cookies, scopes)
      end
    end
  end
end
