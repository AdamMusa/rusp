require "test_helper"

class NotesFlowTest < Facet::IntegrationTest
  def test_home_page
    get "/"
    assert_response :success
    assert_select_text "Welcome to Notes"
  end

  def test_index_lists_fixtures
    get "/notes"
    assert_response :success
    assert_select_text "Groceries"
    assert_select_text "Ideas: a list"
  end

  def test_create_redirects_with_flash_and_enqueues_work
    assert_difference(-> { Note.count }) do
      post "/notes", params: { note: { title: "Saved from a test", body: "hello" } }
    end
    assert_response :redirect
    assert_redirected_to "/notes/#{Note.last.id}"
    assert_enqueued NoteCreatedJob, count: 1
    assert_enqueued "Facet::MailDeliveryJob"
    follow_redirect!
    assert_response :success
    assert_select_text "Note was successfully created."
    assert_select_text "Saved from a test"
    get "/notes/#{Note.last.id}"
    refute_select_text "successfully created"
  end

  def test_jobs_and_mail_run_on_demand
    post "/notes", params: { note: { title: "Job me", body: "original" } }
    assert_emails(1) { perform_enqueued_jobs }
    assert_equal "original [processed by job]", Note.last.body
    assert_equal "owner@example.com", deliveries.last.to
    assert_match "Job me", deliveries.last.subject
  end

  def test_invalid_note_rerenders_the_form
    assert_no_difference(-> { Note.count }) do
      post "/notes", params: { note: { title: "" } }
    end
    assert_response :unprocessable_entity
    assert_select_text "Title can't be blank"
  end

  def test_update_and_destroy
    note = notes(:groceries)
    patch "/notes/#{note.id}", params: { note: { title: "Shopping" } }
    assert_response :see_other
    assert_equal "Shopping", note.reload.title
    delete "/notes/#{note.id}"
    assert_redirected_to "/notes"
    get "/notes/#{note.id}"
    assert_response :missing
  end

  def test_forged_post_is_rejected
    post "/notes", params: { note: { title: "forged" } }, csrf: false
    assert_response 422
  end

  def test_session_carries_the_flash_across_requests
    post "/notes", params: { note: { title: "Flash" } }
    assert_equal "Note was successfully created.", flash_notice
    follow_redirect!
    assert_nil flash_notice
  end

  def test_json_api
    get "/api/notes"
    assert_response :success
    assert_json_content_type
    titles = json_response.map { |n| n["title"] }
    assert_includes titles, "Groceries"
    get "/api/notes/#{notes(:ideas).id}"
    assert_equal "Ideas: a list", json_response["title"]
    get "/api/notes/424242"
    assert_response :not_found
    assert_match "Couldn't find Note", json_response["error"]
  end

  def test_health_check
    get "/up"
    assert_response :success
    assert_equal "OK", body.strip
  end
end
