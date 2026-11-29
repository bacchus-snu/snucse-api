require 'test_helper'

class Api::V1::SurveysControllerTest < ActionDispatch::IntegrationTest
  def survey_params(overrides = {})
    { articleId: Article.first.id, title: "설문", showResultType: "public", isAnonymous: "false",
      endTime: "2030-02-01 09:00:00",
      content: [{ question: "하나", type: "select-one", choices: ["1", "2"] },
                { question: "여럿", type: "select-many", choices: ["가", "나", "다"] }] }.merge(overrides)
  end

  def create(params)
    post "/api/v1/surveys", params: params, as: :json,
                            headers: { "Authorization" => "Token token=\"#{api_keys(:admin_key).access_token}\"" }
  end

  def test_create_stores_the_survey
    assert_difference "Survey.count", 1 do
      create(survey_params)
    end

    assert_response :created
    assert_equal survey_params[:content].map(&:deep_stringify_keys), JSON.parse(Survey.last.content)
  end

  def test_create_refuses_content_that_lacks_what_an_element_needs
    [[{ type: "select-one", choices: ["1"] }], [{ question: "하나", type: "select-one" }],
     [{ question: "", type: "select-one", choices: ["1"] }], [{ question: "하나", type: "other", choices: ["1"] }],
     [{ question: "하나", type: "select-one", choices: [1] }], ["text"]].each do |content|
      assert_no_difference "Survey.count" do
        create(survey_params(content: content))
      end

      assert_response :bad_request, content.inspect
    end
  end
end
