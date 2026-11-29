require "test_helper"
require "open3"
require "rake"
require_relative "../services/snucse_id/cutover_support"

class OidcCutoverTasksTest < ActiveSupport::TestCase
  include CutoverSupport

  DRY_RUN = "nothing was written; the same run with true as the apply argument writes it".freeze
  NOT_A_MODE = "the apply argument is true to write, and false or nothing for a dry run".freeze
  ROWS_ARE_LINES = "(a row is numbered as its line in the file; the header is row 1)\n".freeze
  LOOKED_ONCE = "(rows left behind are looked for once, right after the commit; " \
                "snucse:oidc:delete_leftovers with the same file looks again)\n".freeze
  TASKS = %w[link delete_accounts delete_leftovers revoke_tokens].freeze

  setup do
    unless Rake::Task.task_defined?("snucse:oidc:link")
      # Descriptions are kept only when asked for, as a listing of the tasks asks.
      Rake::TaskManager.record_task_metadata = true
      Rails.application.load_tasks
    end
    have_profile_index
  end

  teardown { remove_written_files }

  # Runs the task as the command line names it, in this process; answers
  # what it printed and the status it would leave.
  def rake(task)
    status = 0
    printed, = capture_io do
      Rake.application.invoke_task(task)
    rescue SystemExit => e
      status = e.status
    ensure
      TASKS.each { |name| Rake::Task["snucse:oidc:#{name}"].reenable }
    end
    [printed, status]
  end

  # The block as the tasks print it; `pairs` starts with the mode, and the
  # database the block names comes after it.
  def block(name, pairs, lines = [])
    pairs = pairs.dup.insert(1, ["database", "snucse_test (test)"])
    ["== snucse:oidc:#{name} ==", *pairs.map { |label, value| "#{"#{label}:".ljust(28)}#{value}" },
     *lines.map { |line| "  #{line}" }].join("\n") + "\n"
  end

  def file_lines(path)
    [["file", path], ["file sha256", Digest::SHA256.file(path).hexdigest]]
  end

  # The lines of a file that the task did not come to read.
  def unread(path)
    [["file", path], ["file sha256", "-"]]
  end

  def test_link_is_a_dry_run_unless_told_true
    one = member_account("first")
    two = member_account("second")
    path = link_file([one, "9001"], [two, "9002"])
    expected = <<~BLOCK
      == snucse:oidc:link ==
      mode:                       dry run
      database:                   snucse_test (test)
      file:                       #{path}
      file sha256:                #{Digest::SHA256.file(path).hexdigest}
      rows read:                  2
      to link:                    2
      already linked:             0
      refused:                    0
      linked accounts before:     0
      linked accounts after:      2
      result:                     nothing was written; the same run with true as the apply argument writes it
    BLOCK

    ["snucse:oidc:link[#{path}]", "snucse:oidc:link[#{path},false]", "snucse:oidc:link[#{path},]",
     "snucse:oidc:link[#{path}, false ]"].each do |task|
      assert_nothing_written(task) { assert_equal [expected, 0], rake(task), task }
    end
  end

  def test_link_applies_when_told_true
    one = member_account("first")
    two = member_account("second")
    path = link_file([one, "9001"], [two, "9002"])
    counts = [["rows read", 2], ["to link", 2], ["already linked", 0], ["refused", 0], ["linked accounts before", 0],
              ["linked accounts after", 2]]

    dry, = rake("snucse:oidc:link[#{path}]")
    applied, status = rake("snucse:oidc:link[#{path},true]")

    assert_equal block("link", [%w[mode apply], *file_lines(path), *counts, ["result", "committed"]]), applied
    assert_equal 0, status
    assert_equal dry.lines[2..10], applied.lines[2..10]
    assert_equal %w[9001 9002], [one, two].map { |user| user.reload.id_sub }

    again = nil
    assert_nothing_written { again, status = rake("snucse:oidc:link[#{path}, true]") }
    counts = [["rows read", 2], ["to link", 0], ["already linked", 2], ["refused", 0], ["linked accounts before", 2],
              ["linked accounts after", 2]]
    assert_equal block("link", [%w[mode apply], *file_lines(path), *counts, ["result", "committed"]]), again
    assert_equal 0, status
  end

  def test_no_word_but_true_applies
    one = member_account("first")
    idle = pending_account("idle")
    link = link_file([one, "9001"])
    delete = delete_file(idle)

    %w[TRUE True yes 1 apply t truee true! 참].each do |word|
      assert_nothing_written(word) do
        refusal = [["result", "REFUSED, nothing was written"], ["reasons", 1]]
        assert_equal [block("link", [["mode", "not understood"], *unread(link), *refusal], [NOT_A_MODE]), 1],
                     rake("snucse:oidc:link[#{link},#{word}]"), word
        assert_equal [block("delete_accounts", [["mode", "not understood"], *unread(delete), ["activated accounts named", 0],
                                                ["reference columns checked", 25], *refusal], [NOT_A_MODE]), 1],
                     rake("snucse:oidc:delete_accounts[#{delete},#{word}]"), word
        assert_equal [block("delete_leftovers", [["mode", "not understood"], *unread(delete), *refusal], [NOT_A_MODE]), 1],
                     rake("snucse:oidc:delete_leftovers[#{delete},#{word}]"), word
        assert_equal [block("revoke_tokens", [["mode", "not understood"], *refusal], [NOT_A_MODE]), 1],
                     rake("snucse:oidc:revoke_tokens[#{word}]"), word
      end
    end
  end

  def test_link_refusal_prints_every_reason_and_leaves_status_1
    good = member_account("Goodname")
    renamed = member_account("Storedname")
    gone = member_account("Gonename")
    path = link_file([good, "9001"], [renamed, "9002"], [gone, "9003"])
    renamed.update_columns(username: "Changedname")
    gone.destroy!

    [["", "dry run"], [",true", "apply"]].each do |word, mode|
      assert_nothing_written(mode) do
        printed, status = rake("snucse:oidc:link[#{path}#{word}]")
        assert_equal block("link", [["mode", mode], *file_lines(path), ["rows read", 3], ["to link", 1], ["already linked", 0],
                                    ["refused", 2], ["result", "REFUSED, nothing was written"], ["reasons", 2]],
                           ["row 3: user #{renamed.id}: the username of the row is not the stored one",
                            "row 4: user #{gone.id}: no such user"]) + ROWS_ARE_LINES, printed
        assert_equal 1, status
        %w[Goodname Storedname Changedname Gonename 회원].each { |held| assert_not_includes printed, held }
      end
    end
  end

  def test_link_refuses_a_file_it_cannot_read
    missing = File.join(Dir.tmpdir, "cutover-no-such-file.csv")
    refusal = [["result", "REFUSED, nothing was written"], ["reasons", 1]]

    assert_nothing_written do
      assert_equal [block("link", [["mode", "apply"], ["file", missing], ["file sha256", "-"], *refusal],
                          ["the file cannot be read (Errno::ENOENT)"]), 1], rake("snucse:oidc:link[#{missing},true]")
      assert_equal [block("link", [["mode", "dry run"], ["file", "-"], ["file sha256", "-"], *refusal], ["no file is named"]), 1],
                   rake("snucse:oidc:link")
      assert_equal [block("delete_accounts", [["mode", "apply"], ["file", "-"], ["file sha256", "-"], ["activated accounts named", 0],
                                              ["reference columns checked", 25], *refusal], ["no file is named"]), 1],
                   rake("snucse:oidc:delete_accounts[,true]")
    end
  end

  def test_link_refuses_a_file_that_is_not_the_link_file
    idle = pending_account("idle")
    path = delete_file(idle)

    printed, status = rake("snucse:oidc:link[#{path},true]")
    assert_equal block("link", [["mode", "apply"], *file_lines(path), ["result", "REFUSED, nothing was written"], ["reasons", 2]],
                       ["the header does not have the column snucse_username", "the header does not have the column id_sub"]),
                 printed
    assert_equal 1, status
  end

  def test_tasks_refuse_more_arguments_than_they_take
    one = member_account("first")
    path = link_file([one, "9001"])
    refusal = [["result", "REFUSED, nothing was written"], ["reasons", 1]]
    reason = ["the task is given more arguments than it takes"]

    assert_nothing_written do
      assert_equal [block("link", [["mode", "apply"], *unread(path), *refusal], reason), 1],
                   rake("snucse:oidc:link[#{path},true,#{one.id}]")
      assert_equal [block("delete_leftovers", [["mode", "apply"], *unread(path), *refusal], reason), 1],
                   rake("snucse:oidc:delete_leftovers[#{path},true,#{one.id}]")
      assert_equal [block("revoke_tokens", [["mode", "apply"], *refusal], reason), 1], rake("snucse:oidc:revoke_tokens[true,true]")
    end
  end

  # What the block tells of the file and what the rows are read from are the
  # same bytes: the file is read once.
  def test_the_digest_is_of_the_bytes_the_rows_are_read_from
    one = member_account("first")
    two = member_account("second")
    path = link_file([one, "9001"])
    other = File.binread(link_file([two, "9002"]))
    singleton = SnucseId::Cutover.singleton_class
    singleton.alias_method :read_file_for_real, :read_file
    reads = []
    singleton.define_method(:read_file) do |asked|
      reads << asked
      other
    end

    printed, status = rake("snucse:oidc:link[#{path},true]")

    assert_equal [path], reads
    assert_includes printed, "file sha256:                #{Digest::SHA256.hexdigest(other)}\n"
    assert_equal 0, status
    assert_equal [nil, "9002"], [one, two].map { |user| user.reload.id_sub }
  ensure
    singleton.alias_method :read_file, :read_file_for_real
    singleton.remove_method :read_file_for_real
  end

  def test_a_failure_is_printed_and_leaves_status_1
    one = member_account("first")
    path = link_file([one, "9001"])
    singleton = SnucseId::Cutover.singleton_class
    singleton.alias_method :link_for_real!, :link!
    singleton.define_method(:link!) { |**| raise ActiveRecord::StatementInvalid, "Mysql2::Error: Lock wait\n  timeout exceeded" }

    assert_equal [block("link", [["mode", "apply"], *file_lines(path),
                                 ["result", "FAILED, ActiveRecord::StatementInvalid: Mysql2::Error: Lock wait timeout exceeded"],
                                 ["state", "no change is known to be committed; a dry run shows what is stored"]]), 1],
                 rake("snucse:oidc:link[#{path},true]")
  ensure
    singleton.alias_method :link!, :link_for_real!
    singleton.remove_method :link_for_real!
  end

  def test_delete_accounts_is_a_dry_run_unless_told_true
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    path = delete_file(leaver, idle)
    expected = <<~BLOCK
      == snucse:oidc:delete_accounts ==
      mode:                       dry run
      database:                   snucse_test (test)
      file:                       #{path}
      file sha256:                #{Digest::SHA256.file(path).hexdigest}
      activated accounts named:   1
      reference columns checked:  25
      rows read:                  2
      refused:                    0
      accounts to delete:         2
      of them activated:          1
      users rows:                 2
      profiles rows:              1
      follows rows:               2
      api_keys rows:              1
      personal profile ids:       #{profile.id}
      rendering-mode keys:        1
      profile index documents:    1
      rows left behind:           not applicable
      result:                     nothing was written; the same run with true as the apply argument writes it
    BLOCK

    ["snucse:oidc:delete_accounts[#{path},,#{leaver.id}]", "snucse:oidc:delete_accounts[#{path},false,#{leaver.id}]"].each do |task|
      assert_nothing_written(task) { assert_equal [expected, 0], rake(task), task }
    end
  end

  def test_delete_accounts_applies_when_told_true
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    path = delete_file(leaver, idle)

    dry, = rake("snucse:oidc:delete_accounts[#{path},,#{leaver.id}]")
    applied, status = rake("snucse:oidc:delete_accounts[#{path},true,#{leaver.id}]")

    assert_equal dry.sub("dry run", "apply").sub("not applicable", "0").sub(DRY_RUN, "committed") + LOOKED_ONCE, applied
    assert_equal 0, status
    assert_empty User.where(id: [leaver.id, idle.id])
    assert_not Profile.unscoped.exists?(profile.id)
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
  end

  def test_delete_accounts_refuses_an_activated_account_that_is_not_named
    leaver, = activated_account("Leavername")
    idle = pending_account("Idlename")
    path = delete_file(leaver, idle)

    assert_nothing_written do
      printed, status = rake("snucse:oidc:delete_accounts[#{path},true]")
      assert_equal block("delete_accounts",
                         [["mode", "apply"], *file_lines(path), ["activated accounts named", 0], ["reference columns checked", 25],
                          ["rows read", 2], ["refused", 1], ["result", "REFUSED, nothing was written"], ["reasons", 1]],
                         ["row 2: user #{leaver.id}: only an account that was never activated is deleted unless it is " \
                          "named, and this one has level 2, profiles 1, follows 2, api_keys 1, rendering mode 1"]) +
                   ROWS_ARE_LINES, printed
      assert_equal 1, status
      %w[Leavername Idlename 회원 대기자].each { |held| assert_not_includes printed, held }
    end
  end

  def test_delete_accounts_tells_what_is_left_and_leaves_status_2
    leaver, profile = activated_account("leaver")
    path = delete_file(leaver)
    $redis.define_singleton_method(:del) { |*| raise Redis::CannotConnectError, "no route to secret-host" }

    printed, status = rake("snucse:oidc:delete_accounts[#{path},true,#{leaver.id}]")

    assert_equal block("delete_accounts",
                       [["mode", "apply"], *file_lines(path), ["activated accounts named", 1], ["reference columns checked", 25],
                        ["rows read", 1], ["refused", 0], ["accounts to delete", 1], ["of them activated", 1], ["users rows", 1],
                        ["profiles rows", 1], ["follows rows", 2], ["api_keys rows", 1], ["personal profile ids", profile.id],
                        ["rendering-mode keys", 0], ["profile index documents", 1], ["rows left behind", 0],
                        ["result", "COMMITTED, and something of the accounts is left"], ["left", 1]],
                       ["Redis keys (Redis::CannotConnectError): user:#{leaver.id}:rendering_mode"]) + LOOKED_ONCE, printed
    assert_equal 2, status
    assert_not User.exists?(leaver.id)
    assert_not indexed?(profile)
  ensure
    $redis.singleton_class.send(:remove_method, :del)
  end

  def test_delete_accounts_tells_the_rows_left_behind_and_leaves_status_2
    leaver, profile = activated_account("Leavername")
    idle = pending_account("Idlename")
    path = delete_file(leaver, idle)
    before_commit = [["profiles", { "admin_id" => idle.id, "sid" => "Idlename", "profile_type" => Profile::TYPE_USER }]]
    after_commit = [["follows", { "user_id" => idle.id, "profile_id" => profile.id }],
                    ["api_keys", { "user_id" => idle.id, "access_token" => "written-meanwhile" }]]

    printed = status = nil
    writing_meanwhile(before_commit: before_commit, after_commit: after_commit) do
      printed, status = rake("snucse:oidc:delete_accounts[#{path},true,#{leaver.id}]")
    end

    assert_equal block("delete_accounts",
                       [["mode", "apply"], *file_lines(path), ["activated accounts named", 1], ["reference columns checked", 25],
                        ["rows read", 2], ["refused", 0], ["accounts to delete", 2], ["of them activated", 1], ["users rows", 2],
                        ["profiles rows", 1], ["follows rows", 2], ["api_keys rows", 1], ["personal profile ids", profile.id],
                        ["rendering-mode keys", 1], ["profile index documents", 1], ["rows left behind", 3],
                        ["result", "COMMITTED, and something of the accounts is left"], ["left", 4]],
                       ["api_keys.user_id names the deleted user #{idle.id} in 1 row(s)",
                        "follows.user_id names the deleted user #{idle.id} in 1 row(s)",
                        "profiles.admin_id names the deleted user #{idle.id} in 1 row(s)",
                        "follows.profile_id names the deleted profile #{profile.id} in 1 row(s)"]) + LOOKED_ONCE, printed
    assert_equal 2, status
    assert_empty User.where(id: [leaver.id, idle.id])
    %w[Leavername Idlename 회원 대기자].each { |held| assert_not_includes printed, held }
  end

  def test_delete_accounts_says_when_the_rows_left_behind_were_not_counted
    idle = pending_account("idle")
    path = delete_file(idle)
    counts = { rows: 1, refused: 0, accounts: 1, activated: 0,
               deleted: { "users" => 1, "profiles" => 0, "follows" => 0, "api_keys" => 0 },
               profile_ids: [], rendering_mode_keys: 0, index_documents: 0, left_behind: nil }
    left = ["the rows left behind could not be looked for (ActiveRecord::ConnectionNotEstablished)"]
    singleton = SnucseId::Cutover.singleton_class
    singleton.alias_method :delete_accounts_for_real!, :delete_accounts!
    singleton.define_method(:delete_accounts!) { |**| raise SnucseId::Cutover::Incomplete.new(counts, left) }

    printed, status = rake("snucse:oidc:delete_accounts[#{path},true]")

    assert_equal block("delete_accounts",
                       [["mode", "apply"], *file_lines(path), ["activated accounts named", 0], ["reference columns checked", 25],
                        ["rows read", 1], ["refused", 0], ["accounts to delete", 1], ["of them activated", 0], ["users rows", 1],
                        ["profiles rows", 0], ["follows rows", 0], ["api_keys rows", 0], ["personal profile ids", "none"],
                        ["rendering-mode keys", 0], ["profile index documents", 0], ["rows left behind", "not counted"],
                        ["result", "COMMITTED, and something of the accounts is left"], ["left", 1]], left) + LOOKED_ONCE,
                 printed
    assert_equal 2, status
  ensure
    singleton.alias_method :delete_accounts!, :delete_accounts_for_real!
    singleton.remove_method :delete_accounts_for_real!
  end

  def test_delete_leftovers_words_its_result_by_what_is_left
    gone = pending_account("gone")
    path = delete_file(gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")
    kinds = { removal: "a removal that failed", stored: "a document left alone while its profile is stored",
              unseen: "rows that could not be looked for" }
    counts = { rows: 1, refused: 0, without_account: 1, with_account: 0, rendering_mode_keys: 0, index_documents: 0,
               left_behind: nil }
    singleton = SnucseId::Cutover.singleton_class
    singleton.alias_method :delete_leftovers_for_real!, :delete_leftovers!
    singleton.define_method(:delete_leftovers!) do |**|
      raise SnucseId::Cutover::Incomplete.new(counts, %w[one two three], kinds.keys)
    end

    printed, status = rake("snucse:oidc:delete_leftovers[#{path},true]")

    assert_equal block("delete_leftovers",
                       [%w[mode apply], *file_lines(path), ["rows read", 1], ["refused", 0], ["ids without a users row", 1],
                        ["ids with a users row", 0], ["rendering-mode keys", 0], ["profile index documents", 0],
                        ["rows left behind", "not counted"],
                        ["result", "left under the ids without a users row: #{kinds.values.join('; ')}"], ["left", 3]],
                       %w[one two three]), printed
    assert_equal 2, status
  ensure
    singleton.alias_method :delete_leftovers!, :delete_leftovers_for_real!
    singleton.remove_method :delete_leftovers_for_real!
  end

  # Rows that were written for another database: an account that is stored
  # here bears another username than the row gives.
  def test_delete_leftovers_refuses_a_file_of_another_database
    gone = pending_account("Gonename")
    stayer, = activated_account("Stayername")
    path = written("snucse_id,username,created_at\r\n#{gone.id},Gonename,2016\r\n#{stayer.id},Othername,2016\r\n")
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")

    assert_nothing_written do
      printed, status = rake("snucse:oidc:delete_leftovers[#{path},true]")
      assert_equal block("delete_leftovers",
                         [%w[mode apply], *file_lines(path), ["rows read", 2], ["refused", 1],
                          ["result", "REFUSED, nothing was written"], ["reasons", 1]],
                         ["row 3: user #{stayer.id}: the username of the row is not the stored one"]) + ROWS_ARE_LINES, printed
      assert_equal 1, status
      %w[Gonename Stayername Othername].each { |held| assert_not_includes printed, held }
    end
  end

  # A deletion that stops right after its commit, before anything outside
  # the database is removed.
  class Died < Exception; end # rubocop:disable Lint/InheritException

  def delete_and_die(path, activated)
    $redis.define_singleton_method(:del) { |*| raise Died }
    assert_raises(Died) do
      cutover.delete_accounts!(rows: cutover.read_delete_file(path), apply: true, activated: activated)
    end
  ensure
    $redis.singleton_class.send(:remove_method, :del)
  end

  def test_delete_leftovers_finishes_a_deletion_that_died_after_its_commit
    leaver, profile = activated_account("Leavername")
    idle = pending_account("Idlename")
    stayer, = activated_account("stayer")
    path = delete_file(leaver, idle, stayer)
    delete_and_die(delete_file(leaver, idle), [leaver.id])
    found = <<~BLOCK
      == snucse:oidc:delete_leftovers ==
      mode:                       dry run
      database:                   snucse_test (test)
      file:                       #{path}
      file sha256:                #{Digest::SHA256.file(path).hexdigest}
      rows read:                  3
      refused:                    0
      ids without a users row:    2
      ids with a users row:       1
      rendering-mode keys:        1
      profile index documents:    1
      rows left behind:           0
      result:                     left under the ids without a users row: keys or documents that the same run with true as the apply argument removes
      left:                       2
        Redis keys (a dry run removes none): user:#{leaver.id}:rendering_mode
        profile index documents (a dry run removes none): #{profile.id}
    BLOCK
    counts = [["rows read", 3], ["refused", 0], ["ids without a users row", 2], ["ids with a users row", 1]]
    clean = ["result", "nothing is left under the ids without a users row"]

    ["snucse:oidc:delete_leftovers[#{path}]", "snucse:oidc:delete_leftovers[#{path},false]"].each do |task|
      assert_nothing_written(task) { assert_equal [found, 2], rake(task), task }
    end

    assert_equal [block("delete_leftovers", [%w[mode apply], *file_lines(path), *counts, ["rendering-mode keys", 1],
                                             ["profile index documents", 1], ["rows left behind", 0], clean]), 0],
                 rake("snucse:oidc:delete_leftovers[#{path},true]")
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
    assert rendering_mode_stored?(stayer)

    assert_nothing_written do
      [["true", "apply"], ["", "dry run"]].each do |word, mode|
        assert_equal [block("delete_leftovers", [["mode", mode], *file_lines(path), *counts, ["rendering-mode keys", 0],
                                                 ["profile index documents", 0], ["rows left behind", 0], clean]), 0],
                     rake("snucse:oidc:delete_leftovers[#{path},#{word}]"), mode
      end
    end
  end

  def test_delete_leftovers_tells_rows_of_the_database_and_leaves_status_2
    gone = pending_account("Gonename")
    path = delete_file(gone)
    gone.delete
    follow = insert_row("follows", "user_id" => gone.id, "profile_id" => profiles(:_16).id)
    by_hand = "left under the ids without a users row: rows of the database, to be removed by hand"

    assert_nothing_written do
      printed, status = rake("snucse:oidc:delete_leftovers[#{path},true]")
      assert_equal block("delete_leftovers",
                         [%w[mode apply], *file_lines(path), ["rows read", 1], ["refused", 0], ["ids without a users row", 1],
                          ["ids with a users row", 0], ["rendering-mode keys", 0], ["profile index documents", 0],
                          ["rows left behind", 1], ["result", by_hand], ["left", 1]],
                         ["follows.user_id names the deleted user #{gone.id} in 1 row(s)"]), printed
      assert_equal 2, status
      assert_not_includes printed, "Gonename"
    end

    delete_row("follows", follow)
    assert_equal 0, rake("snucse:oidc:delete_leftovers[#{path},true]").last
  end

  def test_delete_leftovers_refuses_a_file_that_is_not_the_delete_file
    one = member_account("first")
    path = link_file([one, "9001"])

    assert_equal [block("delete_leftovers", [%w[mode apply], *file_lines(path), ["result", "REFUSED, nothing was written"],
                                             ["reasons", 1]], ["the header does not have the column username"]), 1],
                 rake("snucse:oidc:delete_leftovers[#{path},true]")
  end

  def test_revoke_tokens_is_a_dry_run_unless_told_true
    expected = <<~BLOCK
      == snucse:oidc:revoke_tokens ==
      mode:                       dry run
      database:                   snucse_test (test)
      tokens:                     4
      to revoke:                  3
      of them usable:             2
      usable after:               0
      result:                     nothing was written; the same run with true as the apply argument writes it
    BLOCK

    ["snucse:oidc:revoke_tokens", "snucse:oidc:revoke_tokens[]", "snucse:oidc:revoke_tokens[false]"].each do |task|
      assert_nothing_written(task) { assert_equal [expected, 0], rake(task), task }
    end
  end

  def test_revoke_tokens_applies_when_told_true
    dry, = rake("snucse:oidc:revoke_tokens")
    applied = block("revoke_tokens", [%w[mode apply], ["tokens", 4], ["to revoke", 3], ["of them usable", 2],
                                      ["usable after", 0], ["result", "committed"]])
    assert_equal [applied, 0], rake("snucse:oidc:revoke_tokens[true]")
    assert_equal dry.lines[3..6], applied.lines[3..6]
    assert_equal [0, 0], [ApiKey.usable.count, ApiKey.where(revoked_at: nil).count]

    again = block("revoke_tokens", [%w[mode apply], ["tokens", 4], ["to revoke", 0], ["of them usable", 0],
                                    ["usable after", 0], ["result", "committed"]])
    assert_nothing_written { assert_equal [again, 0], rake("snucse:oidc:revoke_tokens[true]") }
  end

  def test_the_tasks_are_listed_with_what_they_take
    assert_equal({ "link" => %i[csv_path apply], "delete_accounts" => %i[csv_path apply],
                   "delete_leftovers" => %i[csv_path apply], "revoke_tokens" => %i[apply] },
                 TASKS.to_h { |name| [name, Rake::Task["snucse:oidc:#{name}"].arg_names] })
    TASKS.each { |name| assert_match(/a dry run unless apply is true/, Rake::Task["snucse:oidc:#{name}"].comment) }
  end
end

# The tasks as an operator starts them: a process of their own, the arguments
# in brackets, and the status the process leaves. They commit, so the tests
# run outside the test transaction and remove what they create.
class OidcCutoverCommandLineTest < ActiveSupport::TestCase
  include CutoverSupport
  self.use_transactional_tests = false

  setup { have_profile_index }

  teardown do
    remove_cutover_accounts
    remove_written_files
  end

  def command(task)
    printed, _errors, status = Open3.capture3({ "RAILS_ENV" => "test" }, "bin/rails", task, chdir: Rails.root.to_s)
    [printed, status.exitstatus]
  end

  def test_link_from_the_command_line
    one = member_account("cutover-1")
    path = link_file([one, "99990001"])

    printed, status = command("snucse:oidc:link[#{path}]")
    assert_equal 0, status, printed
    assert_match(/^mode: +dry run$/, printed)
    assert_match(/^to link: +1$/, printed)
    assert_nil one.reload.id_sub

    printed, status = command("snucse:oidc:link[#{path},true]")
    assert_equal 0, status, printed
    assert_match(/^mode: +apply$/, printed)
    assert_match(/^result: +committed$/, printed)
    assert_equal "99990001", one.reload.id_sub
  end

  def test_a_refusal_leaves_the_command_line_status_1
    one = member_account("cutover-1")
    path = link_file([one, "99990001"], [one, "99990002"])

    printed, status = command("snucse:oidc:link[#{path},true]")
    assert_equal 1, status, printed
    assert_match(/^result: +REFUSED, nothing was written$/, printed)
    assert_includes printed, "  row 3: user #{one.id}: the user is also in row 2\n"
    assert_nil one.reload.id_sub
  end

  def test_delete_accounts_and_revoke_tokens_from_the_command_line
    leaver, profile = activated_account("cutover-leaver")
    idle = pending_account("cutover-idle")
    path = delete_file(leaver, idle)

    printed, status = command("snucse:oidc:delete_accounts[#{path},true,#{leaver.id}]")
    assert_equal 0, status, printed
    assert_match(/^users rows: +2$/, printed)
    assert_match(/^personal profile ids: +#{profile.id}$/, printed)
    assert_match(/^rows left behind: +0$/, printed)
    assert_empty User.where(id: [leaver.id, idle.id])
    assert_not Profile.unscoped.exists?(profile.id)
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)

    $redis.set("user:#{idle.id}:rendering_mode", "md")
    printed, status = command("snucse:oidc:delete_leftovers[#{path}]")
    assert_equal 2, status, printed
    assert_includes printed, "  Redis keys (a dry run removes none): user:#{idle.id}:rendering_mode\n"
    printed, status = command("snucse:oidc:delete_leftovers[#{path},true]")
    assert_equal 0, status, printed
    assert_match(/^ids without a users row: +2$/, printed)
    assert_match(/^rendering-mode keys: +1$/, printed)
    assert_not $redis.exists?("user:#{idle.id}:rendering_mode")

    printed, status = command("snucse:oidc:revoke_tokens[true]")
    assert_equal 0, status, printed
    assert_match(/^to revoke: +3$/, printed)
    assert_match(/^of them usable: +2$/, printed)
    assert_equal [0, 0], [ApiKey.usable.count, ApiKey.where(revoked_at: nil).count]
  end
end
