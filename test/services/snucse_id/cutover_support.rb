require "digest"
require "tmpdir"

# Accounts as the cutover runs meet them, the files the runs read, and the
# whole of what a run could change.
module CutoverSupport
  def cutover
    SnucseId::Cutover
  end

  # The index of profiles exists. Documents that earlier tests left in it do
  # no harm: no profile made later takes the id of one of them.
  def have_profile_index
    return if Profile.__elasticsearch__.client.indices.exists(index: Profile.index_name)

    reset_search_index(Profile)
  end

  def remove_cutover_accounts
    ids = User.where("username LIKE ?", "cutover-%").ids
    ApiKey.where(user_id: ids).delete_all
    Follow.where(user_id: ids).delete_all
    Profile.unscoped.where(admin_id: ids).delete_all
    User.where(id: ids).delete_all
  end

  def pending_account(username)
    User.create!(username: username, name: "대기자 #{username}", level: 0)
  end

  def member_account(username, sub: nil)
    User.create!(username: username, name: "회원 #{username}", level: User::LEVEL_ACTIVE, id_sub: sub)
  end

  # A member as its first sign-in left it: its profile, its follows, a token
  # and, set later, a rendering mode.
  def activated_account(username)
    user = member_account(username)
    profile = Profile.create!(sid: username, name: user.name, profile_type: Profile::TYPE_USER, admin_id: user.id,
                              description: "", rendering_mode: 1)
    [profiles(:_16).id, profile.id].each { |id| Follow.create!(user_id: user.id, profile_id: id) }
    ApiKey.create!(user_id: user.id)
    user.set_rendering_mode("html")
    [user, profile]
  end

  # Rows numbered as the lines of a file are: the first is row 2.
  def link_rows(*pairs)
    pairs.each_with_index.map do |(user, sub), index|
      { row: index + 2, snucse_user_id: user.id, username: user.username, sub: sub }
    end
  end

  def delete_rows(*users)
    users.each_with_index.map { |user, index| { row: index + 2, snucse_user_id: user.id, username: user.username } }
  end

  # The rows of a file, read as the tasks read them.
  def read_link_file(path)
    cutover.link_rows(cutover.read_file(path))
  end

  def read_delete_file(path)
    cutover.delete_rows(cutover.read_file(path))
  end

  def link_file(*pairs, line_end: "\r\n")
    header = "snucse_id,snucse_username,snucse_level,id_sub,id_username,kind,id_active,passes_gate,id_has_email,in_major"
    lines = pairs.map { |user, sub| "#{user.id},#{user.username},#{user.level},#{sub},#{user.username},consistent,t,t,t,t" }
    written([header, *lines].map { |line| line + line_end }.join)
  end

  def delete_file(*users, line_end: "\r\n")
    lines = users.map { |user| "#{user.id},#{user.username},2016-07-02 06:34:09" }
    written(["snucse_id,username,created_at", *lines].map { |line| line + line_end }.join)
  end

  def written(content)
    @written_in ||= Dir.mktmpdir("cutover")
    path = File.join(@written_in, "file-#{@written_count = @written_count.to_i + 1}.csv")
    File.binwrite(path, content)
    path
  end

  def remove_written_files
    FileUtils.remove_entry(@written_in) if @written_in
  end

  def assert_refused(*reasons, &run)
    error = assert_raises(cutover::Refused, &run)
    reasons.each { |reason| assert_includes error.reasons.map(&:to_s), reason }
    error
  end

  # Every row of every table, every key and the address of every indexed
  # profile: equal before and after means that nothing at all was written.
  def everything
    connection = ActiveRecord::Base.lease_connection
    tables = connection.tables - %w[schema_migrations ar_internal_metadata]
    Profile.__elasticsearch__.refresh_index!
    indexed = Profile.__elasticsearch__.client.search(
      index: Profile.index_name, body: { query: { match_all: {} }, _source: false, size: 10_000 }
    )
    {
      database: tables.to_h { |table| [table, connection.select_rows("SELECT * FROM #{connection.quote_table_name(table)} ORDER BY 1")] },
      keys: $redis.keys("*").sort.to_h { |key| [key, $redis.get(key)] },
      index: indexed["hits"]["hits"].map { |hit| hit["_id"] }.sort
    }
  end

  def assert_nothing_written(message = nil)
    before = everything
    yield
    assert_equal before, everything, message
  end

  # Answers the statements sent to the database while the block runs; `each`
  # is called after every one of them.
  def statements(each = nil)
    sent = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      sent << event.payload[:sql]
      each&.call(event.payload[:sql])
    end
    yield
    sent
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  # Calls `seen` whenever `name` is sent to `receiver`, before it is carried
  # out. The method is carried out through the method object taken first:
  # `super` in one block that defines a method of one name on two receivers
  # does not find its way.
  def watching(receiver, name, seen)
    carried_out = receiver.method(name)
    receiver.define_singleton_method(name) do |*arguments, **options|
      seen.call
      carried_out.call(*arguments, **options)
    end
    yield
  ensure
    receiver.singleton_class.send(:remove_method, name)
  end

  # Has rows written for the accounts that the deletion in the block
  # deletes, as a request writes them that read an account before the run
  # decided on it: `before_commit` once the run has decided and before it
  # deletes anything, inside its transaction, and `after_commit` once it has
  # committed and before it looks for what is left. Each is a list of pairs
  # of a table and its values.
  def writing_meanwhile(before_commit: [], after_commit: [], &run)
    waiting = { before: before_commit, after: after_commit }.reject { |_, rows| rows.empty? }
    write = ->(moment) { waiting.delete(moment)&.each { |table, values| insert_row(table, values) } }
    seams = []
    # The run deletes the tokens first, and removes the keys first once it has committed.
    seams << [ApiKey, :where, -> { write.call(:before) }] if before_commit.any?
    seams << [$redis, :del, -> { write.call(:after) }] if after_commit.any?
    seams.reduce(run) { |inner, seam| -> { watching(*seam, &inner) } }.call
    assert_empty waiting, "the run did not come to where the rows were to be written"
  end

  def indexed?(profile)
    Profile.__elasticsearch__.client.exists(index: Profile.index_name, id: profile.id)
  end

  def rendering_mode_stored?(user)
    $redis.exists?("user:#{user.id}:rendering_mode")
  end

  # Inserts a row holding `values`, with every other column that must hold
  # something filled in, and answers its id.
  def insert_row(table, values)
    connection = ActiveRecord::Base.lease_connection
    values = values.transform_keys(&:to_s)
    needed = connection.columns(table).reject { |column| column.name == "id" || column.null || !column.default.nil? }
    row = needed.to_h { |column| [column.name, filler(column)] }.merge(values)
    names = row.keys.map { |name| connection.quote_column_name(name) }.join(", ")
    connection.insert("INSERT INTO #{connection.quote_table_name(table)} (#{names}) " \
                      "VALUES (#{row.values.map { |value| connection.quote(value) }.join(', ')})")
  end

  def delete_row(table, id)
    connection = ActiveRecord::Base.lease_connection
    connection.delete("DELETE FROM #{connection.quote_table_name(table)} WHERE id = #{Integer(id)}")
  end

  def filler(column)
    case column.type
    when :integer, :float then 0
    when :datetime then Time.current
    when :date then Date.current
    when :boolean then false
    else "cutover-probe"
    end
  end

  # Every column of the schema whose name ends in _id, as [table, column].
  def reference_columns
    connection = ActiveRecord::Base.lease_connection
    (connection.tables - %w[schema_migrations ar_internal_metadata]).flat_map do |table|
      connection.columns(table).map(&:name).select { |name| name.end_with?("_id") }.map { |name| [table, name] }
    end
  end
end
