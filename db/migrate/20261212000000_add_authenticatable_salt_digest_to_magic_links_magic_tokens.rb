class AddAuthenticatableSaltDigestToMagicLinksMagicTokens < ActiveRecord::Migration[5.2]
  def change
    add_column :magic_links_magic_tokens, :authenticatable_salt_digest, :string
  end
end
