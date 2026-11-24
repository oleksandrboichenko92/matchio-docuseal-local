# frozen_string_literal: true

# POST /s/:slug from the embedded form. Same logic as the built-in PUT (SubmitFormController#update),
# with two differences the embed needs:
# - no CSRF token (the form runs on the host app's origin);
# - the final step answers with the submitter JSON, as the hosted service does. The form only fires
#   its `completed` event (React `onComplete`) when that body is present.
class LocalEmbedSubmitController < SubmitFormController
  skip_forgery_protection

  def update
    super

    return unless response.status == 200 && response.body.blank?

    @submitter.reload
    return unless @submitter.completed_at?

    response.content_type = 'application/json'
    self.response_body = @submitter.as_json(
      only: %i[id uuid slug name email phone values completed_at submission_id]
    ).to_json
  end
end
