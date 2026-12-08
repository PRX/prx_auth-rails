# frozen_string_literal: true

module PrxAuth::Rails
  class SessionsController < ApplicationController
    skip_before_action :authenticate!, raise: false

    before_action :set_nonce!, only: [:new, :show]

    ID_NONCE_SESSION_KEY = "id_prx_openid_nonce"
    WILDCARD_SESSION_KEY = "prx.auth.wildcard"
    DEFAULT_SCOPES = "openid apps"

    def new
      config = PrxAuth::Rails.configuration

      id_auth_params = {
        client_id: config.prx_client_id,
        nonce: fetch_nonce,
        response_type: "id_token token",
        scope: "#{DEFAULT_SCOPES} #{session_scopes}".strip,
        account: session_wildcard,
        prompt: "necessary"
      }.compact

      url = "//" + config.id_host + "/authorize?" + id_auth_params.to_query

      redirect_to url, allow_other_host: true
    end

    def show
    end

    def access_error
    end

    def auth_error
      @auth_error_message = params.require(:error)
    end

    def create
      valid_and_matching = valid_nonce? && users_match?
      clear_nonce!

      if valid_and_matching
        sign_in_user(access_token)
        redirect_to after_sign_in_path_for(current_user)
      else
        session.delete(WILDCARD_SESSION_KEY)
        redirect_to auth_error_sessions_path(error: params[:error] || "unknown_error")
      end
    end

    def destroy
      sign_out_user
      redirect_to after_sign_out_path, allow_other_host: true
    end

    def logout
      sign_out_user
      redirect_to "//#{id_host}/session/sign_out", allow_other_host: true
    end

    def refresh
      wildcard = params[:wildcard] if current_user_admin?
      sign_out_user
      session[WILDCARD_SESSION_KEY] = wildcard

      set_after_sign_in_path(request.referer.presence || "/")
      redirect_to new_sessions_path
    end

    private

    def after_sign_in_path_for(_)
      back_path = after_sign_in_user_redirect
      if back_path.present?
        back_path
      elsif defined?(super)
        super
      else
        "/"
      end
    end

    def after_sign_out_path
      return super if defined?(super)

      "https://#{id_host}/session/sign_out"
    end

    def id_token
      params.require("id_token")
    end

    def access_token
      params.require("access_token")
    end

    def id_claims
      @id_claims ||= validate_token(id_token)
    end

    def access_claims
      @access_claims ||= validate_token(access_token)
    end

    def clear_nonce!
      session.delete(ID_NONCE_SESSION_KEY)
    end

    def set_nonce!
      session[ID_NONCE_SESSION_KEY] ||= SecureRandom.hex
    end

    def fetch_nonce
      session[ID_NONCE_SESSION_KEY]
    end

    def valid_nonce?
      fetch_nonce.present? && id_claims["nonce"] == fetch_nonce
    end

    def users_match?
      id_claims["sub"].present? && id_claims["sub"] == access_claims["sub"]
    end

    def validate_token(token)
      @prx_auth_cert ||= Rack::PrxAuth::Certificate.new("https://#{id_host}/api/v1/certs")
      auth_validator = Rack::PrxAuth::AuthValidator.new(token, @prx_auth_cert, id_host)
      issuer_matches = auth_validator.token_issuer_matches?
      if issuer_matches && auth_validator.valid?
        auth_validator.claims.with_indifferent_access
      else
        reason = issuer_matches ? "invalid signature or expired" : "issuer mismatch"
        logger.warn("PrxAuth token rejected: #{reason}")
        {}.with_indifferent_access
      end
    rescue JSON::JWT::Exception, JSON::ParserError, ArgumentError => e
      logger.warn("PrxAuth token validation failed: #{e.class}: #{e.message}")
      {}.with_indifferent_access
    end

    def id_host
      PrxAuth::Rails.configuration.id_host
    end

    def session_scopes
      if ["true", "1", ""].include?(session[WILDCARD_SESSION_KEY].to_s)
        PrxAuth::Rails.configuration.prx_scope
      elsif session[WILDCARD_SESSION_KEY] == "readonly"
        "read-private"
      else
        session[WILDCARD_SESSION_KEY]
      end
    end

    def session_wildcard
      "*" if session[WILDCARD_SESSION_KEY]
    end
  end
end
