require 'test_helper'

class Api::V1::CommentsControllerTest < ActionController::TestCase
  setup do
    reset_search_index(Comment)
  end

  test "[comments#list] 필수 parameter가 없는 경우 실패" do
    set_access_token
    get :index
    assert_response :bad_request
  end

  test "[comments#list] 댓글 목록을 가져옴" do
    set_access_token
    article = Article.last
    get :index, params: {articleId: article.id}, format: :json
    assert_response :success
    response = JSON.parse @response.body
    assert_equal response["comments"].size, article.comments.size
  end

  test "[comments#show] 특정 댓글을 조회" do
    set_access_token
    comment = Comment.last
    get :show, params: {id: comment.id}, format: :json
    assert_response :success
    response = JSON.parse @response.body
    assert_equal response["id"], comment.id
  end

  test "[comments#create] 필수 parameter가 없는 경우 실패" do
    set_access_token
    article = Article.last
    post :create, params: {content: "content"}
    assert_response :bad_request
    post :create, params: {article_id: article.id}
    assert_response :bad_request
  end

  test "[comments#create] 댓글 생성" do
    set_access_token
    article = Article.last
    content = "contentcontent"
    post :create, params: {articleId: article.id, content: content}, format: :json
    assert_response :success
    response = JSON.parse @response.body
    comment = Comment.find(response["id"])
    assert_equal content, comment.content
  end

  test "[comments#update] 존재하지 않는 댓글을 수정하려고 하는 경우 실패" do
    set_access_token
    comment_id = Comment.last.id + 1
    put :update, params: {id: comment_id, content: "content"}
    assert_response :not_found
  end

  test "[comments#update] 자신이 작성하지 않은 댓글을 수정하려고 하는 경우 실패" do
    set_access_token
    comment = Comment.create(
      writer: User.last,
      article: Article.last,
      content: "content"
    )
    put :update, params: {id: comment.id, content: "content"}
    assert_response :unauthorized
  end

  test "[comments#update] 필수 parameter가 없는 경우 실패" do
    set_access_token
    comment_id = Comment.last.id
    put :update, params: {id: comment_id}
    assert_response :bad_request
  end

  test "[comments#update] 댓글 수정" do
    set_access_token
    comment_id = Comment.last.id
    content = "content2"
    put :update, params: {id: comment_id, content: content}, format: :json
    assert_response :success
    comment = Comment.find(comment_id)
    assert_equal content, comment.content
  end

  test "[comments#destroy] 존재하지 않는 글을 삭제하려고 하는 경우 실패" do
    comment_id = Comment.last.id + 1
    set_access_token
    delete :destroy, params: {id: comment_id}
    assert_response :not_found
  end

  test "[comments#destroy] 자신이 작성하지 않은 글을 삭제하려고 하는 경우 실패" do
    comment = Comment.create(
      writer: User.last,
      article: Article.last,
      content: "content"
    )
    set_access_token
    delete :destroy, params: {id: comment.id}
    assert_response :unauthorized
  end

  test "[comments#destroy] 글 삭제" do
    set_access_token
    comment_id = Comment.last.id
    delete :destroy, params: {id: comment_id}
    assert_response :success
    assert Comment.where(id: comment_id).empty?
  end

  test "[comments#recommend] first recommendation succeeds" do
    set_access_token
    comment_id = Comment.last.id
    post :recommend, params: {id: comment_id}, format: :json
    assert_response :success
    post :recommend, params: {id: comment_id}, format: :json
    assert_response :bad_request
  end

  def test_create_reply_counts_it_on_its_parent
    set_access_token
    article = Article.last
    parent = Comment.create!(writer: User.last, article: article, content: "parent")

    assert_difference "Comment.count", 1 do
      post :create, params: { articleId: article.id, parentCommentId: parent.id, content: "reply" }, format: :json
    end

    assert_response :created
    assert_equal 1, parent.reload.reply_count
    assert_equal parent.id, Comment.last.parent_comment_id
  end

  def test_create_reply_to_a_comment_that_does_not_exist_answers_404
    set_access_token
    article = Article.last
    missing = Comment.maximum(:id).to_i + 1000

    assert_no_difference ["Comment.count", "Activity.count"] do
      post :create, params: { articleId: article.id, parentCommentId: missing, content: "reply" }, format: :json
    end

    assert_response :not_found
    assert_equal({}, JSON.parse(@response.body))
  end
end
