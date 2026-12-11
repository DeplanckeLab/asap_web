# frozen_string_literal: true

module Scfair
  # Values read from an uploaded file come back in the report: quoted in messages ("found #{value.inspect}") and
  # listed with the checks (stored field_values). An uns string can be any length, so what is echoed is capped: a
  # quoted value in a message at QUOTED_LIMIT characters, a whole message at MESSAGE_LIMIT, a stored value at
  # VALUE_LIMIT. Validators still see the full values.
  module EchoCap
    QUOTED_LIMIT = 200
    MESSAGE_LIMIT = 2_000
    VALUE_LIMIT = 2_000
    QUOTED = /"(?:[^"\\]|\\.)*"/

    module_function

    def message(text)
      return text unless text.is_a?(String) && text.length > QUOTED_LIMIT

      out = text.gsub(QUOTED) do |quoted|
        quoted.length > QUOTED_LIMIT + 2 ? "#{quoted[0, QUOTED_LIMIT + 1]}...\" (#{quoted.length - 2} characters)" : quoted
      end
      out.length > MESSAGE_LIMIT ? "#{out[0, MESSAGE_LIMIT]}... (message cut at #{MESSAGE_LIMIT} characters)" : out
    end

    # Issues ({ field:, message: }) with their messages capped.
    def issues(list)
      Array(list).map do |issue|
        next issue unless issue.is_a?(Hash)

        key = issue.key?(:message) ? :message : 'message'
        issue[key].is_a?(String) ? issue.merge(key => message(issue[key])) : issue
      end
    end

    # A stored value (string, or array or hash of them) with each string capped.
    def value(item)
      case item
      when String then item.length > VALUE_LIMIT ? "#{item[0, VALUE_LIMIT]}... (#{item.length} characters)" : item
      when Array then item.map { |entry| value(entry) }
      when Hash then item.transform_values { |entry| value(entry) }
      else item
      end
    end
  end
end
