module JobDiscovery
  class Policy::CriteriaEvaluator
    def initialize(criteria:)
      @criteria = criteria
    end

    def potential_match?(title)
      normalized_title = normalize(title)
      return false if normalized_title.blank?

      !matches_any?(normalized_title, @criteria.negative_patterns) &&
        seniority?(normalized_title) &&
        title_language_match?(normalized_title) &&
        (title_stack_tags(normalized_title).any? || role_title?(normalized_title))
    end

    def classify(title:, remote_text:, location_text:, description:, source_slug:, posted_text:, published_at:)
      haystack = [ title, remote_text, location_text, description, posted_text ].join(" ")
      normalized_title = normalize(title)
      normalized_haystack = normalize(haystack)
      eligibility_flags = []

      return reject("vaga encerrada ou expirada") if normalized_haystack.match?(Policy::CLOSED_PATTERNS)

      if normalized_haystack.match?(Policy::WOMEN_ONLY_PATTERNS)
        return reject("vaga afirmativa para mulheres") unless @criteria.profile.include_women_only?

        eligibility_flags << "women_only"
      end

      return reject("titulo fora do escopo") if normalized_title.blank? || matches_any?(normalized_title, @criteria.negative_patterns)
      return reject("titulo sem senioridade") unless seniority?(normalized_title)
      return reject("titulo sem marcador de idioma do perfil") unless title_language_match?(normalized_title)

      title_tags = title_stack_tags(normalized_title)
      conflicting_title_tags = conflicting_title_stack_tags(normalized_title)
      return reject("titulo aponta para stack fora do perfil") if conflicting_title_tags.any?

      body_tags = title_tags.presence || context_stack_tags(normalized_haystack)
      return reject("sem area alvo no titulo ou contexto imediato") if title_tags.blank? && body_tags.blank?
      return reject("sem foco compativel no titulo") unless role_title?(normalized_title) || title_tags.any?

      remote_signal = [ remote_text, location_text ].compact_blank.join(" ").presence || posted_text
      return reject("localidade sem sinal remoto compativel") if remote_blocked?(remote_signal, normalized_haystack, source_slug)
      # A remote role can still be closed to a Brazil/LatAm candidate: "Remote
      # (US only)" is remote and unreachable at the same time. The remote check
      # above cannot catch that, so eligibility is evaluated separately.
      if (restriction = foreign_restriction(remote_signal, haystack))
        return reject("vaga restrita a outra regiao: #{restriction}")
      end

      classification =
        if title_tags.any?
          :strong
        elsif borderline_title_match?(normalized_title) && body_tags.any?
          :borderline
        else
          :rejected
        end

      return reject("sem match suficiente") if classification == :rejected

      Policy::Result.new(
        classification:,
        reason: build_reason(classification, title_tags.presence || body_tags, remote_signal, published_at),
        stack_tags: title_tags.presence || body_tags,
        score: build_score(classification, title_tags.present?, published_at),
        seniority: @criteria.profile.seniority_terms.first.presence || "senior",
        remote_signal: remote_signal.presence || "sem data publica",
        exclusion_reason: nil,
        search_profile: @criteria.profile,
        eligibility_flags:
      )
    end

    private
      def reject(reason)
        Policy.rejected_result(reason, profile: @criteria.profile)
      end

      def build_reason(classification, stack_tags, remote_signal, published_at)
        [
          @criteria.profile.name,
          classification == :strong ? "titulo forte" : "titulo compativel com area no contexto",
          stack_tags.join(", "),
          remote_signal.presence || "sem sinal remoto explicito",
          published_at ? "publicada em #{I18n.l(published_at.to_date)}" : "sem data publica"
        ].join(" | ")
      end

      def build_score(classification, title_stack_present, published_at)
        base_score = classification == :strong ? 92 : 78
        base_score += 4 if title_stack_present
        base_score += 4 if published_at.present? && published_at >= 7.days.ago
        base_score += 2 if published_at.present? && published_at >= 24.hours.ago
        [ base_score, 99 ].min
      end

      # Returns the matched restriction phrase when the posting limits hiring to
      # a region that excludes the profile's own, and nil otherwise.
      #
      # Only profiles targeting Brazil/LatAm are filtered: a profile explicitly
      # scoped to global remote has no reason to reject a US-only role, and one
      # already scoped to a foreign region would filter itself out.
      def foreign_restriction(remote_signal, haystack)
        return unless brazil_latam_profile?

        text = [ remote_signal, haystack ].compact_blank.join(" ")
        return if text.blank?
        # An explicit worldwide signal wins: those roles accept LatAm even when
        # the text also names a foreign office.
        return if text.match?(Policy::GLOBAL_ELIGIBILITY_PATTERNS)
        # So does an explicit mention of the profile's own region. This checks
        # region terms only: the profile's `location_terms` also carry "remote"
        # and "remoto", and matching those would clear every remote posting,
        # including the US-only ones this guard exists to catch.
        return if text.match?(Policy::HOME_REGION_PATTERNS)

        Policy::FOREIGN_RESTRICTION_PATTERNS.filter_map { |pattern| text[pattern] }.first&.squish
      end

      # The profile's own location terms decide this: a Brazil/LatAm profile is
      # the one that can be excluded by a foreign-only posting.
      def brazil_latam_profile?
        return false unless @criteria.profile.required_remote?

        normalize(Array(@criteria.profile.location_terms).join(" ")).match?(/brasil|brazil|latam/)
      end

      def remote_blocked?(remote_signal, haystack, source_slug)
        return false unless @criteria.profile.required_remote?
        if source_slug == "backend-br-vagas-github-issues"
          # The issue body may describe an earlier job or historical work model.
          # This source's location, work-model section and labels are extracted
          # into remote_signal; a country name alone does not establish remote work.
          return true if remote_signal.to_s.match?(Policy::ONSITE_PATTERNS)
          return true if remote_signal.to_s.match?(/\b(?:n[aã]o\s+(?:[ée]\s+)?|not\s+|non[-\s]+)(?:remot[oa]?|remote)\b/i)

          return !remote_signal.to_s.match?(/\b(remot[oa]?|remote|home[\s-]?office)\b/i)
        end
        return false if source_slug == "programathor" && remote_signal.to_s.match?(Policy::REMOTE_PATTERNS)
        return true if remote_signal.to_s.match?(Policy::ONSITE_PATTERNS)
        return true if haystack.match?(Policy::ONSITE_PATTERNS) && !remote_match?(haystack)

        !(remote_match?(remote_signal.to_s) || remote_match?(haystack))
      end

      def remote_match?(text)
        text.to_s.match?(Policy::REMOTE_PATTERNS) || matches_any?(normalize(text), @criteria.location_patterns)
      end

      def seniority?(text)
        matches_any?(text, @criteria.seniority_patterns)
      end

      def role_title?(text)
        matches_any?(text, @criteria.role_patterns) || matches_any?(text, @criteria.title_patterns)
      end

      def borderline_title_match?(text)
        role_title?(text) || matches_any?(text, @criteria.compiled_title_patterns)
      end

      def title_language_match?(text)
        return true if @criteria.language_scope == "both"

        matches_any?(text, @criteria.role_patterns)
      end

      def title_stack_tags(text)
        stack_tags(text, @criteria.title_stack_patterns)
      end

      def conflicting_title_stack_tags(text)
        stack_tags(text, @criteria.catalog_title_stack_patterns).reject do |tag|
          @criteria.allowed_catalog_stack_tags.include?(tag)
        end
      end

      def context_stack_tags(text)
        stack_tags(text, @criteria.context_stack_patterns)
      end

      def stack_tags(text, patterns_by_tag)
        patterns_by_tag.each_with_object([]) do |(tag, patterns), result|
          result << tag if patterns.any? { |pattern| text.match?(pattern) }
        end
      end

      def matches_any?(text, patterns)
        patterns.any? { |pattern| text.match?(pattern) }
      end

      def normalize(value)
        value.to_s.downcase.squish
      end
  end
end
