require 'test_helper'

class FilesControllerTest < ActionController::TestCase
  teardown do
    FileUtils.rm_rf(@store_dir) if @store_dir
  end

  def stored_attachment(content)
    Tempfile.create(["old", ".txt"]) do |file|
      file.write(content)
      file.flush
      attachment = Attachment.create!(uploader: users(:admin), article: Article.first, file: Rack::Test::UploadedFile.new(file.path, "text/plain"))
      @store_dir = Rails.root.join("uploads", "attachment", attachment.id.to_s)
      attachment
    end
  end

  def test_show_legacy_sends_the_file_of_an_attachment
    attachment = stored_attachment("old file")
    LegacyObject.create!(uid: 424_201, target: attachment)

    get :show_legacy, params: { uid: 424_201 }

    assert_response :success
    assert_equal "old file", response.body
  end

  def test_show_legacy_answers_404_for_an_unknown_uid
    get :show_legacy, params: { uid: 424_299 }

    assert_response :not_found
    assert_empty response.body
  end

  def test_show_legacy_answers_404_without_a_uid_whatever_rows_there_are
    LegacyObject.create!(uid: nil, target: stored_attachment("no uid"))

    get :show_legacy
    assert_response :not_found

    [{ uid: "" }, { uid: "12abc" }, { uid: "424201\n" }, { uid: ["424201"] }, { uid: { a: "1" } }, { uid: "9" * 30 }].each do |params|
      get :show_legacy, params: params

      assert_response :not_found, params.inspect
    end
  end

  def test_show_legacy_answers_404_for_an_object_that_is_no_attachment
    LegacyObject.create!(uid: 424_202, target: Article.first)

    get :show_legacy, params: { uid: 424_202 }

    assert_response :not_found
  end

  def test_show_legacy_answers_404_for_an_attachment_that_is_gone
    LegacyObject.create!(uid: 424_203, target_type: "Attachment", target_id: 0)

    get :show_legacy, params: { uid: 424_203 }

    assert_response :not_found
  end

  def test_show_legacy_answers_404_for_an_attachment_without_a_stored_file
    attachment = Attachment.create!(uploader: users(:admin), article: Article.first)
    LegacyObject.create!(uid: 424_204, target: attachment)

    get :show_legacy, params: { uid: 424_204 }

    assert_response :not_found
  end

  def test_show_sends_the_file_under_its_name_and_only_under_its_name
    attachment = stored_attachment("current file")

    get :show, params: { key: attachment.key, file: attachment.file_identifier }
    assert_response :success
    assert_equal "current file", response.body

    get :show, params: { key: attachment.key, file: "other.txt" }
    assert_response :not_found
  end
end
