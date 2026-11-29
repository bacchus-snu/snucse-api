class Api::V1::UsersController < Api::V1::ApiController
  BOOLEAN = ActiveModel::Type::Boolean.new
  skip_before_action :check_user_level
  api! "로그인한 사용자의 정보를 전달한다. 이름, 학번, 이메일은 SNUCSE ID의 값이며 없으면 null이다."
  example <<-EOS
  {
    "id": 1,
    "level": 2,
    "name": "사용자",
    "username": "username",
    "bsNumber": "2020-12345",
    "email": "user@snu.ac.kr",
    "profileImageUri": "https://www.snucse.org/files/profile_images/default",
    "renderingMode": "text"
  }
  EOS
  def me
  end

  api! "로그인한 사용자의 정보를 변경한다. 학번과 이메일은 SNUCSE ID의 값이라 보내도 무시한다."
  param :birthday, /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/, desc: "생년월일", required: false
  param :phoneNumber, /\A[0-9]{2,3}-[0-9]{3,4}-[0-9]{4}\z/, desc: "전화번호", required: false
  param :isBirthdayPublic, :bool, desc: "생년월일 공개 여부", required: false
  param :isEmailPublic, :bool, desc: "이메일 공개 여부", required: false
  param :isPhoneNumberPublic, :bool, desc: "전화번호 공개 여부", required: false
  error code: 400, desc: "생년월일이 실제 날짜가 아닌 경우"
  def update
    birthday = begin
      Date.iso8601(params[:birthday]) if params[:birthday]
    rescue ArgumentError
      return render json: { errors: { birthday: "invalid" } }, status: :bad_request
    end
    is_birthday_public = switch(:isBirthdayPublic)
    is_email_public = switch(:isEmailPublic)
    is_phone_number_public = switch(:isPhoneNumberPublic)
    # The sign-in rewrites the student number and email in the same column, so
    # the account is read again under the lock.
    @user.with_lock do
      @user.birthday = birthday if birthday
      @user.is_birthday_public = is_birthday_public unless is_birthday_public.nil?
      @user.set_information(
        phone_number: params[:phoneNumber],
        is_email_public: is_email_public,
        is_phone_number_public: is_phone_number_public
      )
      @user.save!
    end
    render json: {}
  end

  api! "자신의 프로필 이미지를 업로드한다."
  param :image, File, desc: "프로필 이미지", required: true
  error code: 400, desc: "이미지 파일이 아닌 파일을 업로드한 경우"
  def upload_profile_image
    unless params[:image].content_type.start_with? "image"
      render json: {}, status: :bad_request and return
    end
    @user.update(
      profile_image: params[:image]
    )
    render json: {}
  end

  api! "자신의 프로필 이미지를 삭제한다."
  def destroy_profile_image
    @user.remove_profile_image = true
    @user.save
    render json: {}
  end

  api! "생일인 사용자의 목록을 전달한다."
  param :date, /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/, desc: "생일인 사람의 목록을 구하는 날짜, 기본값은 오늘", required: false
  def birthday
    # TODO: 음력 생일 고려하기
    date = params[:date].to_date rescue Date.today
    @users = User.where(is_birthday_public: true, is_birthday_lunar: false).where("MONTH(birthday) = ? and DAYOFMONTH(birthday) = ?", date.month, date.day)
  end

  private

  # nil when the switch is absent, so that the stored value is kept.
  def switch(name)
    BOOLEAN.cast(params[name])
  end
end
