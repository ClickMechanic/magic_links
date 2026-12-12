require 'rails_helper'

# Spec for magic-link storage: the value in magic_links_magic_tokens.token must
# be a keyed digest of the bearer that was issued, and that column value must
# not be accepted by either redeem path. These examples fail while the column
# stores the raw bearer.
RSpec.describe 'magic link token storage' do
  let(:owner) { create(:user) }
  let(:other_user) { create(:user) }
  let(:target_path) { '/orders/1/tracking' }
  let(:action_scope) { { 'bookings' => ['show', 'edit'] } }
  let(:allowed_controller) { 'bookings' }
  let(:allowed_action) { 'show' }
  let(:rejected_action) { 'destroy' }

  def persisted_token(record)
    connection = MagicLinks::MagicToken.connection
    connection.select_value(
      "SELECT token FROM magic_links_magic_tokens WHERE id = #{connection.quote(record.id)}"
    )
  end

  def register_template(strength:, expiry:)
    suffix = "ml#{strength}#{expiry.nil? ? 'open' : 'exp'}#{SecureRandom.hex(4)}"
    name = suffix.to_sym
    pattern = "/#{suffix}/:token"
    MagicLinks.add_template(
      name: name,
      pattern: pattern,
      action_scope: action_scope,
      strength: strength,
      expiry: expiry
    )
    name
  end

  def issue_link(template_name, expiry = nil)
    MagicLinks::UrlHelper.magic_link_for(owner, template_name, target_path, expiry)
  end

  def issued_record
    MagicLinks::MagicToken.order(:id).last
  end

  def bearer_from(path)
    path.split('/').last
  end

  def replace_bearer(path, new_bearer)
    segments = path.split('/')
    segments[-1] = new_bearer
    segments.join('/')
  end

  def keyed_digest(raw_bearer)
    Devise.token_generator.digest(MagicLinks::MagicToken, :token, raw_bearer)
  end

  def strategy_for(cookie_value, controller, action)
    request = ActionDispatch::TestRequest.create
    request.path_parameters = { controller: controller, action: action }
    if cookie_value
      request.cookie_jar.encrypted[:user_magic_token] = cookie_value
    end
    MagicLinks::Strategies::MagicTokenAuthentication.new(request.env, :user)
  end

  def run_strategy(cookie_value, controller, action)
    strategy = strategy_for(cookie_value, controller, action)
    strategy.authenticate!
    strategy
  end

  # Visit the magic-link path the middleware actually handles, then authenticate
  # with the cookie that visit stored, which is what the following request does.
  def redeem_path(path, controller, action)
    middleware = MagicLinks::Middleware::MagicTokenRedirect.new(->(_env) { [200, {}, ['OK']] })
    request = ActionDispatch::TestRequest.create
    request.path = path
    _status, headers, _body = middleware.call(request.env)
    cookie = request.cookie_jar.encrypted[:user_magic_token]
    strategy = run_strategy(cookie, controller, action)
    { location: headers['Location'], cookie: cookie, strategy: strategy }
  end

  def expect_signed_in_as(strategy, user)
    expect(strategy.successful?).to be(true)
    expect(strategy.user.id).to eq(user.id)
  end

  def expect_not_signed_in(strategy)
    expect(strategy.successful?).to be(false)
    expect(strategy.user).to be_nil
  end

  RSpec::Matchers.define :be_keyed_digest_of do |raw_bearer|
    match do |stored|
      digest = Devise.token_generator.digest(MagicLinks::MagicToken, :token, raw_bearer)
      stored.is_a?(String) && stored != raw_bearer && stored == digest
    end

    failure_message do
      'expected the magic_links_magic_tokens.token column to be the keyed digest of the issued bearer'
    end
  end

  shared_examples 'a link whose database column is not a bearer credential' do |strength:, expiry:|
    let(:template_name) { register_template(strength: strength, expiry: expiry) }
    let(:link_path) { issue_link(template_name) }
    let(:issued_bearer) { bearer_from(link_path) }
    let(:stored_token) do
      link_path
      persisted_token(issued_record)
    end

    it 'persists only the keyed digest of the bearer sent in the link' do
      expect(stored_token).to be_keyed_digest_of(issued_bearer)
    end

    it 'still signs in the link owner for an allowed action when the issued bearer is presented' do
      result = redeem_path(link_path, allowed_controller, allowed_action)

      expect(result[:location]).to eq(target_path)
      expect_signed_in_as(result[:strategy], owner)
      expect(result[:strategy].user.id).not_to eq(other_user.id)

      direct = run_strategy(issued_bearer, allowed_controller, allowed_action)
      expect_signed_in_as(direct, owner)
    end

    it 'does not sign in from the issued bearer when the action is outside the token scope' do
      result = redeem_path(link_path, allowed_controller, rejected_action)
      expect_not_signed_in(result[:strategy])

      direct = run_strategy(issued_bearer, allowed_controller, rejected_action)
      expect_not_signed_in(direct)
    end

    it 'does not sign in the owner when the database column is presented as the link bearer' do
      attacked_path = replace_bearer(link_path, stored_token)
      result = redeem_path(attacked_path, allowed_controller, allowed_action)
      expect_not_signed_in(result[:strategy])

      direct = run_strategy(stored_token, allowed_controller, allowed_action)
      expect_not_signed_in(direct)
    end
  end

  describe 'links issued through MagicLinks::UrlHelper' do
    [nil, 1.week].each do |expiry|
      context "with #{expiry.nil? ? 'no expiry' : 'a future expiry'}" do
        %i[mild moderate strong].each do |strength|
          context "#{strength} strength" do
            include_examples 'a link whose database column is not a bearer credential',
                             strength: strength,
                             expiry: expiry
          end
        end
      end
    end

    it 'does not sign in from an expired issued bearer' do
      template_name = register_template(strength: :moderate, expiry: nil)
      link_path = issue_link(template_name)
      issued_record.update_columns(expires_at: Time.zone.now - 1.minute)
      issued_bearer = bearer_from(link_path)

      result = redeem_path(link_path, allowed_controller, allowed_action)
      expect_not_signed_in(result[:strategy])

      direct = run_strategy(issued_bearer, allowed_controller, allowed_action)
      expect_not_signed_in(direct)
    end

    it 'signs in from an unexpired issued bearer and not from its database column' do
      template_name = register_template(strength: :moderate, expiry: 2.days)
      link_path = issue_link(template_name)
      record = issued_record
      expect(record.expires_at).to be > Time.zone.now

      issued = bearer_from(link_path)
      stored = persisted_token(record)

      expect_signed_in_as(redeem_path(link_path, allowed_controller, allowed_action)[:strategy], owner)
      expect_not_signed_in(run_strategy(stored, allowed_controller, allowed_action))
      expect(stored).to be_keyed_digest_of(issued)
    end
  end

  describe 'tokens created without the url helper' do
    # MagicToken.for, .mild, .moderate, and .strong all persist through
    # generate_token. Callers that do not use the url helper still leave a row
    # whose column must not redeem.
    def create_token(factory, expiry)
      record = MagicLinks::MagicToken.public_send(
        factory,
        owner,
        target_path,
        action_scope
      )
      record.expire_in(expiry) if expiry
      record
    end

    %i[for mild moderate strong].each do |factory|
      [nil, 3.hours].each do |expiry|
        it "does not treat the #{factory} column as a bearer (#{expiry.nil? ? 'no expiry' : 'future expiry'})" do
          record = if factory == :for
                     MagicLinks::MagicToken.for(
                       authenticatable: owner,
                       target_path: target_path,
                       action_scope: action_scope,
                       strength: :moderate,
                       expiry: expiry
                     )
                   else
                     create_token(factory, expiry)
                   end

          stored = persisted_token(record)
          suffix = "direct#{factory}#{expiry.nil? ? 'open' : 'exp'}#{record.id}"
          MagicLinks.add_template(
            name: suffix.to_sym,
            pattern: "/#{suffix}/:token",
            action_scope: action_scope,
            strength: :moderate
          )
          path = "/#{suffix}/#{stored}"

          expect_not_signed_in(redeem_path(path, allowed_controller, allowed_action)[:strategy])
          expect_not_signed_in(run_strategy(stored, allowed_controller, allowed_action))
        end
      end
    end
  end

  describe 'absolute urls from magic_url_for' do
    it 'keeps the database column from redeeming the bearer embedded in the url' do
      template_name = register_template(strength: :mild, expiry: nil)
      url = MagicLinks::UrlHelper.magic_url_for(owner, template_name, target_path)
      path = URI.parse(url).path
      issued = bearer_from(path)
      stored = persisted_token(issued_record)

      expect(stored).to be_keyed_digest_of(issued)
      expect_signed_in_as(redeem_path(path, allowed_controller, allowed_action)[:strategy], owner)
      expect_not_signed_in(redeem_path(replace_bearer(path, stored), allowed_controller, allowed_action)[:strategy])
    end
  end
end
