# Personal access tokens for API clients, in the manner of Laravel
# Sanctum: the plain token is shown once ("<id>|<secret>"); only its
# SHA-256 digest is stored. Tokens carry abilities and an optional expiry.
#
#   class User < ApplicationRecord
#     include Facet::HasApiTokens
#   end
#
#   token = user.create_token("cli", abilities: ["posts:read"])
#   token.plain_text_token      # give this to the client, once
#
#   class Api::PostsController < Facet::Controller
#     before_action :authenticate_token!
#     def index
#       head :forbidden unless token_can?("posts:read")
#       render json: Post.where(user_id: token_owner.id).as_json
#     end
#   end
require_relative "../crypto/digest"
require_relative "../crypto/secure_random"

module Facet
  class CreateFacetApiTokens < Migration
    def change
      create_table :api_tokens do |t|
        t.string :owner_type, null: false
        t.integer :owner_id, null: false
        t.string :name, null: false
        t.string :token_digest, null: false
        t.text :abilities
        t.datetime :last_used_at
        t.datetime :expires_at
        t.timestamps
      end
      add_index :api_tokens, [:owner_type, :owner_id]
    end
  end
  MIGRATIONS << CreateFacetApiTokens.new(0, "create api_tokens")

  class ApiToken < Record
    self.table_name = "api_tokens"

    def can?(ability)
      list = JSON.parse(read_attribute("abilities").to_s) rescue []
      list.include?("*") || list.include?(ability.to_s)
    end

    def expired?
      exp = read_attribute("expires_at")
      !exp.nil? && exp.to_s < Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    end

    def owner
      Record.model_class(read_attribute("owner_type").to_s).find(read_attribute("owner_id"))
    end
  end

  class NewAccessToken
    attr_reader :access_token, :plain_text_token

    def initialize(access_token, plain_text_token)
      @access_token = access_token
      @plain_text_token = plain_text_token
    end

    def as_json
      { token: @plain_text_token, name: @access_token.read_attribute("name") }
    end
  end

  module HasApiTokens
    def create_token(name, abilities: ["*"], expires_in: nil)
      secret = SecureRandom.hex(24)
      exp = expires_in ? (Time.now.utc + expires_in.to_i).strftime("%Y-%m-%d %H:%M:%S") : nil
      t = ApiToken.create(owner_type: self.class.name.to_s, owner_id: id, name: name.to_s,
                          token_digest: Digest::SHA256.hexdigest(secret), abilities: JSON.generate(abilities),
                          expires_at: exp)
      NewAccessToken.new(t, "#{t.id}|#{secret}")
    end

    def tokens
      ApiToken.where(owner_type: self.class.name.to_s, owner_id: id)
    end
  end

  class Controller
    # before_action :authenticate_token!  -> 401 JSON unless a valid
    # "Authorization: Bearer <id>|<secret>" token is presented.
    def authenticate_token!
      tok = facet_find_token
      if tok.nil?
        @response.headers["WWW-Authenticate"] = "Bearer"
        render json: { error: "Unauthenticated." }, status: :unauthorized
      else
        @current_token = tok
      end
    end

    def current_token
      @current_token
    end

    def token_owner
      o = @token_owner
      return o if o
      t = @current_token
      return nil if t.nil?
      o = t.owner
      @token_owner = o
      o
    end

    def token_can?(ability)
      t = @current_token
      !t.nil? && t.can?(ability)
    end

    def facet_find_token
      auth = request["authorization"].to_s
      return nil unless auth.start_with?("Bearer ")
      raw = auth[7..].to_s.strip
      bar = raw.index("|")
      return nil if bar.nil?
      id = raw[0, bar].to_i
      secret = raw[(bar + 1)..].to_s
      t = ApiToken.find_by(id: id)
      return nil if t.nil? || t.expired?
      return nil unless Facet.secure_compare(Digest::SHA256.hexdigest(secret), t.read_attribute("token_digest").to_s)
      last = t.read_attribute("last_used_at").to_s
      now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
      t.update(last_used_at: now) if last[0, 16] != now[0, 16] # at most once a minute
      t
    end
  end
end
