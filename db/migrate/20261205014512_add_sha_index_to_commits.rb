class AddShaIndexToCommits < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :commits, :sha, algorithm: :concurrently
  end
end
