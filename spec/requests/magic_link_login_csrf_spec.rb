require 'rails_helper'

# Host page that records the account Devise authenticated for this request.
# Allowlisted actions in an application using this gem do the same with current_user.
class BookingsController < ApplicationController
  before_action :authenticate_user!

  def new
    head :ok
  end

  def create
    booking = Booking.create!(user: current_user, work_description: params[:work_description])
    render plain: booking.user_id.to_s, status: :created
  end
end

RSpec.describe 'magic link redemption login forgery', type: :request do
  include Warden::Test::Helpers

  let(:action_scope) { { 'bookings' => ['create'] } }
  let(:attacker) { create(:user) }
  let(:victim) { create(:user) }
  let(:submitted_details) { "victim-submission-#{SecureRandom.hex(8)}" }

  let(:cross_site_navigation) do
    {
      'Sec-Fetch-Site' => 'cross-site',
      'Sec-Fetch-Mode' => 'navigate',
      'Sec-Fetch-Dest' => 'document',
      'Sec-Fetch-User' => '?1'
    }
  end

  def magic_link_for(user)
    MagicLinks::UrlHelper.magic_link_for(user, :booking_access, '/bookings/new')
  end

  def attacker_copies
    Booking.where(user_id: attacker.id, work_description: submitted_details)
  end

  # Victim's browser stores every Set-Cookie from the redemption response and
  # sends it on a later same-site submission. SameSite=Lax (Rails 6.1+ default)
  # and an unset SameSite attribute both do that; the jar here does too.
  def submit_on_allowlisted_page
    post '/bookings', params: { work_description: submitted_details }, headers: { 'Sec-Fetch-Site' => 'same-origin' }
  end

  before do
    MagicLinks.add_template(
      name: :booking_access,
      pattern: '/bk/:token',
      action_scope: action_scope,
      strength: :mild
    )

    Rails.application.routes.draw do
      devise_for :users
      resources :bookings, only: [:new, :create]
    end
  end

  after do
    Warden.test_reset!
    Rails.application.reload_routes!
  end

  describe 'with no password session' do
    it 'does not keep a cross-site GET redemption as the account for a later allowlisted submission' do
      get magic_link_for(attacker), headers: cross_site_navigation

      expect { submit_on_allowlisted_page }.not_to change(attacker_copies, :count)
      expect(attacker_copies).to be_empty
    end

    it 'does not keep a cross-site POST redemption without a same-site confirmation as that account' do
      post magic_link_for(attacker), headers: cross_site_navigation.merge('Sec-Fetch-Mode' => 'cors')

      expect { submit_on_allowlisted_page }.not_to change(attacker_copies, :count)
      expect(attacker_copies).to be_empty
    end
  end

  describe 'when the browser already has a password session for a different account' do
    before do
      login_as(victim, scope: :user)
      get '/bookings/new'
    end

    it 'keeps the password account as the one that receives an allowlisted submission' do
      get magic_link_for(attacker), headers: cross_site_navigation
      submit_on_allowlisted_page

      expect(attacker_copies).to be_empty
      stored = Booking.find_by(work_description: submitted_details)
      expect(stored).to be_present
      expect(stored.user_id).to eq(victim.id)
    end
  end
end
