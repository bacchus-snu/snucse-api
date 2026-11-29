class Api::V1::SearchController < Api::V1::ApiController
  RESULT_WINDOW = 10_000

  # The index refuses a query it cannot parse, in the action or when the view
  # reads the results. The keyword is taken to be the cause, and the refusal is
  # logged for when it was not.
  rescue_from Elastic::Transport::Transport::Errors::BadRequest do |exception|
    logger.warn("Search index refused the request: #{exception.class}: #{exception.message.truncate(500)}")
    render json: { errors: { q: "invalid" } }, status: :bad_request
  end

  api! "검색 결과를 전달한다."
  param :q, String, desc: "검색 키워드", required: true
  param :limit, Integer, desc: "검색 결과의 최대 개수, 기본값은 6", required: false, range: ParameterValidator::LIMIT
  def index
    q = params[:q]
    limit = params[:limit] || 6
    @articles = search_with_total(Article, q).per(limit).records
    comments = search_with_total(Comment, q).per(limit).records
    @comments_total = comments.total
    @comments = comments.includes(:article)
    @profiles = search_with_total(Profile, q).per(limit).records
    @tags = search_with_total(Tag, q).per(limit).records
  end

  api! "글 검색 결과를 전달한다."
  param :q, String, desc: "검색 키워드", required: true
  param :page, Integer, desc: "검색 결과 페이지의 번호, 기본값은 1", required: false, range: ParameterValidator::PAGE
  param :limit, Integer, desc: "검색 결과의 최대 개수, 기본값은 10", required: false, range: ParameterValidator::LIMIT
  def article
    q = params[:q]
    page = params[:page] || 1
    limit = params[:limit] || 10
    articles = search_with_total(Article, q).page(page).per(limit)
    return if result_window_exceeded?(articles)

    @articles = articles.records
  end

  api! "댓글 검색 결과를 전달한다."
  param :q, String, desc: "검색 키워드", required: true
  param :page, Integer, desc: "검색 결과 페이지의 번호, 기본값은 1", required: false, range: ParameterValidator::PAGE
  param :limit, Integer, desc: "검색 결과의 최대 개수, 기본값은 10", required: false, range: ParameterValidator::LIMIT
  def comment
    q = params[:q]
    page = params[:page] || 1
    limit = params[:limit] || 10
    found = search_with_total(Comment, q).page(page).per(limit)
    return if result_window_exceeded?(found)

    comments = found.records
    @comments_total = comments.total
    @comments = comments.includes(:article)
  end

  api! "프로필 검색 결과를 전달한다."
  param :q, String, desc: "검색 키워드", required: true
  param :page, Integer, desc: "검색 결과 페이지의 번호, 기본값은 1", required: false, range: ParameterValidator::PAGE
  param :limit, Integer, desc: "검색 결과의 최대 개수, 기본값은 10", required: false, range: ParameterValidator::LIMIT
  def profile
    q = params[:q]
    page = params[:page] || 1
    limit = params[:limit] || 10
    profiles = search_with_total(Profile, q).page(page).per(limit)
    return if result_window_exceeded?(profiles)

    @profiles = profiles.records
  end

  api! "태그 검색 결과를 전달한다."
  param :q, String, desc: "검색 키워드", required: true
  param :page, Integer, desc: "검색 결과 페이지의 번호, 기본값은 1", required: false, range: ParameterValidator::PAGE
  param :limit, Integer, desc: "검색 결과의 최대 개수, 기본값은 10", required: false, range: ParameterValidator::LIMIT
  def tag
    q = params[:q]
    page = params[:page] || 1
    limit = params[:limit] || 10
    tags = search_with_total(Tag, q).page(page).per(limit)
    return if result_window_exceeded?(tags)

    @tags = tags.records
  end

  private

  def search_with_total(model, query)
    model.search({query: {query_string: {query: query}}, track_total_hits: true})
  end

  # The index answers only for results up to a fixed window: the offset of the
  # page plus its size.
  def result_window_exceeded?(search)
    return false if search.offset_value + search.limit_value <= RESULT_WINDOW

    render json: { errors: { page: "invalid" } }, status: :bad_request
    true
  end
end
