# frozen_string_literal: true

# CORS for the paths the embedded <docuseal-form> calls from the host app's origin.
# It sends JSON bodies and an X-Two-Factor-Token header, so the browser preflights
# almost every request; the open-source edition does not answer those preflights.
# The form also prefixes the regular signing endpoints with /embed
# (/embed/s/:slug/view, /embed/api/attachments, ...): the prefix is dropped so the
# built-in controllers handle them.
class LocalEmbedCors
  PATH = %r{\A/(embed/|s/[^/]+(/|\z)|api/attachments\z|api/submitter_form_views\z)}
  PREFIXED = %r{\A/embed(?=/(s|api)/)}
  SUBMIT = %r{\A/s/([^/]+)\z}

  HEADERS = {
    'access-control-allow-origin' => '*',
    'access-control-allow-methods' => 'GET, POST, PUT, PATCH, DELETE, OPTIONS',
    'access-control-allow-headers' => '*',
    'access-control-max-age' => '1728000'
  }.freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless env['PATH_INFO'].match?(PATH)

    env['PATH_INFO'] = env['PATH_INFO'].sub(PREFIXED, '')

    # A step submitted by the embedded form (cross-origin) goes to LocalEmbedSubmitController;
    # the built-in signing page (same origin) keeps SubmitFormController with its CSRF check.
    if cross_origin?(env) && (slug = env['PATH_INFO'][SUBMIT, 1])
      env['PATH_INFO'] = "/local_embed_submit/#{slug}"
    end

    return [204, HEADERS.dup, []] if env['REQUEST_METHOD'] == 'OPTIONS'

    status, headers, body = @app.call(env)
    HEADERS.each { |key, value| headers[key] = value }
    [status, headers, body]
  end

  private

  def cross_origin?(env)
    origin = env['HTTP_ORIGIN']
    origin.present? && origin != "#{env['rack.url_scheme']}://#{env['HTTP_HOST']}"
  end
end

Rails.application.config.middleware.insert_before 0, LocalEmbedCors

# Routes for LocalEmbedFormsController and LocalEmbedSubmitController. The embedded form posts each
# step to /s/:slug with _method=put; LocalEmbedCors sends those cross-origin calls here.
Rails.application.routes.prepend do
  post '/embed/forms', to: 'local_embed_forms#create'
  post '/embed/submit_form_decline', to: 'local_embed_forms#decline'
  post '/embed/send_submission_email', to: 'local_embed_forms#send_copy'
  match '/local_embed_submit/:slug', to: 'local_embed_submit#update', via: %i[post put patch]
end
