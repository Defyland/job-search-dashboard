require "test_helper"

class JobIngestions::BackendBrWorkModelTest < ActiveSupport::TestCase
  test "recorder rechecks backend br work model from structured fields" do
    JobSources::Catalog.seed!
    run = SearchRun.create!(trigger_source: :manual, status: :running, window_label: "20d", started_at: Time.current)
    recorder = JobIngestions::Recorder.new(search_run: run, profiles: [ search_profiles(:default) ])
    base = {
      source_name: "backend-br/vagas (GitHub Issues)", source_slug: "backend-br-vagas-github-issues",
      source_kind: "platform", title: "Senior React Engineer", company: "Acme", location: "Brasil",
      description: "No passado o trabalho era remoto durante a pandemia."
    }

    recorder.record_jobs([
      base.merge(apply_url: "https://jobs.example.com/unknown-model", remote_signal: "Brasil | verificada"),
      base.merge(apply_url: "https://jobs.example.com/remote-model", remote_signal: "Brasil | Remoto")
    ])

    assert_equal 1, recorder.summary[:rejected_count]
    assert_equal 1, recorder.summary[:imported_count]
    refute Job.exists?(apply_url: "https://jobs.example.com/unknown-model")
    assert Job.exists?(apply_url: "https://jobs.example.com/remote-model")
  end
end
