require 'test_helper'

# Every parameter an endpoint declares with a regular expression: it takes a
# string that matches as a whole, and anything else is a 400, never a 500 and
# never a value with something behind a line break.
class Api::V1::RegexpParametersTest < ActionDispatch::IntegrationTest
  # name, verb, path, whether it needs a token, a request that passes, the
  # status of that request, and the parameters that carry a pattern.
  def endpoints
    [
      { name: "users#sign_up", verb: :post, path: "/api/v1/users/sign_up", token: false, status: 200,
        valid: { username: "newbie", password: "secret", name: "새내기", birthday: "2000-01-01",
                 bsNumber: "2020-12345", phoneNumber: "010-1234-5678" },
        patterns: %i[username birthday bsNumber phoneNumber] },
      { name: "users#update", verb: :put, path: "/api/v1/users/update", token: true, status: 200,
        valid: { birthday: "1999-12-31", phoneNumber: "02-123-4567" },
        patterns: %i[birthday phoneNumber] },
      { name: "users#birthday", verb: :get, path: "/api/v1/users/birthday", token: true, status: 200,
        valid: { date: "2020-01-01" }, patterns: %i[date] },
      { name: "profiles#create", verb: :post, path: "/api/v1/profiles", token: true, status: 201,
        valid: { id: "newgroup", name: "모임", description: "소개", renderingMode: "md" }, patterns: %i[id] },
      { name: "surveys#create", verb: :post, path: "/api/v1/surveys", token: true, status: 201,
        valid: { articleId: Article.first.id, title: "설문", showResultType: "public", isAnonymous: "false",
                 startTime: "2030-01-01 09:00:00", endTime: "2030-02-01 09:00:00",
                 content: [{ question: "하나", type: "select-one", choices: ["1", "2"] }] },
        patterns: %i[startTime endTime] }
    ]
  end

  def send_request(endpoint, params)
    headers = endpoint[:token] ? { "Authorization" => "Token token=\"#{api_keys(:admin_key).access_token}\"" } : {}
    if endpoint[:verb] == :get
      process(:get, endpoint[:path], params: params, headers: headers)
    else
      process(endpoint[:verb], endpoint[:path], params: params, headers: headers, as: :json)
    end
  end

  def bad_values(valid)
    [["x"], ["x", valid], { "a" => valid }, 5, 1.5, true, "#{valid}\n", "#{valid}\n<b>anything</b>",
     "anything\n#{valid}", "#{valid}\r\n#{valid}"]
  end

  def test_parameters_with_a_pattern_take_matching_strings_only
    endpoints.each do |endpoint|
      endpoint[:patterns].each do |name|
        bad_values(endpoint[:valid][name]).each do |bad|
          send_request(endpoint, endpoint[:valid].merge(name => bad))

          assert_response :bad_request, "#{endpoint[:name]} #{name}: #{bad.inspect}"
          assert_equal({ "errors" => { name.to_s => "invalid" } }, JSON.parse(response.body),
                       "#{endpoint[:name]} #{name}: #{bad.inspect}")
        end
      end
    end
  end

  def test_parameters_with_a_pattern_still_take_what_matches
    endpoints.each do |endpoint|
      send_request(endpoint, endpoint[:valid])

      assert_equal endpoint[:status], response.status, "#{endpoint[:name]}: #{response.body}"
    end
  end

  def test_nothing_with_a_line_break_is_stored
    send_request(endpoints.first, endpoints.first[:valid].merge(phoneNumber: "010-1234-5678\n<b>x</b>"))
    assert_response :bad_request
    assert_nil User.find_by(username: "newbie")

    send_request(endpoints.second, { phoneNumber: "010-1234-5678\n<b>x</b>" })
    assert_response :bad_request
    assert_nil users(:admin).reload.information
  end
end
