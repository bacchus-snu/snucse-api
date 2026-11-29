module ParameterValidator
  # The one spelling of an integer that every consumer reads alike: a leading
  # zero makes Integer() read octal, and a plus sign is ignored by pagination.
  INTEGER = /\A(?:0|-?[1-9][0-9]*)\z/
  DECIMAL = /\A[-+]?[0-9]+(\.[0-9]*)?\z/
  # What a record id, a count, a page number, a number of days and a share in
  # percent may be: the bounds keep the value inside what the database accepts.
  ID = 0..2_147_483_647
  LIMIT = 0..1000
  PAGE = 1..1_000_000
  DAYS = 0..3650
  PERCENT = 0..100

  # Matches all of a string that has a valid encoding; anything else does not
  # match, where =~ and match? would raise.
  def self.text_matches?(value, pattern)
    value.is_a?(String) && value.valid_encoding? && value.match?(pattern)
  end

  # A declared pattern is matched against a string only, and against all of
  # it, whatever anchors it carries.
  class RegexpValidator < Apipie::Validator::BaseValidator
    attr_reader :regexp

    def initialize(param_description, argument)
      super(param_description)
      @regexp = argument
      # A comment in an extended pattern runs to the end of its line.
      newline = "\n" if (argument.options & Regexp::EXTENDED) != 0
      @whole = Regexp.new("\\A(?:#{argument.source}#{newline})\\z", argument.options)
    end

    def validate(value)
      ParameterValidator.text_matches?(value, @whole)
    end

    def self.build(param_description, argument, options, block)
      new(param_description, argument) if argument.is_a?(Regexp)
    end

    def description
      "Must be a string that matches the regular expression #{format_description_value("/#{@regexp.source}/")} as a whole."
    end
  end
  class NonemptyStringValidator < Apipie::Validator::BaseValidator
    def initialize(param_description, argument)
      super(param_description)
    end

    def validate(value)
      value.is_a? String and not value.empty?
    end

    def self.build(param_description, argument, options, block)
      # Apipie builds the validator of an array's item type without options.
      if argument == String and options && options[:empty] == false
        self.new(param_description, argument)
      end
    end

    def description
      "Must be non-empty string."
    end
  end
  # An integer, as a number or as the digits of a string. With range: the
  # value has to lie in it.
  class IntegerValidator < Apipie::Validator::BaseValidator
    def initialize(param_description, argument, range = nil)
      super(param_description)
      @type = argument
      @range = range
    end

    def validate(value)
      return false if value.nil?
      text = value.to_s
      ParameterValidator.text_matches?(text, INTEGER) && (@range.nil? || @range.cover?(text.to_i))
    end

    def self.build(param_description, argument, options, block)
      if argument == Integer
        self.new(param_description, argument, options && options[:range])
      end
    end

    def description
      @range ? "Must be #{@type} from #{@range.begin} to #{@range.end}." : "Must be #{@type}."
    end
  end
  # A decimal number, as a number or as a string. With range: the value has to
  # lie in it.
  class FloatValidator < Apipie::Validator::BaseValidator
    def initialize(param_description, argument, range = nil)
      super(param_description)
      @type = argument
      @range = range
    end

    def validate(value)
      return false if value.nil?
      text = value.to_s
      ParameterValidator.text_matches?(text, DECIMAL) && (@range.nil? || @range.cover?(text.to_f))
    end

    def self.build(param_description, argument, options, block)
      if argument == Float
        self.new(param_description, argument, options && options[:range])
      end
    end

    def description
      @range ? "Must be #{@type} from #{@range.begin} to #{@range.end}." : "Must be #{@type}."
    end
  end
  class IntegerArrayValidator < Apipie::Validator::BaseValidator
    def initialize(param_description, argument)
      super(param_description)
      @type = argument
    end

    def validate(value)
      return false unless value.is_a?(Array)
      value.all? do |v|
        ParameterValidator.text_matches?(v.to_s, INTEGER)
      end
    end

    def self.build(param_description, argument, options, block)
      if argument == Array and options && options[:of] == Integer
        self.new(param_description, argument)
      end
    end

    def description
      "Must be #{@type}."
    end
  end
  class FileValidator < Apipie::Validator::BaseValidator
    def initialize(param_description, argument)
      super(param_description)
      @type = argument
    end

    def validate(value)
      value.is_a?(Rack::Test::UploadedFile) || value.is_a?(ActionDispatch::Http::UploadedFile)
    end

    def self.build(param_description, argument, options, block)
      if argument == File
        self.new(param_description, argument)
      end
    end

    def description
      "Must be #{@type}."
    end
  end
  class FileArrayValidator < Apipie::Validator::BaseValidator
    def initialize(param_description, argument)
      super(param_description)
      @type = argument
    end

    def validate(value)
      return false unless value.is_a?(Array)
      value.all? do |v|
        v.is_a?(Rack::Test::UploadedFile) || v.is_a?(ActionDispatch::Http::UploadedFile)
      end
    end

    def self.build(param_description, argument, options, block)
      if argument == Array and options && options[:of] == File
        self.new(param_description, argument)
      end
    end

    def description
      "Must be #{@type}."
    end
  end
end
