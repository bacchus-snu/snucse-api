require "test_helper"

# A record's search document can be missing: writing it fails when the index
# is away as the record is created, and the record is stored all the same.
# Every indexed model then writes the whole document at its next update
# instead of a partial update that would find nothing, and a deletion finds
# nothing left to remove.
class SearchDocumentTest < ActiveSupport::TestCase
  # A comment comes before its article, which its deletion counts down.
  INDEXED = [Comment, Article, Tag, Profile].freeze
  CHANGED = { Article => :title, Comment => :content, Tag => :name, Profile => :description }.freeze

  setup do
    INDEXED.each { |model| reset_search_index(model) }
  end

  def client
    Elasticsearch::Model.client
  end

  def record_of(model)
    model == Tag ? Tag.create!(name: "search-document", creator: users(:admin)) : model.first
  end

  def indexed?(record)
    client.exists(index: record.class.index_name, id: record.id)
  end

  def source(record)
    client.get(index: record.class.index_name, id: record.id)["_source"]
  end

  def lose_document(record)
    client.delete(index: record.class.index_name, id: record.id, refresh: true)
    assert_not indexed?(record)
  end

  # The requests sent to the index while the block runs, as [action, id].
  def requests_to_the_index
    sent = []
    actions = %i[index update delete]
    actions.each do |action|
      client.define_singleton_method(action) do |*arguments, **options|
        sent << [action, arguments.first&.fetch(:id, nil)]
        super(*arguments, **options)
      end
    end
    yield
    sent
  ensure
    actions.each { |action| client.singleton_class.send(:remove_method, action) }
  end

  def change(record)
    record.update!(CHANGED.fetch(record.class) => "바뀐 #{record.class.name.downcase}")
  end

  def test_an_update_writes_the_whole_document_that_the_index_lacks
    INDEXED.each do |model|
      record = record_of(model)
      lose_document(record)

      sent = requests_to_the_index { change(record) }

      assert_equal [[:update, record.id], [:index, record.id]], sent, model.name
      assert_equal record.as_indexed_json, source(record), model.name
      assert_equal "바뀐 #{model.name.downcase}", source(record)[CHANGED.fetch(model).to_s], model.name
    end
  end

  def test_an_update_of_a_document_in_the_index_stays_partial
    INDEXED.each do |model|
      record = record_of(model)
      client.indices.refresh(index: model.index_name)

      sent = requests_to_the_index { change(record) }

      assert_equal [[:update, record.id]], sent, model.name
      assert_equal "바뀐 #{model.name.downcase}", source(record)[CHANGED.fetch(model).to_s], model.name
    end
  end

  def test_a_deletion_finds_nothing_left_to_remove
    INDEXED.each do |model|
      record = record_of(model)
      lose_document(record)

      sent = requests_to_the_index { record.destroy! }

      assert_equal [[:delete, record.id]], sent, model.name
      assert_not model.exists?(record.id), model.name
    end
  end

  def test_a_deletion_removes_the_document
    INDEXED.each do |model|
      record = record_of(model)
      assert indexed?(record), model.name

      record.destroy!

      assert_not indexed?(record), model.name
    end
  end

  # Nothing but a missing document is mended: an index that is away, or a
  # whole index that is missing, fails the update as before.
  def test_other_failures_of_an_update_are_raised
    record = record_of(Profile)
    failures = [Faraday::ConnectionFailed.new("the index is away"),
                Elastic::Transport::Transport::Errors::NotFound.new(
                  '[404] {"error"=>{"type"=>"index_not_found_exception", "reason"=>"no such index [profiles]"}, "status"=>404}'
                )]

    failures.each do |failure|
      sent = []
      client.define_singleton_method(:update) { |*| raise failure }
      client.define_singleton_method(:index) { |*arguments, **options| sent << :index; super(*arguments, **options) }

      assert_raises(failure.class) { change(record) }
      assert_empty sent, failure.class.name
    ensure
      %i[update index].each { |action| client.singleton_class.send(:remove_method, action) }
    end
  end

  def test_an_index_that_is_away_fails_a_deletion_as_before
    record = record_of(Article)
    client.define_singleton_method(:delete) { |*| raise Faraday::ConnectionFailed, "the index is away" }

    assert_raises(Faraday::ConnectionFailed) { record.destroy! }
  ensure
    client.singleton_class.send(:remove_method, :delete)
  end
end
