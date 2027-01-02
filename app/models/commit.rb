class Commit < ApplicationRecord
  def self.sortable_columns
    {
      'timestamp' => 'timestamp',
      'sha' => 'sha',
      'author' => 'author',
      'committer' => 'committer',
    }
  end

  belongs_to :repository
  has_one :host, through: :repository

  validates :sha, presence: true, uniqueness: { scope: :repository_id }

  scope :since, ->(date) { where('timestamp > ?', date) }
  scope :until, ->(date) { where('timestamp < ?', date) }
  scope :with_co_author, -> { where.not(co_author_email: nil) }
  
  before_save :extract_co_author_email

  REDACTED_IDENTITY = 'redacted <redacted>'

  # Blanks the author and committer fields, each on its own, wherever they carry one of the emails.
  def self.redact_identities(emails)
    emails = emails.to_a.compact
    return 0 if emails.empty?

    author = identity_match_sql('author', emails)
    committer = identity_match_sql('committer', emails)
    where("#{author} OR #{committer}").update_all(
      "author = #{masked_identity_sql('author', emails)}, " \
      "committer = #{masked_identity_sql('committer', emails)}, " \
      "updated_at = #{connection.quote(Time.current.utc.to_fs(:db))}"
    )
  end

  def self.identity_match_sql(field, emails)
    list = emails.map { |email| connection.quote(email.downcase) }.join(', ')
    "lower(substring(#{connection.quote_column_name(field)} from '<([^>]+)>')) IN (#{list})"
  end

  # The field as it is shown once any of the emails is hidden.
  def self.masked_identity_sql(field, emails)
    column = connection.quote_column_name(field)
    "CASE WHEN #{identity_match_sql(field, emails)} THEN #{connection.quote(REDACTED_IDENTITY)} ELSE #{column} END"
  end

  def labelled_stats
    {
      files_changed: files_changed,
      additions: additions,
      deletions: deletions
    }
  end

  def files_changed
    stats[0]
  end

  def additions
    stats[1]
  end

  def deletions
    stats[2]
  end

  def html_url
    "#{repository.html_url}/commit/#{sha}"
  end

  def co_authors
    return [] if message.blank?
    
    message.scan(/Co-authored-by:\s*(.+?)\s*<(.+?)>/i).map do |name, email|
      {
        name: name.strip,
        email: email.strip
      }
    end
  end

  def signed_off_by
    return [] if message.blank?
    
    message.scan(/Signed-off-by:\s*(.+?)\s*<(.+?)>/i).map do |name, email|
      {
        name: name.strip,
        email: email.strip
      }
    end
  end
  
  def extract_co_author_email
    # Use the first co-author from the existing co_authors method
    first_co_author = co_authors.first
    if first_co_author
      self.co_author_email = first_co_author[:email].downcase
    end
  end
  
  def self.extract_co_author_from_message(message)
    return nil if message.blank?
    
    # Extract email from: Co-authored-by: Name <email@example.com>
    match = message.match(/Co-authored-by:\s*.*?<(.+?)>/i)
    match[1].strip.downcase if match
  end
end
