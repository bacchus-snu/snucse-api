require 'test_helper'

class Api::V1::ProfileCommentsControllerTest < ActionController::TestCase
  test "[profile_comments#recommend] first recommendation succeeds" do
    set_access_token
    profile_comment = ProfileComment.create(
      writer: User.first,
      profile: Profile.last,
      content: "content"
    )
    post :recommend, params: {id: profile_comment.id}, format: :json
    assert_response :success
    post :recommend, params: {id: profile_comment.id}, format: :json
    assert_response :bad_request
  end

  def test_create_reply_counts_it_on_its_parent
    set_access_token
    profile = profiles(:_16)
    parent = ProfileComment.create!(writer: users(:other), profile: profile, content: "parent")

    assert_difference "ProfileComment.count", 1 do
      post :create, params: { profileId: profile.sid, parentCommentId: parent.id, content: "reply" }, format: :json
    end

    assert_response :created
    assert_equal 1, parent.reload.reply_count
    assert_equal parent.id, ProfileComment.last.parent_comment_id
  end

  def test_create_reply_to_a_comment_that_does_not_exist_answers_404
    set_access_token
    missing = ProfileComment.maximum(:id).to_i + 1000

    assert_no_difference ["ProfileComment.count", "Activity.count"] do
      post :create, params: { profileId: "_16", parentCommentId: missing, content: "reply" }, format: :json
    end

    assert_response :not_found
    assert_equal({}, JSON.parse(@response.body))
  end
end
