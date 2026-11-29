require "test_helper"

class ParameterValidatorTest < ActiveSupport::TestCase
  BROKEN = "1\xFF".dup.force_encoding(Encoding::UTF_8).freeze

  def valid?(argument, value, **options)
    Apipie::Validator::BaseValidator.find(nil, argument, options, nil).valid?(value)
  end

  # Every parameter of every controller, nested ones included.
  def declared_parameters
    Rails.application.eager_load!
    walk = ->(params) { params.flat_map { |param| [param, *walk.call(Array(param.validator.params_ordered))] } }
    Apipie.resource_descriptions.values.flat_map(&:values).flat_map(&:method_descriptions)
          .flat_map { |method| walk.call(method.params_ordered) }
  end

  def test_the_module_is_loaded_before_any_controller_declares_a_parameter
    assert VALIDATORS_REGISTERED_AT_BOOT
  end

  def test_a_regexp_declaration_gets_the_validator_that_wants_a_string
    assert_instance_of ParameterValidator::RegexpValidator, Apipie::Validator::BaseValidator.find(nil, /\Aa\z/, {}, nil)
  end

  def test_no_declared_parameter_is_bound_to_apipies_own_regexp_validator
    parameters = declared_parameters

    assert_operator parameters.size, :>, 100
    assert_empty parameters.select { |param| param.validator.instance_of?(Apipie::Validator::RegexpValidator) }
                           .map(&:full_name)
    assert_operator parameters.count { |param| param.validator.instance_of?(ParameterValidator::RegexpValidator) }, :>=, 10
  end

  def test_every_declared_pattern_is_anchored_to_the_whole_value
    declared_parameters.map(&:validator).grep(ParameterValidator::RegexpValidator).each do |validator|
      source = validator.regexp.source

      assert source.start_with?("\\A") && source.end_with?("\\z"), validator.param_name.to_s + ": " + source
    end
  end

  def test_every_declared_integer_refuses_a_negative_and_an_oversized_number
    integers = declared_parameters.select { |param| param.validator.instance_of?(ParameterValidator::IntegerValidator) }

    assert_operator integers.size, :>=, 31
    integers.each do |param|
      ["-1", "9" * 30, "-" + "9" * 30].each do |value|
        assert_not param.validator.valid?(value), "#{param.full_name} takes #{value}"
      end
    end
  end

  def test_every_declared_percentage_is_bounded
    percentages = declared_parameters.select { |param| param.validator.instance_of?(ParameterValidator::FloatValidator) }

    assert_operator percentages.size, :>=, 4
    percentages.each do |param|
      ["-1", "100.5", "9" * 40, "9" * 400].each do |value|
        assert_not param.validator.valid?(value), "#{param.full_name} takes #{value}"
      end
    end
  end

  def test_every_declared_count_page_and_offset_is_an_integer
    parameters = declared_parameters.select { |param| %w[limit page offset].include?(param.name.to_s) }

    assert_operator parameters.size, :>=, 16
    assert_empty parameters.reject { |param| param.validator.instance_of?(ParameterValidator::IntegerValidator) }
                           .map(&:full_name)
  end

  def test_regexp_validator_takes_a_string_that_matches_as_a_whole
    pattern = /\A[0-9]{4}-[0-9]{2}\z/

    assert valid?(pattern, "2020-01")
    [nil, 5, 1.5, true, false, [], ["2020-01"], {}, { "a" => "2020-01" }, :"2020-01", "2020-1", "2020-01\n",
     "2020-01\n<b>x</b>", "x\n2020-01", " 2020-01", ""].each do |value|
      assert_not valid?(pattern, value), value.inspect
    end
  end

  def test_regexp_validator_matches_the_whole_value_whatever_the_pattern_carries
    assert valid?(/^a$/, "a")
    ["a\nb", "a\n", "b\na", "ba", "ab", ""].each { |value| assert_not valid?(/^a$/, value), value.inspect }

    assert valid?(/a/, "a")
    ["xxaxx", "ax", "xa", "a\n"].each { |value| assert_not valid?(/a/, value), value.inspect }

    assert valid?(/a|b/, "b")
    assert_not valid?(/a|b/, "ab")

    assert valid?(/A/i, "a")
    assert valid?(/a # a letter/x, "a")
    ["a\nb", "a # a letter"].each { |value| assert_not valid?(/a # a letter/x, value), value.inspect }
  end

  def test_regexp_validator_describes_the_pattern_as_declared
    validator = Apipie::Validator::BaseValidator.find(nil, /^a$/, {}, nil)

    assert_includes validator.description, "/^a$/"
    assert_equal(/^a$/, validator.regexp)
  end

  def test_regexp_validator_refuses_a_string_that_is_no_text
    assert_not valid?(/\Aa\z/, "a\xFF".dup.force_encoding(Encoding::UTF_8))
  end

  def test_integer_validator_takes_the_one_spelling_of_a_whole_integer
    ["5", "-5", "0", "10", "2147483647", 5, 0, -5].each { |value| assert valid?(Integer, value), value.inspect }
    ["5\nabc", "abc\n5", "5\n", "5.5", "", nil, [5], { "a" => 5 }, "5 ", BROKEN, "+5", "007", "08", "010", "00", "-0",
     "-05", "+0", " 5", "0x10", "1e3", "1_000"].each do |value|
      assert_not valid?(Integer, value), value.inspect
    end
  end

  def test_integer_validator_is_built_without_options
    validator = ParameterValidator::IntegerValidator.build(nil, Integer, nil, nil)

    assert validator.valid?("-1")
    assert validator.valid?("9" * 30)
    assert_not validator.valid?("08")
  end

  def test_integer_validator_with_a_range_takes_integers_in_it_only
    ["0", "10", "5", 5].each { |value| assert valid?(Integer, value, range: 0..10), value.inspect }
    ["-1", "11", "9" * 30, "-" + "9" * 30, 11, -1, "5\n", "x", "+5", "007", "08"].each do |value|
      assert_not valid?(Integer, value, range: 0..10), value.inspect
    end
    assert valid?(Integer, "-1")
  end

  def test_float_validator_with_a_range_takes_numbers_in_it_only
    ["0", "100", "12.5", 12.5, 0, "0.0"].each { |value| assert valid?(Float, value, range: 0..100), value.inspect }
    ["-1", "-0.5", "100.5", "101", "9" * 40, "9" * 400, "-" + "9" * 400, "5\n"].each do |value|
      assert_not valid?(Float, value, range: 0..100), value.inspect
    end
    assert valid?(Float, "-1")
    assert ParameterValidator::FloatValidator.build(nil, Float, nil, nil).valid?("1" * 400)
  end

  def test_float_validator_takes_whole_numbers_only
    ["5", "-5.5", "5.", 5, 5.5].each { |value| assert valid?(Float, value), value.inspect }
    ["5\nabc", "abc\n5.5", "5.5\n", "", nil, [5.5], "5.5.5", BROKEN].each do |value|
      assert_not valid?(Float, value), value.inspect
    end
  end

  # Apipie asks for the validator of an array's item type without any options.
  def test_validators_are_found_for_the_item_type_of_an_array
    assert_nothing_raised { Apipie::Validator::BaseValidator.find("", String, nil, nil) }
    assert valid?(Array, ["a", "b"], of: String)
    assert_not valid?(Array, ["a", 1], of: String)
  end

  def test_array_validators_build_without_options
    assert_nil ParameterValidator::IntegerArrayValidator.build(nil, Array, nil, nil)
    assert_nil ParameterValidator::FileArrayValidator.build(nil, Array, nil, nil)
    assert_nil ParameterValidator::NonemptyStringValidator.build(nil, String, nil, nil)
  end

  def test_integer_array_validator_takes_arrays_of_whole_integers_only
    assert valid?(Array, ["1", 2, "-3", "0"], of: Integer)
    [["1", "2\nabc"], ["x\n1"], ["1\n"], [BROKEN], "1", ["08"], ["+1"], ["007"], ["-0"]].each do |value|
      assert_not valid?(Array, value, of: Integer), value.inspect
    end
  end
end
