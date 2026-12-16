require "json"
require "set"

module JobDiscovery
  module Adapters
    # Reads verified job issues from backend-br/vagas through GitHub's public
    # REST API. The application link is extracted from the issue body; it is
    # stored but never fetched.
    class BackendBrGithubIssuesAdapter < Base
      API_URL = "https://api.github.com/repos/backend-br/vagas/issues".freeze
      DEFAULT_MAX_PAGES = 3
      MAX_PAGES = 10
      MAX_AGE_DAYS = 180
      REQUIRED_LABEL = "verificada".freeze
      EXCLUDED_LABELS = %w[stale link-quebrado triagem-recusada].freeze
      CLOSED_TEXT = /\b(?:vaga|candidaturas?|inscri[cç][õo]es?)\b.{0,40}\b(?:encerrad[ao]s?|fechad[ao]s?|finalizad[ao]s?|expirad[ao]s?|closed|expired)\b/i

      def scan(source_scan:, window_days:)
        settings = source_scan.job_source.settings
        max_pages = settings.fetch("max_pages", DEFAULT_MAX_PAGES).to_i.clamp(1, MAX_PAGES)
        max_age_days = settings.fetch("max_age_days", MAX_AGE_DAYS).to_i.clamp(1, MAX_AGE_DAYS)
        seen = Set.new
        cutoff = max_age_days.days.ago.beginning_of_day
        candidates = []

        max_pages.times do |page|
          source_scan.record_page!
          url = "#{API_URL}?#{URI.encode_www_form(state: "open", labels: REQUIRED_LABEL, per_page: 100, page: page + 1)}"
          payload = parse_page(fetcher.call(url, headers: { "Accept" => "application/vnd.github+json" }))
          break if payload.empty?

          payload.each do |issue|
            id = issue["number"].to_s
            next if id.blank? || !seen.add?(id)
            next if issue["pull_request"].present? || issue["state"] != "open"
            labels = issue_labels(issue)
            next unless labels.any? { |label| label.casecmp?(REQUIRED_LABEL) }
            next if labels.any? { |label| EXCLUDED_LABELS.include?(label.downcase) }

            published_at = parse_time(issue["created_at"])
            next if published_at.blank? || published_at < cutoff

            candidate = build_candidate_from_issue(source_scan:, issue:, published_at:)
            candidates << candidate if candidate
          end

          break if payload.size < 100
        end

        candidates
      end

      private
        def parse_page(body)
          payload = JSON.parse(body)
          raise "GitHub issues API returned #{payload.class}, expected an array" unless payload.is_a?(Array)

          payload
        rescue JSON::ParserError => error
          raise "GitHub issues API returned invalid JSON: #{error.message}"
        end

        def build_candidate_from_issue(source_scan:, issue:, published_at:)
          body = issue["body"].to_s
          labels = issue_labels(issue)
          apply_url = application_url(body)
          title = issue["title"].to_s.squish
          company = body[/^\s*(?:empresa|company)\s*:\s*(.+?)\s*$/i, 1].to_s.squish.presence
          title_without_location = title.sub(/\A\[[^\]]+\]\s*/, "")
          company ||= title_without_location[/\s+(?:na|no|at|@)\s+([^\n]+)\z/i, 1].to_s.squish.presence
          company ||= title_without_location[/.*\s+[—–-]\s+([^\n]+)\z/i, 1].to_s.squish.presence
          company ||= "backend-br/vagas"
          title = title.sub(/\s+(?:na|no|at|@|[—–-])\s+#{Regexp.escape(company)}\z/i, "").squish
          return if title.blank? || apply_url.blank? || CLOSED_TEXT.match?(body)

          valid_through = validity_date(body)
          return if valid_through && valid_through < Time.current.to_date

          issue_url = normalize_issue_url(issue["html_url"])
          return unless issue_url

          location = section_value(body, /localiza[cç][aã]o|location/i) || body[/^\s*(?:local(?:idade)?|location)\s*:\s*(.+?)\s*$/i, 1].to_s.squish
          work_model = section_value(body, /modelo de trabalho|work model/i)
          remote = [ location, work_model, labels.join(" ") ].compact_blank.join(" | ")

          candidate = build_candidate(
            source_scan:, source_name: source_scan.job_source.name, source_kind: "platform",
            source_slug: source_scan.job_source.slug, title:, company_name: company,
            apply_url:, canonical_url: vacancy_url(apply_url) || issue_url, source_url: issue_url,
            remote_text: remote, location_text: location, description: body,
            posted_text: "publicada em #{I18n.l(published_at.to_date)}",
            published_at:, external_job_id: issue["number"].to_s,
            payload: { labels:, state: issue["state"], created_at: issue["created_at"], valid_through: valid_through&.iso8601 }
          )
          candidate[:fingerprint] = "github:backend-br/vagas:issue:#{issue["number"]}"
          candidate
        end

        def issue_labels(issue)
          Array(issue["labels"]).filter_map { |label| label.is_a?(Hash) ? label["name"].to_s : label.to_s }
        end

        def application_url(body)
          section = application_section(body)
          return if section.blank?

          section.scan(%r{https?://[^\s<>()\]]+}i).each do |raw|
            normalized = normalize_application_url(raw)
            return normalized if normalized
          end
          nil
        end

        def application_section(body)
          lines = body.lines
          headings = lines.each_index.select { |index| lines[index].match?(/^\s{0,3}\#{1,6}\s+.*(?:como se candidatar|how to apply)/i) }
          start = headings.reverse.find { |index| lines[index].match?(/^\s{0,3}\#{3}\s+/) } || headings.last
          return unless start

          lines[(start + 1)..].take_while { |line| !line.match?(/^\s{0,3}\#{1,6}\s+/) }.join
        end

        def normalize_application_url(value)
          uri = URI.parse(value.to_s.delete_suffix(".").delete_suffix(","))
          return unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?

          host = uri.host.downcase
          return if host == "github.com" || host.end_with?(".github.com") || host.match?(/\A(?:www\.)?(?:wa\.me|whatsapp\.com|t\.me|telegram\.me|telegram\.org)\z/i)

          uri.fragment = nil
          uri.to_s
        rescue URI::InvalidURIError
          nil
        end

        # A general careers page or a form does not identify the individual issue.
        # Only use application URLs with a recognizable vacancy path as identity.
        def vacancy_url(value)
          uri = URI.parse(value)
          host = uri.host.to_s.downcase
          return if host == "forms.gle" || host == "docs.google.com" || host == "typeform.com" || host.end_with?(".typeform.com")

          if host.end_with?(".gupy.io") && (match = uri.path.match(%r{\A/candidates/jobs/(\d+)/apply/?\z}i))
            uri.path = "/jobs/#{match[1]}"
          elsif %w[jobs.lever.co jobs.eu.lever.co].include?(host) && uri.path.match?(%r{\A/[^/]+/[0-9a-f-]{36}/apply/?\z}i)
            uri.path = uri.path.sub(%r{/apply/?\z}i, "")
          elsif !uri.path.match?(%r{(?:\A|/)(?:jobs?|vagas?|vacancies|opportunities|positions)/[^/]*\d[^/]*/?\z}i) &&
                !uri.path.match?(%r{(?:\A|/)apply/[^/]*\d[^/]*/?\z}i)
            return
          end

          last_segment = uri.path.split("/").last.to_s.downcase
          return if %w[search all open list apply careers remote cadastro banco-de-talentos talent-pool].include?(last_segment)

          JobIngestions::PayloadNormalizer.new.normalize(canonical_url: uri.to_s)[:canonical_url]
        rescue URI::InvalidURIError
          nil
        end

        def normalize_issue_url(value)
          uri = URI.parse(value.to_s)
          return unless uri.is_a?(URI::HTTP) && normalized_host(uri.to_s) == "github.com"
          return unless uri.path.match?(%r{\A/backend-br/vagas/issues/\d+\z})

          uri.scheme = "https"
          uri.query = nil
          uri.fragment = nil
          uri.to_s
        rescue URI::InvalidURIError
          nil
        end

        def section_value(body, heading)
          lines = body.lines
          start = lines.index { |line| line.match?(/^\s{0,3}\#{1,6}\s+(?:#{heading})\s*$/i) }
          return unless start

          value = lines[(start + 1)..].take_while { |line| !line.match?(/^\s{0,3}\#{1,6}\s+/) }.join.squish
          value.presence unless value.casecmp?("_No response_")
        end

        def validity_date(body)
          value = section_value(body, /v[aá]lida at[eé]|valid until/i)
          value ||= body[/^\s*(?:validade|valid through|inscri[cç][õo]es at[eé])\s*:\s*(\d{4}-\d{2}-\d{2})\s*$/i, 1]
          Date.iso8601(value) if value
        rescue Date::Error
          nil
        end
    end
  end
end
