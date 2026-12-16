require "test_helper"

class JobDiscovery::PolicyWorkModelTest < ActiveSupport::TestCase
  test "Brazil alone does not establish remote work for backend br even when history mentions it" do
    result = classify(source_slug: "backend-br-vagas-github-issues", remote_text: "Brasil | verificada", location_text: "Brasil",
      description: "No passado o trabalho era remoto durante a pandemia. Modelo de trabalho não informado.")

    assert_equal :rejected, result.classification
    assert_equal "localidade sem sinal remoto compativel", result.reason
  end

  test "explicit backend br remote model is accepted and hybrid and onsite models are rejected" do
    assert classify(source_slug: "backend-br-vagas-github-issues", remote_text: "Brasil | Remoto", location_text: "Brasil").accepted?
    [ "Brasil | Híbrido", "Brasil | Presencial" ].each do |model|
      result = classify(source_slug: "backend-br-vagas-github-issues", remote_text: model, location_text: "Brasil",
        description: "Equipe remota no passado")
      assert_equal :rejected, result.classification, model
    end
  end

  test "negative work models do not establish remote work" do
    [ "Não remoto", "Não é remoto", "Not remote", "Non-remote" ].each do |model|
      result = classify(source_slug: "backend-br-vagas-github-issues", remote_text: "Brasil | #{model}", location_text: "Brasil")
      assert_equal :rejected, result.classification, model
    end
    assert classify(source_slug: "backend-br-vagas-github-issues", remote_text: "Brasil | Remoto", location_text: "Brasil").accepted?
  end

  test "other sources preserve their existing location and description signals" do
    assert classify(source_slug: "gupy", remote_text: nil, location_text: "Brasil").accepted?
    assert classify(source_slug: "gupy", remote_text: nil, location_text: "Brasil", description: "Trabalho remoto em todo o Brasil").accepted?
  end

  test "a profile without a remote requirement keeps national onsite jobs" do
    profile = search_profiles(:default).dup
    profile.required_remote = false
    assert classify(profile:, source_slug: "backend-br-vagas-github-issues", remote_text: "Brasil | Presencial", location_text: "Brasil").accepted?
  end

  private
    def classify(profile: search_profiles(:default), source_slug:, remote_text:, location_text:, description: "Equipe React")
      JobDiscovery::Policy.new(search_profile: profile).classify(
        title: "Frontend Engineer Senior React", remote_text:, location_text:, description:, source_slug:,
        posted_text: "publicada hoje", published_at: nil
      )
    end
end
