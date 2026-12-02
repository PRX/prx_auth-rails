require "test_helper"

module PrxAuth::Rails
  class SessionsControllerTest < ActionController::TestCase
    setup do
      @jwt_key = SessionsController::PRX_JWT_SESSION_KEY
      @nonce_session_key = SessionsController::ID_NONCE_SESSION_KEY
      @refresh_back_key = SessionsController::PRX_REFRESH_BACK_KEY
      @wildcard_key = SessionsController::WILDCARD_SESSION_KEY
      @token_params = {id_token: "idtok", access_token: "accesstok"}
      @stub_claims = {"nonce" => "123", "sub" => "1"}
      @stub_token = PrxAuth::Rails::Token.new(Rack::PrxAuth::TokenData.new)
    end

    test "new creates nonce" do
      nonce = session[@nonce_session_key]
      assert nonce.nil?

      get :new

      nonce = session[@nonce_session_key]
      assert nonce.match(/[a-zA-Z\d]{32}/)
      assert nonce.length == 32
    end

    test "new should should not overwrite the saved nonce" do
      get :new
      nonce1 = session[@nonce_session_key]

      get :new
      nonce2 = session[@nonce_session_key]
      assert nonce1 == nonce2
    end

    test "new includes scopes and accounts" do
      get :new
      assert response.code == "302"
      assert_includes response.location, "scope=openid"

      PrxAuth::Rails.configuration.prx_scope = "feeder:*"
      get :new
      assert response.code == "302"
      assert_includes response.location, "scope=openid+apps+feeder%3A%2A"

      session[@wildcard_key] = "true"
      get :new
      assert response.code == "302"
      assert_includes response.location, "scope=openid+apps+feeder%3A%2A"
      assert_includes response.location, "account=%2A"

      session[@wildcard_key] = "feeder:whatev"
      get :new
      assert response.code == "302"
      assert_includes response.location, "scope=openid+apps+feeder%3Awhatev"
    end

    test "create should validate a token and set the session variable" do
      session[@jwt_key] = nil
      @controller.stub(:validate_token, @stub_claims) do
        @controller.stub(:session_token, @stub_token) do
          session[@nonce_session_key] = "123"
          post :create, params: @token_params, format: :json
          assert session[@jwt_key] == "accesstok"
        end
      end
    end

    test "create should call test_nonce! if upon verification" do
      @controller.stub(:validate_token, {"nonce" => "not matching", "aud" => "1"}) do
        session[@nonce_session_key] = "nonce"
        post :create, params: @token_params, format: :json
        assert session[@nonce_session_key].nil?
      end
    end

    test "create should reset the nonce after consumed" do
      @controller.stub(:validate_token, @stub_claims) do
        @controller.stub(:session_token, @stub_token) do
          session[@nonce_session_key] = "123"
          post :create, params: @token_params, format: :json

          assert session[@nonce_session_key].nil?
          assert response.code == "302"
          assert response.headers["Location"].match?(/after-sign-in-path/)
        end
      end
    end

    test "redirects to a back-path after refresh" do
      @controller.stub(:validate_token, @stub_claims) do
        @controller.stub(:session_token, @stub_token) do
          session[@nonce_session_key] = "123"
          session[@refresh_back_key] = "/lets/go/here?okay"
          post :create, params: @token_params, format: :json

          # A trailing log of the 'last' page
          assert session[@refresh_back_key] == "/lets/go/here?okay"

          assert response.code == "302"
          assert response.headers["Location"].ends_with?("/lets/go/here?okay")
        end
      end
    end

    test "should respond with redirect to the auth error page / code if the nonce does not match" do
      @controller.stub(:validate_token, @stub_claims) do
        @token_params[:error] = "verification_failed"
        session[@nonce_session_key] = "nonce-does-not-match"
        post :create, params: @token_params, format: :json
        assert response.code == "302"
        assert response.headers["Location"].match(/auth_error\?error=verification_failed/)
      end
    end

    test "auth_error should return a formatted error message to the user" do
      get :auth_error, params: {error: "bad_things"}
      assert response.code == "200"
      assert response.body.match?(/Bad Things Error/)
    end

    test "auth_error should expect the error param" do
      assert_raises ActionController::ParameterMissing do
        get :auth_error, params: {}
      end
    end

    test "validates that the user id matches in both tokens" do
      @controller.stub(:id_claims, @stub_claims) do
        @controller.stub(:access_claims, @stub_claims.merge("sub" => "444")) do
          @token_params[:error] = "verification_failed"
          session[@nonce_session_key] = "123"
          post :create, params: @token_params, format: :json

          assert response.code == "302"
          assert response.headers["Location"].match?(/error=verification_failed/)
        end
      end
    end

    test "should clear the user token on sign out" do
      session[@jwt_key] = "some-token"
      post :destroy
      assert session[@jwt_key].nil?
    end

    test "should clear the user token and send to ID on logout" do
      session[@jwt_key] = "some-token"
      get :logout
      assert session[@jwt_key].nil?
      assert response.code == "302"
      assert_equal "//id.prx.test/session/sign_out", response.location
    end

    test "refreshes auth" do
      session[@jwt_key] = "some-token"
      get :refresh
      assert session[@jwt_key].nil?
      assert response.code == "302"
      assert_includes response.location, new_sessions_path
    end

    test "refreshes wildcard auth for admins" do
      @controller.stub(:current_user_admin?, true) do
        session[@jwt_key] = "some-token"
        get :refresh, params: {wildcard: true}
        assert session[@jwt_key].nil?
        assert session[@wildcard_key] = "true"
        assert response.code == "302"
        assert_includes response.location, new_sessions_path
      end
    end

    test "create signs in with cryptographically valid tokens" do
      key, cert = generate_key_and_cert
      stub_id_certs(cert)

      id_jwt = signed_jwt(valid_id_claims, key)
      access_jwt = signed_jwt(valid_access_claims, key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: id_jwt, access_token: access_jwt}

      assert_equal access_jwt, session[@jwt_key]
      assert_nil session[@nonce_session_key]
      assert_equal "302", response.code
      assert_match(/after-sign-in-path/, response.location)
      assert_requested(:get, "https://id.prx.test/api/v1/certs", times: 1)
    end

    test "create rejects tokens signed with an untrusted key" do
      _trusted_key, trusted_cert = generate_key_and_cert
      untrusted_key, _untrusted_cert = generate_key_and_cert
      stub_id_certs(trusted_cert)

      id_jwt = signed_jwt(valid_id_claims, untrusted_key)
      access_jwt = signed_jwt(valid_access_claims("aur" => {"*" => "test_app:read-private"}), untrusted_key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: id_jwt, access_token: access_jwt}

      assert_nil session[@jwt_key]
      assert_nil session[@nonce_session_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create rejects a forged access_token even with a valid id_token" do
      trusted_key, trusted_cert = generate_key_and_cert
      untrusted_key, _untrusted_cert = generate_key_and_cert
      stub_id_certs(trusted_cert)

      id_jwt = signed_jwt(valid_id_claims, trusted_key)
      forged_access_jwt = signed_jwt(valid_access_claims("aur" => {"*" => "test_app:read-private"}), untrusted_key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: id_jwt, access_token: forged_access_jwt}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create rejects unsigned alg none tokens" do
      _key, cert = generate_key_and_cert
      stub_id_certs(cert)

      unsigned_id_jwt = JSON::JWT.new(valid_id_claims).to_s
      unsigned_access_jwt = JSON::JWT.new(valid_access_claims).to_s

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: unsigned_id_jwt, access_token: unsigned_access_jwt}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create rejects tampered token payloads" do
      key, cert = generate_key_and_cert
      stub_id_certs(cert)

      id_jwt = signed_jwt(valid_id_claims, key)
      access_jwt = signed_jwt(valid_access_claims, key)

      header, _payload, sig = access_jwt.split(".")
      tampered_payload = Base64.urlsafe_encode64(
        valid_access_claims("aur" => {"*" => "test_app:read-private"}).to_json,
        padding: false
      )
      tampered_access_jwt = [header, tampered_payload, sig].join(".")

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: id_jwt, access_token: tampered_access_jwt}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create rejects expired tokens" do
      key, cert = generate_key_and_cert
      stub_id_certs(cert)

      issued_time = Time.now.to_i - 3600
      expired_time = Time.now.to_i - 120
      id_jwt = signed_jwt(valid_id_claims("iat" => issued_time, "exp" => expired_time), key)
      access_jwt = signed_jwt(valid_access_claims("iat" => issued_time, "exp" => expired_time), key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: id_jwt, access_token: access_jwt}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create rejects tokens with wrong issuer without fetching certs" do
      key, _cert = generate_key_and_cert

      id_jwt = signed_jwt(valid_id_claims("iss" => "evil.example.com"), key)
      access_jwt = signed_jwt(valid_access_claims("iss" => "evil.example.com"), key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: id_jwt, access_token: access_jwt}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
      assert_not_requested(:get, "https://id.prx.test/api/v1/certs")
    end

    test "create rejects requests without a session nonce without fetching certs" do
      key, _cert = generate_key_and_cert

      id_jwt = signed_jwt(valid_id_claims, key)
      access_jwt = signed_jwt(valid_access_claims, key)

      post :create, params: {id_token: id_jwt, access_token: access_jwt}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
      assert_not_requested(:get, "https://id.prx.test/api/v1/certs")
    end

    test "create rejects malformed token strings" do
      session[@nonce_session_key] = "123"
      post :create, params: {id_token: "not-a-jwt", access_token: "also-not-a-jwt"}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: "!!!.@@@.###", access_token: "a.b.c"}

      assert_nil session[@jwt_key]
      assert_equal "302", response.code
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create logs a warning when token decoding raises" do
      _key, cert = generate_key_and_cert
      stub_id_certs(cert)
      log = StringIO.new
      @controller.logger = ActiveSupport::Logger.new(log)

      header = Base64.urlsafe_encode64({"alg" => "ES256"}.to_json, padding: false)
      payload = Base64.urlsafe_encode64(valid_id_claims.to_json, padding: false)
      bad_sig_jwt = [header, payload, "abc"].join(".")

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: bad_sig_jwt, access_token: bad_sig_jwt}

      assert_match(/PrxAuth token validation failed: JSON::JWT::InvalidFormat/, log.string)
      assert_match(/auth_error\?error=unknown_error/, response.location)
    end

    test "create logs a warning when the token issuer does not match" do
      key, _cert = generate_key_and_cert
      log = StringIO.new
      @controller.logger = ActiveSupport::Logger.new(log)

      jwt = signed_jwt(valid_id_claims("iss" => "evil.example.com"), key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: jwt, access_token: jwt}

      assert_match(/PrxAuth token rejected: issuer mismatch/, log.string)
    end

    test "create logs a warning when the token signature is invalid" do
      _trusted_key, trusted_cert = generate_key_and_cert
      untrusted_key, _untrusted_cert = generate_key_and_cert
      stub_id_certs(trusted_cert)
      log = StringIO.new
      @controller.logger = ActiveSupport::Logger.new(log)

      jwt = signed_jwt(valid_id_claims, untrusted_key)

      session[@nonce_session_key] = "123"
      post :create, params: {id_token: jwt, access_token: jwt}

      assert_match(/PrxAuth token rejected: invalid signature or expired/, log.string)
    end

    private

    def generate_key_and_cert
      key = OpenSSL::PKey::EC.generate("prime256v1")
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = 1
      cert.subject = OpenSSL::X509::Name.parse("/CN=id.prx.test")
      cert.issuer = cert.subject
      cert.public_key = key
      cert.not_before = Time.now - 60
      cert.not_after = Time.now + 3600
      cert.sign(key, OpenSSL::Digest.new("SHA256"))
      [key, cert]
    end

    def stub_id_certs(cert)
      stub_request(:get, "https://id.prx.test/api/v1/certs")
        .to_return(status: 200, body: JSON.generate({"certificates" => {"key1" => cert.to_pem}}))
    end

    def signed_jwt(claims, key)
      JSON::JWT.new(claims).sign(key, :ES256).to_s
    end

    def valid_id_claims(overrides = {})
      {
        "iss" => "id.prx.test",
        "sub" => "1",
        "nonce" => "123",
        "iat" => Time.now.to_i,
        "exp" => Time.now.to_i + 3600
      }.merge(overrides)
    end

    def valid_access_claims(overrides = {})
      {
        "iss" => "id.prx.test",
        "sub" => "1",
        "aur" => {},
        "iat" => Time.now.to_i,
        "exp" => Time.now.to_i + 3600
      }.merge(overrides)
    end
  end
end
