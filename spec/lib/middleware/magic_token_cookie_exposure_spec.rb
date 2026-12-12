require 'rails_helper'

# Security properties for the magic-link bearer cookie.
#
# A user agent stores the Set-Cookie attributes and later builds the Cookie
# header using the rules in RFC 6265 (April 2011):
# - section 5.2: attribute names match case-insensitively; Secure and
#   HttpOnly are flags
# - section 5.3 steps 8 and 9: those flags become the secure-only-flag and
#   the http-only-flag, and are false when the attribute is absent
# - section 5.4: a stored cookie is sent on a request only when its
#   secure-only-flag is false or the request scheme is a secure protocol
#   (https). A non-HTTP API omits cookies whose http-only-flag is set.
#
# These examples fail while redemption leaves those flags unset, because a
# copy of the resulting Cookie header still signs in the linked account.
describe 'magic link redemption cookie exposure' do
  let(:action_scope) { { bookings: [:show] } }
  let(:magic_token) { create(:magic_token, action_scope: action_scope, target_path: '/bookings/1') }
  let(:pattern) { '/mlsec/:token' }
  let(:redemption_path) { pattern.sub(':token', magic_token.token) }
  # The booted application includes the engine's middleware order:
  # ActionDispatch::Cookies, then MagicLinks::Middleware::MagicTokenRedirect.
  let(:stack) { Rails.application }

  before do
    MagicLinks.add_template(
      name: :cookie_exposure,
      pattern: pattern,
      action_scope: action_scope,
      strength: :mild
    )
  end

  def redeem_over_https
    request = ActionDispatch::TestRequest.create(
      'HTTPS' => 'on',
      'rack.url_scheme' => 'https',
      'SERVER_PORT' => '443',
      'PATH_INFO' => redemption_path
    )

    status, headers, body = stack.call(request.env)
    body.close if body.respond_to?(:close)
    [status, headers]
  end

  def stored_cookies(headers)
    raw = headers['set-cookie'] || headers['Set-Cookie']
    Array(raw).flat_map { |header| header.to_s.split("\n") }.map do |header|
      pair, *attributes = header.split(';').map(&:strip)
      name, value = pair.split('=', 2)
      names = attributes.map { |attribute| attribute.split('=', 2).first.to_s }
      {
        name: name,
        value: value.to_s,
        secure_only: names.any? { |attribute| attribute.casecmp('secure').zero? },
        http_only: names.any? { |attribute| attribute.casecmp('httponly').zero? }
      }
    end
  end

  # RFC 6265 section 5.4 cookie-string for one request.
  def cookie_header_for(cookies, scheme:, http_api:)
    sent = cookies.select do |cookie|
      next false if cookie[:secure_only] && scheme != 'https'
      next false if cookie[:http_only] && !http_api

      true
    end
    return if sent.empty?

    sent.map { |cookie| "#{cookie[:name]}=#{cookie[:value]}" }.join('; ')
  end

  # Warden runs the strategy only when valid?, then _run! (warden 1.2.9 proxy.rb).
  def authenticate_with(cookie_header)
    request = ActionDispatch::TestRequest.create(
      'HTTP_COOKIE' => cookie_header.to_s,
      'HTTPS' => 'on',
      'rack.url_scheme' => 'https',
      'SERVER_PORT' => '443',
      'PATH_INFO' => '/bookings/1'
    )
    request.path_parameters = { controller: 'bookings', action: 'show' }

    strategy = MagicLinks::Strategies::MagicTokenAuthentication.new(request.env, :user)
    strategy._run! if strategy.valid?
    strategy
  end

  it 'does not let an HTTP observer replay the cookie as the linked account' do
    status, headers = redeem_over_https
    expect(status).to eq(302)
    expect(headers['location'] || headers['Location']).to eq(magic_token.target_path)

    cookies = stored_cookies(headers)
    expect(cookies).not_to be_empty

    observed = cookie_header_for(cookies, scheme: 'http', http_api: true)
    strategy = authenticate_with(observed)

    expect(strategy.successful?).to eq(false)
  end

  it 'does not let a non-HTTP API read a cookie that signs in the linked account' do
    _status, headers = redeem_over_https
    cookies = stored_cookies(headers)
    expect(cookies).not_to be_empty

    visible_to_script = cookie_header_for(cookies, scheme: 'https', http_api: false)
    strategy = authenticate_with(visible_to_script)

    expect(strategy.successful?).to eq(false)
  end
end
