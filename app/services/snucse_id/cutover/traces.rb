module SnucseId
  module Cutover
    # What the database and the stores beside it keep of an account, and how
    # the runs that delete accounts look for it and remove it.
    module Traces
      # Rows that are an account's own and go with it, by the column that
      # names the account.
      OWN = { "api_keys" => "user_id", "follows" => "user_id" }.freeze
      # Columns that name an account in a row that is not its own.
      NAMING_A_USER = [
        %w[activities actor_id], %w[article_tags writer_id], %w[articles writer_id], %w[attachments uploader_id],
        %w[comments writer_id], %w[contacts contact_id], %w[contacts user_id], %w[favorite_articles user_id],
        %w[image_tags writer_id], %w[messages receiver_id], %w[messages sender_id], %w[profile_comments writer_id],
        %w[profile_tags writer_id], %w[surveys creator_id], %w[tag_relations writer_id], %w[tags creator_id],
        %w[votes voter_id]
      ].freeze
      # The column that names the account a profile belongs to. The personal
      # profile of an account goes with it; any other profile refuses the run.
      ADMINISTERING = %w[profiles admin_id].freeze
      NAMING_A_PROFILE = [
        %w[activities profile_id], %w[articles_profiles profile_id], %w[follows profile_id],
        %w[profile_comments profile_id], %w[profile_tags profile_id]
      ].freeze
      # Pairs of columns, <name>_type and <name>_id, that name a record of any
      # kind.
      NAMING_BY_TYPE = [%w[activities target], %w[legacy_objects target]].freeze
      # Columns named like references that name neither an account nor a
      # profile.
      NAMING_NEITHER = [
        %w[activities article_id], %w[article_tags article_id], %w[article_tags tag_id],
        %w[articles_profiles article_id], %w[attachments article_id], %w[comments article_id],
        %w[comments parent_comment_id], %w[favorite_articles article_id], %w[image_tags attachment_id],
        %w[image_tags tag_id], %w[profile_comments parent_comment_id], %w[profile_tags tag_id],
        %w[recommendation_counts article_id], %w[surveys article_id], %w[tag_relations related_tag_id],
        %w[tag_relations tag_id], %w[votes survey_id]
      ].freeze

      # The columns searched for a row that refers to an account or to its
      # personal profile.
      CHECKED = (NAMING_A_USER + [ADMINISTERING] + NAMING_A_PROFILE +
                 NAMING_BY_TYPE.map { |table, name| [table, "#{name}_id"] }).freeze
      # Every column named like a reference whose meaning the runs can tell.
      # A database that has another is not the one these lists were written
      # for, and a run refuses it.
      KNOWN = (CHECKED + OWN.to_a + NAMING_NEITHER).freeze

      private

      def refuse_unknown_references
        unknown = ApplicationRecord.with_connection do |connection|
          connection.tables.flat_map do |table|
            connection.columns(table).map(&:name).select { |name| name.end_with?("_id") }.map { |name| [table, name] }
          end - KNOWN
        end
        unknown.each { |table, column| refuse(nil, "#{table}.#{column} is a reference this run does not know") }
      end

      # The columns that name a record of `model` by type and id, each with
      # the condition that its row names that type.
      def typed(model)
        NAMING_BY_TYPE.map { |table, name| [table, "#{name}_id", { "#{name}_type" => model.polymorphic_name }] }
      end

      # Every column in which a row may name an account, the rows that are
      # the account's own included.
      def columns_naming_a_user
        NAMING_A_USER + OWN.to_a + [ADMINISTERING] + typed(User)
      end

      def columns_naming_a_profile
        NAMING_A_PROFILE + typed(Profile)
      end

      # Tells in `left` each of `columns` in which rows name one of `ids`
      # now, with the id and the number of its rows, and adds those rows to
      # `found` by their table, so that a row that names two of them is told
      # twice and found once.
      def tell_rows_naming(columns, ids, what, left, found)
        columns.each do |table, column, conditions|
          naming = rows_of(table).where(conditions || {}).where(column => ids).order(:id).pluck(column, :id)
          naming.group_by(&:first).each do |id, rows|
            found[table].merge(rows.map(&:last))
            left << "#{table}.#{column} names the deleted #{what} #{id} in #{rows.size} row(s)"
          end
        end
      end

      # Which of the accounts have a rendering mode stored: 1 by the id of
      # each that has.
      def rendering_modes(user_ids)
        user_ids.each_slice(500).flat_map do |ids|
          ids.zip($redis.mget(*keys_of(ids))).filter_map { |id, mode| [id, 1] if mode }
        end.to_h
      rescue StandardError => e
        refuse(nil, "the rendering modes cannot be read (#{e.class})")
        {}
      end

      def remove_rendering_modes(user_ids, left)
        keys_of(user_ids).each_slice(500).sum { |keys| $redis.del(*keys) }
      rescue StandardError => e
        left << "Redis keys (#{e.class}): #{keys_of(user_ids).join(' ')}"
        0
      end

      # Profiles are deleted without the callbacks of the model, so their
      # documents are removed here. One that is absent already is not left.
      def remove_index_documents(profile_ids, left)
        return 0 if profile_ids.empty?

        deletions = profile_ids.map { |id| { delete: { _index: Profile.index_name, _id: id } } }
        results = index.bulk(body: deletions)["items"].map { |item| item.fetch("delete") }
        failed = results.select { |result| result["error"] }
        if failed.any?
          ids = failed.map { |result| result["_id"] }.join(" ")
          left << "profile index documents (#{failed.first.dig('error', 'type')}): #{ids}"
        end
        results.count { |result| result["result"] == "deleted" }
      rescue StandardError => e
        left << "profile index documents (#{e.class}): #{profile_ids.join(' ')}"
        0
      end

      def keys_of(user_ids)
        user_ids.map { |id| "user:#{id}:rendering_mode" }
      end

      def index
        Profile.__elasticsearch__.client
      end

      # The rows of a table as they are stored, apart from the scopes of any
      # model.
      def rows_of(table)
        (@tables ||= {})[table] ||= Class.new(ApplicationRecord) do
          self.table_name = table
          self.inheritance_column = nil
        end
      end
    end
  end
end
