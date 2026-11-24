# frozen_string_literal: true

# Serves the endpoints the hosted <docuseal-form> web component (cdn.docuseal.com/js/form.js)
# calls on the server taken from its `src`. The open-source edition does not ship them, so the
# embedded signing form shows "Upgrade to Pro" against a self-hosted instance.
# Local development only. The data comes from the same models and helpers the built-in
# signing page (/s/:slug) uses, so the form behaves like the hosted one.
class LocalEmbedFormsController < ActionController::API
  # Page preview and attachment URLs are built for the request host (Disk storage).
  include ActiveStorage::SetCurrent

  # POST /embed/forms  { slug }
  def create
    submitter = Submitter.find_by(slug: params[:slug])

    return render json: { error: 'Not found' }, status: :not_found unless submitter

    submission = submitter.submission

    if submission.archived_at? || submission.template&.archived_at?
      return render json: { error: I18n.t('form_has_been_archived') }, status: :forbidden
    end

    base = {
      template: { name: submission.template&.name },
      submission: { id: submission.id, name: submission_name(submission) },
      configs: {},
      logo: nil
    }

    if submitter.completed_at? || submission.completed_at?
      return render json: base.merge(completed_submitter: submitter_json(submitter))
    end

    if submitter.declined_at? || submission.expired?
      return render json: base.merge(expired_submitter: submitter_json(submitter).merge(expire_at: submission.expire_at))
    end

    if awaiting?(submitter)
      return render json: base.merge(awaiting_submitter: submitter_json(submitter))
    end

    Submissions.preload_with_pages(submission)

    render json: base.merge(
      submitter: submitter_json(submitter).merge(values: submitter.values),
      submission: base[:submission].merge(
        template_schema: submission.template_schema || submission.template.schema,
        template_fields: Submissions.filtered_conditions_fields(submitter),
        template_submitters: submission.template_submitters || submission.template.submitters
      ),
      documents: submission.schema_documents.as_json(
        only: %i[id uuid], methods: %i[metadata signed_key],
        include: { preview_images: { only: %i[id], methods: %i[url metadata filename] } }
      ),
      attachments: ActiveStorage::Attachment.where(record: submitter, name: :attachments).preload(:blob)
                                            .as_json(only: %i[uuid created_at], methods: %i[url filename content_type]),
      values: submitter.values,
      view_token: Submitter.signed_id_verifier.generate(submitter.slug, purpose: :view_form, expires_in: 1.minute)
    )
  end

  # POST /embed/submit_form_decline  { slug, reason } — same rules as SubmitFormDeclineController
  def decline
    submitter = Submitter.find_by!(slug: params[:slug])
    submission = submitter.submission

    if submitter.declined_at? || submitter.completed_at? || submission.archived_at? || submission.expired? ||
       submission.template&.archived_at? || submitter.viewer? ||
       submitter.account.account_configs.find_by(key: AccountConfig::ALLOW_TO_DECLINE_KEY)&.value == false ||
       !Submitters::AuthorizedForForm.call(submitter, nil, request, with_order: true)
      return render json: { error: 'Unable to decline' }, status: :unprocessable_content
    end

    ApplicationRecord.transaction do
      submitter.update!(declined_at: Time.current, values: submitter.preferences['default_values'] || {})

      SubmissionEvents.create_with_tracking_data(submitter, 'decline_form', request, { reason: params[:reason] })
    end

    WebhookUrls.enqueue_events(submitter, 'form.declined')

    render json: submitter_json(submitter.reload)
  end

  # POST /embed/send_submission_email.json — "send me a copy"; not needed locally
  def send_copy
    render json: {}
  end

  private

  def submission_name(submission)
    submission.name.presence || submission.template&.name
  end

  def submitter_json(submitter)
    submitter.as_json(only: %i[id uuid slug name email phone completed_at declined_at opened_at])
  end

  def awaiting?(submitter)
    submission = submitter.submission
    configs = Submitters::FormConfigs.call(submitter, SubmitFormController::CONFIG_KEYS)

    (configs[:enforce_signing_order] || submission.template&.preferences&.dig('submitters_order') == 'preserved') &&
      !Submitters.current_submitter_order?(submitter)
  end
end
