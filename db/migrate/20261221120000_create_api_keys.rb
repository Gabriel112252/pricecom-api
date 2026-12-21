class CreateApiKeys < ActiveRecord::Migration[7.2]
  def change
    create_table :api_keys do |t|
      t.references :tenant, null: false, foreign_key: true
      # Optional pin to one store connection; nil = the tenant's single
      # TikTok connection (see Api::Devolucoes::V1::BaseController).
      t.references :channel_credential, foreign_key: true
      t.string :name, null: false
      # Only the SHA-256 of the key is stored; the raw value is shown once,
      # when the key is created (rake api_keys:create).
      t.string :token_digest, null: false
      t.string :token_prefix, null: false
      t.string :scopes, array: true, null: false, default: []
      t.datetime :last_used_at
      t.datetime :revoked_at

      t.timestamps
    end

    add_index :api_keys, :token_digest, unique: true
  end
end
