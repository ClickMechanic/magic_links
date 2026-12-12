class DigestMagicLinksMagicTokens < ActiveRecord::Migration[5.2]
  class MagicToken < ActiveRecord::Base
    self.table_name = 'magic_links_magic_tokens'
  end

  DIGEST_FORMAT = /\A\h{64}\z/.freeze

  # Replaces each stored raw token with its keyed digest. Links that were
  # already sent keep working, because their raw token digests to the new value.
  def up
    MagicToken.find_each do |row|
      next if DIGEST_FORMAT.match?(row.token)

      row.update_columns(token: Devise.token_generator.digest(MagicToken, :token, row.token))
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
