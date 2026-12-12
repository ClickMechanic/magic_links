# frozen_string_literal: true

require 'rails_helper'

# Probe controllers stand in for the host actions the README grants through a
# magic link (order tracking show/edit and the customer dashboard). They are
# not the code under test: authentication is the gem's Warden strategy, reached
# from authenticate_user! the same way a host controller reaches it.
module Orders
  class TrackingController < ApplicationController
    before_action :authenticate_user!

    def show
      render plain: current_user.id.to_s
    end

    def edit
      render plain: current_user.id.to_s
    end
  end
end

class CustomersController < ApplicationController
  before_action :authenticate_user!

  def dashboard
    render plain: current_user.id.to_s
  end
end

# A magic link is a bearer credential for the linked account. Changing that
# account's password must revoke links issued before the change, including
# links created with no expiry. Devise sessions and remember-me cookies in this
# dummy app are already bound to the password salt; these examples require the
# magic-link sign-in path to meet the same bar.
RSpec.describe 'magic link sign-in after a password change', type: :request do
  ORIGINAL_PASSWORD = 'original-password'
  REPLACEMENT_PASSWORD = 'replacement-password'

  SHOW_PATH = '/orders/12345/tracking'
  EDIT_PATH = '/orders/12345/tracking/edit'
  DASHBOARD_PATH = '/customers/dashboard'
  ALLOWED_PATHS = [SHOW_PATH, EDIT_PATH, DASHBOARD_PATH].freeze

  let(:user) do
    create(:user, password: ORIGINAL_PASSWORD, password_confirmation: ORIGINAL_PASSWORD)
  end

  before(:all) do
    Rails.application.routes.draw do
      devise_for :users
      get '/orders/:id/tracking', to: 'orders/tracking#show'
      get '/orders/:id/tracking/edit', to: 'orders/tracking#edit'
      get '/customers/dashboard', to: 'customers#dashboard'
    end
  end

  after(:all) do
    Rails.application.reload_routes!
  end

  before do
    MagicLinks::Templates.instance_variable_set(:@templates, {})
    ActionMailer::Base.deliveries.clear
  end

  after { travel_back }

  describe 'a link with no expiry' do
    let(:strength) { :mild }

    it 'still signs the linked account in long after it was issued' do
      link = issue_link(expiry: nil)
      travel 30.days

      expect(account_ids_for(link)).to eq(ALLOWED_PATHS.index_with { user.id })
    end

    it 'does not sign that account in after a Devise password reset' do
      link = issue_link(expiry: nil)
      prior_session = User.serialize_into_session(user)
      user.remember_me!
      prior_remember_cookie = User.serialize_into_cookie(user)

      travel 30.days
      expect(account_ids_for(link)).to eq(ALLOWED_PATHS.index_with { user.id })

      reset!
      reset_password_through_devise_email!(user)

      expect(User.serialize_from_session(*prior_session)).to be_nil
      expect(User.serialize_from_cookie(*prior_remember_cookie)).to be_nil

      # The password-reset response signs the owner in. Drop that session so the
      # next request has only the captured magic link, as the attacker's browser would.
      reset!
      expect(account_ids_for(link).values).to all be_nil
    end

    it 'does not honor a magic-link cookie that was issued before the password reset' do
      link = issue_link(expiry: nil)
      get link
      expect(response).to have_http_status(:redirect)
      get EDIT_PATH
      expect(authenticated_account_id).to eq(user.id)

      # Reset the password in a separate browser so this session keeps only the
      # cookie the magic link already set.
      open_session do |owner|
        reset_password_through_devise_email!(user, session: owner)
      end

      get EDIT_PATH
      expect(authenticated_account_id).to be_nil
      get SHOW_PATH
      expect(authenticated_account_id).to be_nil
      get DASHBOARD_PATH
      expect(authenticated_account_id).to be_nil
    end

    it 'does not sign that account in after the password hash is replaced on the account' do
      link = issue_link(expiry: nil)
      expect(account_ids_for(link)[EDIT_PATH]).to eq(user.id)

      user.update!(password: REPLACEMENT_PASSWORD, password_confirmation: REPLACEMENT_PASSWORD)
      expect(user.reload.valid_password?(ORIGINAL_PASSWORD)).to be false

      reset!
      expect(account_ids_for(link)[EDIT_PATH]).to be_nil
      expect(account_ids_for(link)[SHOW_PATH]).to be_nil
    end

    it 'does not sign that account in after the account password is updated' do
      link = issue_link(expiry: nil)
      expect(account_ids_for(link)).to eq(ALLOWED_PATHS.index_with { user.id })

      reset!
      update_password_through_registration!(user)

      reset!
      expect(account_ids_for(link).values).to all be_nil
    end
  end

  describe 'a link that has not reached its expiry' do
    %i[mild moderate strong].each do |token_strength|
      it "does not sign the linked account in after a password reset (#{token_strength})" do
        link = issue_link(strength: token_strength, expiry: 7.days)
        travel 1.day
        expect(account_ids_for(link)[EDIT_PATH]).to eq(user.id)

        reset!
        reset_password_through_devise_email!(user)

        reset!
        expect(account_ids_for(link)[EDIT_PATH]).to be_nil
        expect(account_ids_for(link)[SHOW_PATH]).to be_nil
      end
    end
  end

  def issue_link(strength: self.strength, expiry: nil)
    MagicLinks.add_template(
      name: :order_tracking,
      pattern: '/ot/:token',
      action_scope: {
        'orders/tracking' => %w[show edit],
        'customers' => 'dashboard'
      },
      strength: strength,
      expiry: expiry
    )
    MagicLinks::UrlHelper.magic_link_for(user, :order_tracking, SHOW_PATH, expiry)
  end

  # Opens the magic URL, then requests every allowlisted action with whatever
  # cookie that response stored. A refusal before the redirect, or a redirect
  # that does not establish a session, is an unauthenticated result.
  def account_ids_for(link)
    get link
    return unauthenticated_ids unless response.status.between?(300, 399)

    location = URI.parse(response.location.to_s).path
    return unauthenticated_ids if location == '/'

    ALLOWED_PATHS.index_with do |path|
      get path
      authenticated_account_id
    end
  end

  def unauthenticated_ids
    ALLOWED_PATHS.index_with { nil }
  end

  def authenticated_account_id
    return unless response.status == 200

    request.env['warden']&.user(:user)&.id if response.body == user.id.to_s
  end

  def reset_password_through_devise_email!(account, session: nil)
    session ||= self
    session.post user_password_path, params: { user: { email: account.email } }
    expect(session.response.status).to eq(302)
    expect(session.response.location).to end_with(new_user_session_path)

    message = ActionMailer::Base.deliveries.last
    href = Nokogiri::HTML(message.body.encoded).at('a')['href']
    reset_token = Rack::Utils.parse_query(URI.parse(href).query).fetch('reset_password_token')

    session.put user_password_path, params: {
      user: {
        reset_password_token: reset_token,
        password: REPLACEMENT_PASSWORD,
        password_confirmation: REPLACEMENT_PASSWORD
      }
    }
    expect(session.response.status).to eq(302)
    expect(account.reload.valid_password?(REPLACEMENT_PASSWORD)).to be true
    expect(account.valid_password?(ORIGINAL_PASSWORD)).to be false
  end

  def update_password_through_registration!(account)
    post user_session_path, params: {
      user: { email: account.email, password: ORIGINAL_PASSWORD }
    }
    expect(response).to have_http_status(:redirect)

    put user_registration_path, params: {
      user: {
        current_password: ORIGINAL_PASSWORD,
        password: REPLACEMENT_PASSWORD,
        password_confirmation: REPLACEMENT_PASSWORD
      }
    }
    expect(response).to have_http_status(:redirect)
    expect(account.reload.valid_password?(REPLACEMENT_PASSWORD)).to be true
    expect(account.valid_password?(ORIGINAL_PASSWORD)).to be false
  end
end
