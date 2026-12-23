# Laravel-style validation of request params, independent of any model.
#
#   errors = Facet::Validator.check(params, title: "required|max:120",
#                                           email: "required|email",
#                                           age:   "nullable|integer|min:18")
#   if errors.any?
#     render json: { errors: errors.to_h }, status: :unprocessable_entity   # {"age" => ["must be at least 18"]}
#   end
#
# Rules: required, nullable, string, integer, numeric, boolean, accepted,
# email, url, uuid, date, alpha, alpha_num, alpha_dash, min:N, max:N,
# between:A,B, size:N, digits:N, in:a,b,c, not_in:a,b, regex:PATTERN,
# confirmed (field_confirmation must match), same:other, different:other,
# starts_with:x, ends_with:x. min/max/between/size compare numbers when
# the field also has integer or numeric, else the length of the text.
# A field that is absent or blank is only checked by `required` (and
# `accepted`); a failed `required` skips the field's other rules.
module Facet
  class ValidationFailed < Error
    attr_reader :errors
    def initialize(errors)
      @errors = errors
      super("Validation failed: " + errors.full_messages.join(", "))
    end
  end

  module Validator
    EMAIL = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
    URL = /\Ahttps?:\/\/[^\s\/$.?#].[^\s]*\z/i
    UUID = /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
    DATE = /\A\d{4}-\d{2}-\d{2}([ T]\d{2}:\d{2}(:\d{2})?)?/
    INTEGER = /\A[+-]?\d+\z/
    NUMBER = /\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/

    # Facet::Validator.check(params, title: "required|max:120")  -> Facet::Errors
    def self.check(params, rules = nil, **kw)
      errors = Errors.new
      rules.each { |field, spec| check_field(params, field.to_s, spec.to_s, errors) } unless rules.nil?
      kw.each { |field, spec| check_field(params, field.to_s, spec.to_s, errors) }
      errors
    end

    def self.valid?(params, rules = nil, **kw)
      check(params, rules, **kw).empty?
    end

    # Raises Facet::ValidationFailed (with #errors) when anything fails;
    # returns the validated fields (only those named in the rules).
    def self.validate!(params, rules = nil, **kw)
      errors = check(params, rules, **kw)
      raise ValidationFailed.new(errors) if errors.any?
      validated(params, rules, **kw)
    end

    # { "title" => "...", "age" => "42" } for the fields named in the rules that are present.
    def self.validated(params, rules = nil, **kw)
      out = { "" => "" }
      out.delete("")
      names = [""]
      names.clear
      rules.each_key { |k| names << k.to_s } unless rules.nil?
      kw.each_key { |k| names << k.to_s }
      names.each do |n|
        v = value_of(params, n)
        out[n] = v unless v.nil?
      end
      out
    end

    def self.value_of(params, field)
      v = nil
      if params.is_a?(Params)
        v = params[field]
      elsif params.is_a?(Hash)
        v = params[field]
        if v.nil? && !params.key?(field)
          # a Hash with Symbol keys: compared by name (no Symbol is made)
          params.each { |k, x| v = x if k.is_a?(Symbol) && k.to_s == field }
        end
      end
      return nil if v.nil?
      v.to_s
    end

    def self.blank?(s)
      s.nil? || s.strip.empty?
    end

    def self.check_field(params, field, spec, errors)
      rules = spec.split("|").map(&:strip).reject(&:empty?)
      value = value_of(params, field)
      names = rules.map { |r| r.split(":", 2)[0].to_s }
      numeric = names.include?("integer") || names.include?("numeric")
      if blank?(value)
        errors.add(field, "is required") if names.include?("required")
        errors.add(field, "must be accepted") if names.include?("accepted") && !names.include?("required")
        return
      end
      s = value.to_s
      rules.each do |rule|
        i = rule.index(":")
        name = i ? rule[0, i].to_s : rule
        arg = i ? rule[(i + 1)..].to_s : ""
        msg = rule_error(name, arg, s, numeric, params, field)
        unless msg.empty?
          errors.add(field, msg)
          break if name == "integer" || name == "numeric"
        end
      end
    end

    # "" when the value passes the rule, else the message.
    def self.rule_error(name, arg, s, numeric, params, field)
      case name
      when "required", "nullable", "string", "sometimes", "bail", "present"
        ""
      when "integer"
        s.strip.match?(INTEGER) ? "" : "must be an integer"
      when "numeric"
        s.strip.match?(NUMBER) ? "" : "must be a number"
      when "boolean"
        ["1", "0", "true", "false"].include?(s.strip.downcase) ? "" : "must be true or false"
      when "accepted"
        ["1", "yes", "on", "true"].include?(s.strip.downcase) ? "" : "must be accepted"
      when "email"
        s.strip.match?(EMAIL) ? "" : "must be a valid email address"
      when "url"
        s.strip.match?(URL) ? "" : "must be a valid URL"
      when "uuid"
        s.strip.match?(UUID) ? "" : "must be a valid UUID"
      when "date"
        s.strip.match?(DATE) ? "" : "must be a valid date"
      when "alpha"
        s.match?(/\A[[:alpha:]]+\z/) ? "" : "may only contain letters"
      when "alpha_num"
        s.match?(/\A[[:alnum:]]+\z/) ? "" : "may only contain letters and numbers"
      when "alpha_dash"
        s.match?(/\A[[:alnum:]_-]+\z/) ? "" : "may only contain letters, numbers, dashes and underscores"
      when "min"
        if numeric
          s.to_f >= arg.to_f ? "" : "must be at least #{arg}"
        else
          s.length >= arg.to_i ? "" : "must be at least #{arg} characters"
        end
      when "max"
        if numeric
          s.to_f <= arg.to_f ? "" : "must not be greater than #{arg}"
        else
          s.length <= arg.to_i ? "" : "must not be greater than #{arg} characters"
        end
      when "between"
        lo = arg.split(",")[0].to_s
        hi = arg.split(",")[1].to_s
        if numeric
          s.to_f >= lo.to_f && s.to_f <= hi.to_f ? "" : "must be between #{lo} and #{hi}"
        else
          s.length >= lo.to_i && s.length <= hi.to_i ? "" : "must be between #{lo} and #{hi} characters"
        end
      when "size"
        if numeric
          s.to_f == arg.to_f ? "" : "must be #{arg}"
        else
          s.length == arg.to_i ? "" : "must be #{arg} characters"
        end
      when "digits"
        s.match?(/\A\d+\z/) && s.length == arg.to_i ? "" : "must be #{arg} digits"
      when "in"
        arg.split(",").map(&:strip).include?(s) ? "" : "must be one of: #{arg.split(",").map(&:strip).join(", ")}"
      when "not_in"
        arg.split(",").map(&:strip).include?(s) ? "is invalid" : ""
      when "regex"
        pat = arg
        pat = pat[1, pat.length - 2].to_s if pat.length >= 2 && pat.start_with?("/") && pat.end_with?("/")
        Regexp.new(pat).match?(s) ? "" : "is invalid"
      when "confirmed"
        value_of(params, field + "_confirmation") == s ? "" : "confirmation does not match"
      when "same"
        value_of(params, arg) == s ? "" : "must match #{arg.tr("_", " ")}"
      when "different"
        value_of(params, arg) == s ? "must be different from #{arg.tr("_", " ")}" : ""
      when "starts_with"
        arg.split(",").any? { |p| s.start_with?(p) } ? "" : "must start with one of: #{arg.split(",").join(", ")}"
      when "ends_with"
        arg.split(",").any? { |p| s.end_with?(p) } ? "" : "must end with one of: #{arg.split(",").join(", ")}"
      else
        raise Error, "unknown validation rule #{name.inspect} for #{field}"
      end
    end
  end
end
