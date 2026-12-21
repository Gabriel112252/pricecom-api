# Machine-to-machine key for an external system, limited to named scopes.
#
# Deliberately separate from the JWT login and from User#mcp_api_key: a key
# here authenticates ONLY the controllers that check its scope (today
# Api::Devolucoes::V1::*), never the rest of the Pricecom API — those still
# require a user JWT, which this key is not.
#
# Only the SHA-256 digest is stored. Create/list/revoke with
# `rake api_keys:create|list|revoke` (lib/tasks/api_keys.rake).
class ApiKey < ApplicationRecord
  SCOPES = %w[devolucoes:read].freeze
  TOKEN_PREFIX = "pcd_".freeze
  LAST_USED_THROTTLE = 1.minute

  belongs_to :tenant
  belongs_to :channel_credential, optional: true

  validates :name, presence: true
  validates :token_digest, presence: true, uniqueness: true
  validates :token_prefix, presence: true
  validate :scopes_are_known
  validate :channel_credential_belongs_to_tenant

  scope :active, -> { where(revoked_at: nil) }

  # Returns [api_key, raw_token]. The raw token is never stored and can't be
  # recovered later — revoke and create a new key if it's lost.
  def self.generate!(tenant:, name:, scopes:, channel_credential: nil)
    raw = "#{TOKEN_PREFIX}#{SecureRandom.urlsafe_base64(32)}"
    key = create!(
      tenant: tenant,
      channel_credential: channel_credential,
      name: name,
      scopes: Array(scopes).map(&:to_s),
      token_digest: digest(raw),
      token_prefix: raw[0, 10]
    )
    [ key, raw ]
  end

  def self.digest(raw)
    OpenSSL::Digest::SHA256.hexdigest(raw.to_s)
  end

  def self.authenticate(raw)
    return nil if raw.blank?

    active.find_by(token_digest: digest(raw))
  end

  def allows?(scope)
    scopes.include?(scope.to_s)
  end

  def revoked?
    revoked_at.present?
  end

  def revoke!
    update!(revoked_at: Time.current) unless revoked?
  end

  def touch_last_used!
    return if last_used_at.present? && last_used_at > LAST_USED_THROTTLE.ago

    update_column(:last_used_at, Time.current)
  end

  private

  def scopes_are_known
    unknown = Array(scopes) - SCOPES
    errors.add(:scopes, "desconhecido(s): #{unknown.join(', ')}") if unknown.any?
    errors.add(:scopes, "não pode ficar vazio") if Array(scopes).empty?
  end

  def channel_credential_belongs_to_tenant
    return if channel_credential.nil? || channel_credential.tenant_id == tenant_id

    errors.add(:channel_credential, "não pertence a este tenant")
  end
end
