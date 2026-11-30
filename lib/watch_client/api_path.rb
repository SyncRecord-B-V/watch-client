# frozen_string_literal: true

module WatchClient
  # The path of an outside call as Watch shows it per host: no query string, and segments that look
  # like IDs (numbers, UUIDs, Salesforce IDs, tokens, e-mail addresses) become ":id", so one endpoint
  # of an API is one row however many records it is called for (and no record IDs leave the app).
  # Watch normalizes what it receives the same way.
  module ApiPath
    ID = ':id'
    MAX_LENGTH = 200

    module_function

    def normalize(path)
      path = path.to_s.split(/[?#]/, 2).first.to_s
      segments = path.split('/').reject(&:empty?).map { |segment| id?(segment) ? ID : segment }
      "/#{segments.join('/')}"[0, MAX_LENGTH]
    end

    def id?(segment)
      segment.match?(/\A\d+\z/) || segment.length > 40 || segment.include?('@') ||
        (segment.length >= 8 && segment.match?(/\d/))
    end
  end
end
