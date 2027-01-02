class AddCommitSyncProgressToRepositories < ActiveRecord::Migration[8.1]
  def change
    add_column :repositories, :stored_commits_sha, :string
    add_column :repositories, :commits_scan_sha, :string
    add_column :repositories, :commits_scan_offset, :integer
  end
end
