require "digest"

# The one-time cutover runs of SnucseId::Cutover, for an operator:
#
#   bin/rails 'snucse:oidc:link[csv_path]'                         dry run
#   bin/rails 'snucse:oidc:link[csv_path,true]'                    apply
#   bin/rails 'snucse:oidc:delete_accounts[csv_path,true,id,...]'  the ids name activated accounts to delete knowingly
#   bin/rails 'snucse:oidc:delete_leftovers[csv_path,true]'        the same file, any time after the deletion
#   bin/rails 'snucse:oidc:revoke_tokens[true]'
#
# Each prints one block of what it counted and, when it refused, every
# reason, and leaves a status other than 0 unless it did all it was asked:
# 1 when nothing was written, 2 when the accounts are deleted and something
# of them is left, outside the database or in rows that came to name them.
namespace :snucse do
  namespace :oidc do
    labels = {
      rows: "rows read", to_link: "to link", already_linked: "already linked", refused: "refused",
      linked_before: "linked accounts before", linked_after: "linked accounts after",
      accounts: "accounts to delete", activated: "of them activated", profile_ids: "personal profile ids",
      without_account: "ids without a users row", with_account: "ids with a users row",
      rendering_mode_keys: "rendering-mode keys", index_documents: "profile index documents",
      left_behind: "rows left behind",
      tokens: "tokens", to_revoke: "to revoke", usable: "of them usable", usable_after: "usable after"
    }.freeze
    # Nothing but the word true applies. A word that is neither true nor
    # false is taken for neither: it refuses the run.
    modes = { nil => false, "" => false, "false" => false, "true" => true }.freeze
    dry_run = "nothing was written; the same run with true as the apply argument writes it"
    looked_once = "(rows left behind are looked for once, right after the commit; " \
                  "snucse:oidc:delete_leftovers with the same file looks again)"
    leftovers = {
      removable: "keys or documents that the same run with true as the apply argument removes",
      removal: "a removal that failed", stored: "a document left alone while its profile is stored",
      rows: "rows of the database, to be removed by hand", unseen: "rows that could not be looked for"
    }.freeze

    print_block = lambda do |name, pairs, lines = []|
      puts "== snucse:oidc:#{name} =="
      pairs.each { |label, value| puts "#{"#{label}:".ljust(28)}#{value}" }
      lines.each { |line| puts "  #{line}" }
    end

    # A count that a run does not take is nil: one that only follows a commit
    # in a dry run, or one that could not be taken after the commit.
    counted = lambda do |counts, untaken = "not applicable"|
      counts.flat_map do |key, value|
        next value.map { |table, rows| ["#{table} rows", rows] } if value.is_a?(Hash)
        next [[labels.fetch(key), value.empty? ? "none" : value.join(" ")]] if value.is_a?(Array)

        [[labels.fetch(key), value.nil? ? untaken : value]]
      end
    end

    file = ->(path) { [["file", path.presence || "-"], ["file sha256", "-"]] }

    # Reads the file once: the digest in the block is of the very bytes that
    # the rows are read from.
    read = lambda do |path, head, rows|
      bytes = SnucseId::Cutover.read_file(path)
      head.assoc("file sha256")[1] = Digest::SHA256.hexdigest(bytes)
      SnucseId::Cutover.public_send(rows, bytes)
    end

    run = lambda do |name, word, extras, head, wording = {}, &work|
      apply = modes[word]
      pairs = [["mode", { true => "apply", false => "dry run" }.fetch(apply, "not understood")],
               ["database", "#{ActiveRecord::Base.connection_db_config.database} (#{Rails.env})"], *head]
      done = wording.fetch(:done, { true => "committed", false => dry_run })
      left = wording.fetch(:left, ->(_error) { "COMMITTED, and something of the accounts is left" })
      committed = wording[:committed]
      refuse = ->(text) { raise SnucseId::Cutover::Refused.new([SnucseId::Cutover::Reason.new(nil, nil, text)]) }
      begin
        refuse.call("the apply argument is true to write, and false or nothing for a dry run") if apply.nil?
        refuse.call("the task is given more arguments than it takes") if extras.any?
        counts = work.call(apply)
        print_block.call(name, pairs + counted.call(counts) + [["result", done.fetch(apply)]])
        puts committed if committed && apply
      rescue SnucseId::Cutover::Refused => e
        pairs += counted.call(e.counts) + [["result", "REFUSED, nothing was written"], ["reasons", e.reasons.size]]
        print_block.call(name, pairs, e.reasons)
        puts "(a row is numbered as its line in the file; the header is row 1)" if e.reasons.any?(&:row)
        exit 1
      rescue SnucseId::Cutover::Incomplete => e
        pairs += counted.call(e.counts, "not counted") + [["result", left.call(e)], ["left", e.left.size]]
        print_block.call(name, pairs, e.left)
        puts committed if committed && apply
        exit 2
      rescue StandardError => e
        pairs += [["result", "FAILED, #{e.class}: #{e.message.squish.truncate(300)}"],
                  ["state", "no change is known to be committed; a dry run shows what is stored"]]
        print_block.call(name, pairs)
        exit 1
      end
    end

    desc "Link accounts to SNUCSE ID subjects from a CSV file: [csv_path,apply], a dry run unless apply is true"
    task :link, %i[csv_path apply] => :environment do |_task, arguments|
      head = file.call(arguments[:csv_path])
      run.call("link", arguments[:apply], arguments.extras, head) do |apply|
        SnucseId::Cutover.link!(rows: read.call(arguments[:csv_path], head, :link_rows), apply: apply)
      end
    end

    desc "Delete never-activated accounts from a CSV file: [csv_path,apply,activated_id,...], " \
         "a dry run unless apply is true"
    task :delete_accounts, %i[csv_path apply] => :environment do |_task, arguments|
      activated = arguments.extras
      head = file.call(arguments[:csv_path]) +
             [["activated accounts named", activated.size],
              ["reference columns checked", SnucseId::Cutover::Deletion::CHECKED.size]]
      # The look that follows the commit sees what is written by then and nothing later.
      run.call("delete_accounts", arguments[:apply], [], head, { committed: looked_once }) do |apply|
        rows = read.call(arguments[:csv_path], head, :delete_rows)
        SnucseId::Cutover.delete_accounts!(rows: rows, apply: apply, activated: activated)
      end
    end

    desc "Finish what a deletion left of its accounts, from the same CSV file: [csv_path,apply], " \
         "a dry run unless apply is true"
    task :delete_leftovers, %i[csv_path apply] => :environment do |_task, arguments|
      head = file.call(arguments[:csv_path])
      clean = "nothing is left under the ids without a users row"
      found = ->(error) { "left under the ids without a users row: #{leftovers.values_at(*error.kinds).join('; ')}" }
      wording = { done: { true => clean, false => clean }, left: found }
      run.call("delete_leftovers", arguments[:apply], arguments.extras, head, wording) do |apply|
        rows = read.call(arguments[:csv_path], head, :delete_rows)
        SnucseId::Cutover.delete_leftovers!(rows: rows, apply: apply)
      end
    end

    desc "Revoke every access token that is not revoked: [apply], a dry run unless apply is true"
    task :revoke_tokens, %i[apply] => :environment do |_task, arguments|
      run.call("revoke_tokens", arguments[:apply], arguments.extras, []) do |apply|
        SnucseId::Cutover.revoke_all_tokens!(apply: apply)
      end
    end
  end
end
