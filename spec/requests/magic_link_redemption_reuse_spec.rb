require 'rails_helper'

# Probe controllers stand in for a host app's allowlisted actions. They render
# the signed-in account only after Devise's authenticate_user! filter, which
# runs the magic-token Warden strategy installed by the engine.
module MagicLinkRedemptionProbe
  class BookingsController < ApplicationController
    before_action :authenticate_user!

    def show
      render plain: MagicLinkRedemptionProbe.marker(current_user)
    end

    def update
      render plain: MagicLinkRedemptionProbe.marker(current_user)
    end
  end

  class CustomersController < ApplicationController
    before_action :authenticate_user!

    def dashboard
      render plain: MagicLinkRedemptionProbe.marker(current_user)
    end
  end

  class MechanicsController < ApplicationController
    before_action :authenticate_user!

    def show
      render plain: MagicLinkRedemptionProbe.marker(current_user)
    end
  end

  def self.marker(user)
    "signed-in-user-#{user.id}"
  end
end

RSpec.describe 'magic link redemption', type: :request do
  let(:user) { create(:user) }
  let(:other_user) { create(:user) }
  let(:action_scope) do
    {
      'magic_link_redemption_probe/bookings' => %w[show update],
      'magic_link_redemption_probe/customers' => %w[dashboard]
    }
  end
  let(:show_path) { "/bookings/#{user.id}" }
  let(:allowlisted_requests) do
    [
      [:get, show_path],
      [:patch, show_path],
      [:get, '/customers/dashboard']
    ]
  end

  around do |example|
    previous_expiry = MagicLinks.magic_token_cookie_expiry
    MagicLinks.magic_token_cookie_expiry = 1.hour
    example.run
  ensure
    MagicLinks.magic_token_cookie_expiry = previous_expiry
  end

  before do
    MagicLinks.add_template(
      name: :account_access,
      pattern: '/access/:token',
      action_scope: action_scope,
      strength: :strong
    )

    Rails.application.routes.draw do
      devise_for :users
      get '/bookings/:id', to: 'magic_link_redemption_probe/bookings#show'
      patch '/bookings/:id', to: 'magic_link_redemption_probe/bookings#update'
      get '/customers/dashboard', to: 'magic_link_redemption_probe/customers#dashboard'
      get '/mechanics/:id', to: 'magic_link_redemption_probe/mechanics#show'
    end
  end

  after do
    Rails.application.reload_routes!
  end

  describe 'a link created without an expiry' do
    %i[mild moderate strong].each do |strength|
      it "does not sign the link's user in again when the same URL is presented after redemption (#{strength})" do
        link = issued_link(strength: strength)

        recipient = open_session
        redeem(recipient, link)
        expect_allowlisted_access(recipient, user)
        expect_no_access(recipient, :get, "/mechanics/#{user.id}", user)

        attacker = open_session
        redeem(attacker, link)
        expect_no_allowlisted_access(attacker, user)
      end
    end

    it "does not sign the link's user in again when the URL is replayed after the sign-in cookie lifetime" do
      link = issued_link(strength: :moderate)

      browser = open_session
      redeem(browser, link)
      expect_allowlisted_access(browser, user)

      travel_to(Time.zone.now + MagicLinks.magic_token_cookie_expiry + 1.minute) do
        expect_no_allowlisted_access(browser, user)

        redeem(browser, link)
        expect_no_allowlisted_access(browser, user)
      end
    end

    it "does not sign the link's user in again when the URL is replayed after the recipient signs out" do
      link = issued_link(strength: :moderate)

      recipient = open_session
      redeem(recipient, link)
      expect_allowlisted_access(recipient, user)
      recipient.delete('/users/sign_out')

      attacker = open_session
      redeem(attacker, link)
      expect_no_allowlisted_access(attacker, user)
    end
  end

  describe 'a link whose token expiry outlives the sign-in cookie' do
    it "does not sign the link's user in again when the URL is replayed after the cookie lifetime" do
      link = MagicLinks::UrlHelper.magic_link_for(user, :account_access, show_path, 1.week)

      browser = open_session
      redeem(browser, link)
      expect_allowlisted_access(browser, user)

      travel_to(Time.zone.now + MagicLinks.magic_token_cookie_expiry + 1.minute) do
        attacker = open_session
        redeem(attacker, link)
        expect_no_allowlisted_access(attacker, user)
      end
    end
  end

  def issued_link(strength:)
    token = MagicLinks::MagicToken.for(
      authenticatable: user,
      target_path: show_path,
      action_scope: action_scope,
      strength: strength
    )
    "/access/#{token.token}"
  end

  def redeem(session, link)
    session.get(link)
  end

  def expect_allowlisted_access(session, account)
    aggregate_failures 'allowlisted actions authenticate as the link user' do
      allowlisted_requests.each do |verb, path|
        session.public_send(verb, path)
        expect(session.response).to have_http_status(:ok)
        expect(session.response.body).to eq(MagicLinkRedemptionProbe.marker(account))
        expect(session.response.body).not_to eq(MagicLinkRedemptionProbe.marker(other_user))
      end
    end
  end

  def expect_no_allowlisted_access(session, account)
    aggregate_failures 'allowlisted actions do not authenticate as the link user' do
      allowlisted_requests.each do |verb, path|
        expect_no_access(session, verb, path, account)
      end
    end
  end

  def expect_no_access(session, verb, path, account)
    session.public_send(verb, path)
    expect(session.response).not_to have_http_status(:ok)
    expect(session.response.body.to_s).not_to include(MagicLinkRedemptionProbe.marker(account))
  end
end
