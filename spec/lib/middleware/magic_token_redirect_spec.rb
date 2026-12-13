require 'rails_helper'

describe MagicLinks::Middleware::MagicTokenRedirect do
  let(:app) { ->(env) { [200, {'Content-Type' => 'text/plain'}, ['OK']] } }
  let(:magic_token) { create :magic_token }
  let(:pattern) { "/#{('a'..'z').to_a.sample(2).join}/:token" }
  let(:path) { pattern.sub(':token', magic_token.token) }
  let(:request) { Rack::MockRequest.new(subject) }

  before { MagicLinks.add_template(name: :test, pattern: pattern, action_scope: magic_token.action_scope, strength: :mild) }

  subject { described_class.new(app) }

  context 'when the magic token is present' do
    # The middleware depends on ActionDispatch::Cookies middleware.
    # The following ensures the relevant `action_dispatch` env settings are in place
    # to support calls to ActionDispatch::Request
    let(:nonce) { 'placeholder-nonce' }
    let(:confirmation) { {'token' => Digest::SHA256.hexdigest(magic_token.token), 'nonce' => nonce} }
    let(:submitted_nonce) { nonce }
    let(:headers) { {'Sec-Fetch-Site' => 'same-origin'} }
    let(:request) do
      ActionDispatch::TestRequest.create.tap do |request|
        request.path = path
        request.request_method = 'POST'
        request.request_parameters = {'magic_links_confirmation' => submitted_nonce}
        headers.each { |name, value| request.headers[name] = value }
        request.cookie_jar.encrypted['magic_links_confirmation'] = {value: confirmation}
      end
    end

    it 'redirects to the target path' do
      response = Rack::MockResponse.new(*subject.call(request.env))
      expect(response.status).to eq 302
      expect(response.header['Location']).to eq magic_token.target_path
    end

    it 'sets the token as an encrypted cookie for the given scope' do
      # the cookie itself is written by ActionDispatch::Cookies middleware
      # which acts on the response after MagicTokenRedirect.
      # Therefore we need only test that our middleware sets the cookie via ActionDispatch
      Rack::MockResponse.new(*subject.call(request.env))
      expect(request.cookie_jar.encrypted[:user_magic_token]).to eq magic_token.token
    end

    context 'when cookie expiry is set' do
      let(:expiry) { 1.second }

      before { MagicLinks.magic_token_cookie_expiry = expiry }

      it 'overrides the cookie expiry' do
        Rack::MockResponse.new(*subject.call(request.env))
        expect(request.cookie_jar.encrypted[:user_magic_token]).to eq magic_token.token
        sleep(1)
        expect(request.cookie_jar.encrypted[:user_magic_token]).to be_nil
      end

      context 'to nil' do
        let(:expiry) { nil }

        it 'sets the token as an encrypted cookie for the given scope' do
          Rack::MockResponse.new(*subject.call(request.env))
          expect(request.cookie_jar.encrypted[:user_magic_token]).to eq magic_token.token
        end
      end
    end

    context 'when the authenticatable target no longer exists' do
      before { magic_token.magic_token_authenticatable.delete }

      it 'does not set a cookie' do
        Rack::MockResponse.new(*subject.call(request.env))
        expect(request.cookie_jar.encrypted[:user_magic_token]).to be_nil
      end
    end

    shared_examples 'an unconfirmed redemption' do |status|
      it 'renders the confirmation page without setting the token cookie' do
        response = Rack::MockResponse.new(*subject.call(request.env))
        expect(response.status).to eq status
        expect(response.header['Location']).to be_nil
        expect(response.header['X-Frame-Options']).to eq 'DENY'
        expect(response.body).to include(%(<form method="post" action="#{path}">))
        expect(request.cookie_jar.encrypted[:user_magic_token]).to be_nil
      end
    end

    %w[GET HEAD PUT PATCH DELETE].each do |method|
      context "when the link is requested with #{method}" do
        before { request.request_method = method }

        it_behaves_like 'an unconfirmed redemption', 200
      end
    end

    context 'when the confirmation nonce is missing' do
      let(:submitted_nonce) { nil }

      it_behaves_like 'an unconfirmed redemption', 403
    end

    context 'when the confirmation nonce does not match' do
      let(:submitted_nonce) { 'another-placeholder' }

      it_behaves_like 'an unconfirmed redemption', 403
    end

    context 'when the confirmation was issued for a different token' do
      let(:confirmation) { {'token' => Digest::SHA256.hexdigest('other'), 'nonce' => nonce} }

      it_behaves_like 'an unconfirmed redemption', 403
    end

    context 'when the confirmation is submitted cross-site' do
      let(:headers) { {'Sec-Fetch-Site' => 'cross-site'} }

      it_behaves_like 'an unconfirmed redemption', 403
    end

    context 'when the confirmation is submitted from another origin' do
      let(:headers) { {'Origin' => 'https://attacker.example'} }

      it_behaves_like 'an unconfirmed redemption', 403
    end

    context 'when the confirmation page is requested' do
      before { request.request_method = 'GET' }

      it 'issues a nonce cookie bound to the token and embeds the nonce in the form' do
        response = Rack::MockResponse.new(*subject.call(request.env))
        issued = request.cookie_jar.encrypted['magic_links_confirmation']
        expect(issued['token']).to eq Digest::SHA256.hexdigest(magic_token.token)
        expect(issued['nonce']).not_to eq nonce
        expect(response.body).to include(%(value="#{issued['nonce']}"))
      end
    end
  end

  context 'when path is not a magic token' do
    let(:path) { '/test/path' }

    it 'forwards to the next app' do
      response = request.get(path)
      expect(response.status).to eq 200
      expect(response.body).to eq 'OK'
    end
  end

  context 'when the corresponding magic token does not exist' do
    let(:path) { pattern.sub(':token', 'abcd1234') }

    it 'redirects to the home page' do
      response = request.get(path)
      expect(response.status).to eq 302
      expect(response.header['Location']).to eq '/'
    end
  end

  describe MagicLinks::Middleware::MagicTokenRedirect::Handler do
    let(:env) {
      {
        'PATH_INFO' => path
      }
    }
    let(:handler) { described_class.new(env) }

    subject { handler }

    describe 'path' do
      subject { handler.path }

      it 'matches the path' do
        expect(subject).to eq path
      end
    end

    describe 'token' do
      subject { handler.token }

      it 'matches the token given in the path' do
        expect(subject).to eq magic_token.token
      end

      context 'with an invalid path' do
        let(:path) { '/xyz/cdef1234'}

        it { is_expected.to be_nil }
      end
    end

    describe 'magic_token' do
      subject { handler.magic_token }

      it 'matches the token for the path' do
        expect(subject).to eq magic_token
      end

      context 'with an invalid token' do
        let(:path) { pattern.sub(':token', 'abcd1234') }

        it { is_expected.to be_nil }
      end
    end

    describe 'scope' do
      let(:user) { create :user }

      before do
        magic_token.magic_token_authenticatable = user
        magic_token.save!
      end

      it 'returns the sybmolized name of the authenticatable scope' do
        expect(subject.scope).to be :user
      end
    end
  end
end
