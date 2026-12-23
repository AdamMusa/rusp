class Account < ApplicationRecord
  has_secure_password
  has_secure_token :auth_token
  encrypts :ssn, deterministic: true
  serialize :preferences, coder: JSON
  store :settings, accessors: [:theme, :locale], coder: JSON
  attribute :price_cents, MoneyType.new
  attribute :plan, :string, default: "pro"
  attribute :remember_me, :boolean, default: false
  attribute :signup_source, :string, default: -> { "web" }
  enum :role, [:member, :admin], suffix: true, scopes: false
  enum :terms_version, { v1: "v1", v2: "v2" }, validate: true

  normalizes :nickname, with: ->(n) { n.squish.downcase }
  generates_token_for :email_confirmation, expires_in: 1.hour do
    email
  end

  validates :email, presence: true, format: { with: /\A[^@\s]+@[^@\s]+\z/ }
  validates :email, uniqueness: true, on: :create
  validates :terms, acceptance: true
  validates :nickname, length: { minimum: 3, maximum: 12 }, allow_blank: true
  validates :age, numericality: { only_integer: true, greater_than: 12, less_than: 130, odd: false }, allow_nil: true
  validates :ends_on, comparison: { greater_than: :starts_on }, if: -> { starts_on.present? && ends_on.present? }
  validates :plan, inclusion: { in: %w[free pro team] }
  validates :plan, exclusion: { in: %w[legacy] }
  validates_each :nickname do |record, attr, value|
    record.errors.add(attr, :invalid, message: "must not be admin") if value == "admin"
  end
  validates_with ExpiryValidator, field: :ends_on
  validate :not_example_email, on: :create

  after_initialize :note_init
  after_find :note_find

  INITS = []

  private

  def not_example_email
    errors.add(:email, :exclusion, message: "is an example address") if email.to_s.end_with?("@example.invalid")
  end

  def note_init
    INITS << (new_record? ? "new" : "loaded")
  end

  def note_find
    INITS << "found"
  end
end
