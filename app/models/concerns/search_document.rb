# Keeps a record's search document in step with the record after each
# commit, as Elasticsearch::Model::Callbacks does, and mends a document that
# is missing: writing it fails when the index is away as the record is
# created, and the record is stored all the same.
module SearchDocument
  extend ActiveSupport::Concern

  included do
    after_commit -> { __elasticsearch__.index_document }, on: :create
    after_commit :update_search_document, on: :update
    after_commit -> { __elasticsearch__.delete_document(ignore: 404) }, on: :destroy
  end

  private

  # A partial update needs the document; one the index lacks is written whole.
  def update_search_document
    __elasticsearch__.update_document
  rescue Elastic::Transport::Transport::Errors::NotFound => e
    raise unless e.message.include?("document_missing_exception")

    __elasticsearch__.index_document
  end
end
