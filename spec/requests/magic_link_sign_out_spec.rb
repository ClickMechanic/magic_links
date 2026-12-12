# frozen_string_literal: true

require 'rails_helper'

# Scoped actions the magic link is allowed to authenticate, plus a page outside
# that scope. Sign-out is exercised both through Devise's sessions controller
# and through in-scope actions that call the same sign_out helpers an app would.
class BookingsController < ApplicationController
  before_action :authenticate_user!

  def show
    render plain: current_user.id.to_s
  end

  def edit
    render plain: current_user.id.to_s
  end

  def logout_scope
    sign_out(:user)
    head :no_content
  end

  def logout_all
    sign_out
    head :no_content
  end
end

class ProfilesController < ApplicationController
  before_action :authenticate_user!

  def show
    render plain: current_user.id.to_s
  end
end

RSpec.describe 'magic-link cookie after sign-out', type: :request do
  let(:action_scope) { { 'bookings' => %w[show edit logout_scope logout_all] } }
  let(:user) { create(:user) }
  let(:booking) { create(:booking, user: user) }
  let(:magic_link) do
    MagicLinks::UrlHelper.magic_link_for(user, :shared_device, booking_path(booking))
  end

  around do |example|
    previous_expiry = MagicLinks.magic_token_cookie_expiry
    MagicLinks.magic_token_cookie_expiry = 1.hour
    MagicLinks::Templates.send(:templates).clear
    MagicLinks.add_template(
      name: :shared_device,
      pattern: '/ml/:token',
      action_scope: action_scope,
      strength: :moderate
    )

    Rails.application.routes.draw do
      devise_for :users
      get '/profile', to: 'profiles#show'
      resources :bookings, only: %i[show edit] do
        member do
          delete :logout_scope
          delete :logout_all
        end
      end
    end

    example.run
  ensure
    MagicLinks.magic_token_cookie_expiry = previous_expiry
    MagicLinks::Templates.send(:templates).clear
    Rails.application.reload_routes!
  end

  it 'refuses an in-scope action when the browser has no magic-link cookie' do
    get booking_path(booking)

    expect_not_authenticated
  end

  it 'stops authenticating in-scope actions after Devise sign-out of a magic-link session' do
    open_magic_link

    get booking_path(booking)
    expect_authenticated_as(user)

    get edit_booking_path(booking)
    expect_authenticated_as(user)

    get profile_path
    expect_not_authenticated

    delete destroy_user_session_path

    get booking_path(booking)
    expect_not_authenticated

    get edit_booking_path(booking)
    expect_not_authenticated
  end

  it 'stops authenticating in-scope actions after Devise sign-out when a session and remember cookie were also present' do
    post user_session_path, params: {
      user: {
        email: user.email,
        password: user.password,
        remember_me: '1'
      }
    }
    expect(response).to have_http_status(:redirect)
    expect(cookies['remember_user_token']).to be_present

    get profile_path
    expect_authenticated_as(user)

    open_magic_link

    delete destroy_user_session_path
    expect(cookies['remember_user_token']).to be_blank

    get profile_path
    expect_not_authenticated

    get booking_path(booking)
    expect_not_authenticated

    get edit_booking_path(booking)
    expect_not_authenticated
  end

  it 'stops authenticating in-scope actions after an in-scope sign_out for the user scope' do
    open_magic_link

    get booking_path(booking)
    expect_authenticated_as(user)

    delete logout_scope_booking_path(booking)
    expect(response).to have_http_status(:no_content)

    get booking_path(booking)
    expect_not_authenticated

    get edit_booking_path(booking)
    expect_not_authenticated
  end

  it 'stops authenticating in-scope actions after an in-scope sign_out of every scope' do
    open_magic_link

    get edit_booking_path(booking)
    expect_authenticated_as(user)

    delete logout_all_booking_path(booking)
    expect(response).to have_http_status(:no_content)

    get booking_path(booking)
    expect_not_authenticated

    get edit_booking_path(booking)
    expect_not_authenticated
  end

  def open_magic_link
    get magic_link
    expect(response).to have_http_status(:redirect)
    expect(response.location).to end_with(booking_path(booking))
  end

  def expect_authenticated_as(account)
    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(account.id.to_s)
  end

  def expect_not_authenticated
    expect(response).to redirect_to(new_user_session_path)
  end
end
