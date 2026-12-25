# once-campfire's schema (db/schema.rb at 90b3300, version 2025_12_12_154340),
# table for table and column for column, so this app and the original app (and
# its ports) open each other's databases. The version is the original app's latest: on a
# database the original app made, this migration is already "run"; on a fresh one it
# creates everything and records every one of its versions, so the original app sees it as
# up to date too.
class CreateCampfire < ActiveRecord::Migration[8.0]
  def change
    create_table :accounts do |t|
      t.datetime :created_at, null: false
      t.text :custom_styles
      t.string :join_code, null: false
      t.string :name, null: false
      t.json :settings
      t.integer :singleton_guard, default: 0, null: false
      t.datetime :updated_at, null: false
    end
    add_index :accounts, :singleton_guard, unique: true

    create_table :action_text_rich_texts do |t|
      t.text :body
      t.datetime :created_at, null: false
      t.string :name, null: false
      t.bigint :record_id, null: false
      t.string :record_type, null: false
      t.datetime :updated_at, null: false
    end
    add_index :action_text_rich_texts, [:record_type, :record_id, :name], unique: true, name: "index_action_text_rich_texts_uniqueness"

    create_table :active_storage_blobs do |t|
      t.bigint :byte_size, null: false
      t.string :checksum
      t.string :content_type
      t.datetime :created_at, null: false
      t.string :filename, null: false
      t.string :key, null: false
      t.text :metadata
      t.string :service_name, null: false
    end
    add_index :active_storage_blobs, :key, unique: true

    create_table :active_storage_attachments do |t|
      t.bigint :blob_id, null: false
      t.datetime :created_at, null: false
      t.string :name, null: false
      t.bigint :record_id, null: false
      t.string :record_type, null: false
    end
    add_index :active_storage_attachments, :blob_id
    add_index :active_storage_attachments, [:record_type, :record_id, :name, :blob_id], unique: true, name: "index_active_storage_attachments_uniqueness"

    create_table :active_storage_variant_records do |t|
      t.bigint :blob_id, null: false
      t.string :variation_digest, null: false
    end
    add_index :active_storage_variant_records, [:blob_id, :variation_digest], unique: true, name: "index_active_storage_variant_records_uniqueness"

    create_table :bans do |t|
      t.datetime :created_at, null: false
      t.string :ip_address, null: false
      t.datetime :updated_at, null: false
      t.integer :user_id, null: false
    end
    add_index :bans, :ip_address
    add_index :bans, :user_id

    create_table :boosts do |t|
      t.integer :booster_id, null: false
      t.string :content, limit: 16, null: false
      t.datetime :created_at, null: false
      t.integer :message_id, null: false
      t.datetime :updated_at, null: false
    end
    add_index :boosts, :booster_id
    add_index :boosts, :message_id

    create_table :memberships do |t|
      t.datetime :connected_at
      t.integer :connections, default: 0, null: false
      t.datetime :created_at, null: false
      t.string :involvement, default: "mentions"
      t.integer :room_id, null: false
      t.datetime :unread_at
      t.datetime :updated_at, null: false
      t.integer :user_id, null: false
    end
    add_index :memberships, [:room_id, :created_at]
    add_index :memberships, [:room_id, :user_id], unique: true
    add_index :memberships, :room_id
    add_index :memberships, :user_id

    create_table :messages do |t|
      t.string :client_message_id, null: false
      t.datetime :created_at, null: false
      t.integer :creator_id, null: false
      t.integer :room_id, null: false
      t.datetime :updated_at, null: false
    end
    add_index :messages, :creator_id
    add_index :messages, [:room_id, :created_at]
    add_index :messages, [:room_id, :updated_at]
    add_index :messages, :room_id

    create_table :push_subscriptions do |t|
      t.string :auth_key
      t.datetime :created_at, null: false
      t.string :endpoint
      t.string :p256dh_key
      t.datetime :updated_at, null: false
      t.string :user_agent
      t.integer :user_id, null: false
    end
    add_index :push_subscriptions, [:endpoint, :p256dh_key, :auth_key], name: "idx_on_endpoint_p256dh_key_auth_key_7553014576"
    add_index :push_subscriptions, :user_id

    create_table :rooms do |t|
      t.datetime :created_at, null: false
      t.bigint :creator_id, null: false
      t.string :name
      t.string :type, null: false
      t.datetime :updated_at, null: false
    end

    create_table :searches do |t|
      t.datetime :created_at, null: false
      t.string :query, null: false
      t.datetime :updated_at, null: false
      t.integer :user_id, null: false
    end
    add_index :searches, :user_id

    create_table :sessions do |t|
      t.datetime :created_at, null: false
      t.string :ip_address
      t.datetime :last_active_at, null: false
      t.string :token, null: false
      t.datetime :updated_at, null: false
      t.string :user_agent
      t.integer :user_id, null: false
    end
    add_index :sessions, :token, unique: true
    add_index :sessions, :user_id

    create_table :users do |t|
      t.text :bio
      t.string :bot_token
      t.datetime :created_at, null: false
      t.string :email_address
      t.string :name, null: false
      t.string :password_digest
      t.integer :role, default: 0, null: false
      t.integer :status, default: 0, null: false
      t.datetime :updated_at, null: false
    end
    add_index :users, :bot_token, unique: true
    add_index :users, :email_address, unique: true

    create_table :webhooks do |t|
      t.datetime :created_at, null: false
      t.datetime :updated_at, null: false
      t.string :url
      t.integer :user_id, null: false
    end
    add_index :webhooks, :user_id

    execute "CREATE VIRTUAL TABLE message_search_index USING fts5(body, tokenize=porter)"
    execute "CREATE TABLE IF NOT EXISTS ar_internal_metadata (key varchar NOT NULL PRIMARY KEY, value varchar, created_at datetime(6) NOT NULL, updated_at datetime(6) NOT NULL)"
    execute "INSERT OR IGNORE INTO ar_internal_metadata (key, value, created_at, updated_at) VALUES ('environment', 'production', datetime('now'), datetime('now'))"
    execute "INSERT OR IGNORE INTO schema_migrations (version) VALUES ('20231215043540'), ('20231220143106'), ('20240110071740'), ('20240115124901'), ('20240130003150'), ('20240130213001'), ('20240131105830'), ('20240209110503'), ('20250825100957'), ('20250825100958'), ('20250825100959'), ('20251126092013'), ('20251126115722'), ('20251126130131')"
  end
end
