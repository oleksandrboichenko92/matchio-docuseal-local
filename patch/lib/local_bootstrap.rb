# frozen_string_literal: true

# Configures a local instance from env on start, so a development stack needs no clicks in the UI.
# Runs only when an account is configured (see `enabled?`); every step is idempotent.
#
# Shared:
#   LOCAL_APP_URL                            app URL used in signing links and file URLs
#   LOCAL_ADMIN_PASSWORD                     admin password of every account without its own
#   LOCAL_IMPORT_TEMPLATES_FROM              API of another DocuSeal (e.g. https://api.docuseal.com):
#                                            each account's templates are copied with its API keys,
#                                            keeping ids and the uuids of documents, fields and submitters
#   LOCAL_BOOTSTRAP_DONE_FILE                written when the setup has finished (default
#                                            /tmp/local-bootstrap-done), e.g. for a healthcheck
#
# One account per index N = 1, 2, ... (up to the first N without LOCAL_ACCOUNT_<N>_ADMIN_EMAIL):
#   LOCAL_ACCOUNT_<N>_ADMIN_EMAIL            admin of the account, created on the first start
#   LOCAL_ACCOUNT_<N>_ADMIN_PASSWORD         its password (default LOCAL_ADMIN_PASSWORD)
#   LOCAL_ACCOUNT_<N>_NAME                   account name (default "Local N")
#   LOCAL_ACCOUNT_<N>_API_KEY                key accepted as the admin's API key (X-Auth-Token)
#   LOCAL_ACCOUNT_<N>_TEMPLATE_FOLDER        folder copied with that key; blank copies all its templates
#   LOCAL_ACCOUNT_<N>_WEBHOOK_URL            webhook of the account, for all events
#   LOCAL_ACCOUNT_<N>_WEBHOOK_HEADERS        headers sent with it, "Name: value" separated by "\n" or ";"
#
# Without LOCAL_ACCOUNT_1_ADMIN_EMAIL, the single-account variables set up one account:
#   LOCAL_ADMIN_EMAIL, LOCAL_API_KEYS (comma-separated), LOCAL_IMPORT_TEMPLATES_FOLDERS (a folder per key,
#   in the order of LOCAL_API_KEYS), LOCAL_WEBHOOK_URL, LOCAL_WEBHOOK_HEADERS
module LocalBootstrap
  MAX_REDIRECTS = 5
  PAGE_SIZE = 100
  DEFAULT_DONE_FILE = '/tmp/local-bootstrap-done'

  AccountSpec = Struct.new(:name, :email, :password, :api_keys, :folders, :webhook_url, :webhook_headers,
                           :single, keyword_init: true)

  module_function

  def enabled?
    account_specs.any?
  end

  def call
    FileUtils.rm_f(done_file)

    return unless enabled?

    account_specs.each { |spec| setup_account(spec) }
    Docuseal.refresh_default_url_options!

    File.write(done_file, Time.current.iso8601)
    Rails.logger.info('[local bootstrap] done')
  end

  def done_file
    ENV['LOCAL_BOOTSTRAP_DONE_FILE'].presence || DEFAULT_DONE_FILE
  end

  def account_specs
    indexed_account_specs.presence || [single_account_spec].compact
  end

  def indexed_account_specs
    (1..).lazy.map { |index| indexed_account_spec(index) }.take_while(&:present?).to_a
  end

  def indexed_account_spec(index)
    env = ->(name) { ENV["LOCAL_ACCOUNT_#{index}_#{name}"].to_s.strip }

    return if env.call('ADMIN_EMAIL').blank?

    AccountSpec.new(
      name: env.call('NAME').presence || "Local #{index}",
      email: env.call('ADMIN_EMAIL'),
      password: env.call('ADMIN_PASSWORD').presence || ENV['LOCAL_ADMIN_PASSWORD'],
      api_keys: [env.call('API_KEY')],
      folders: [env.call('TEMPLATE_FOLDER')],
      webhook_url: env.call('WEBHOOK_URL'),
      webhook_headers: ENV["LOCAL_ACCOUNT_#{index}_WEBHOOK_HEADERS"].to_s,
      single: false
    )
  end

  def single_account_spec
    return if ENV['LOCAL_ADMIN_EMAIL'].blank?

    AccountSpec.new(
      name: 'Local',
      email: ENV['LOCAL_ADMIN_EMAIL'].strip,
      password: ENV['LOCAL_ADMIN_PASSWORD'],
      api_keys: ENV['LOCAL_API_KEYS'].to_s.split(',').map(&:strip),
      folders: ENV['LOCAL_IMPORT_TEMPLATES_FOLDERS'].to_s.split(',').map(&:strip),
      webhook_url: ENV['LOCAL_WEBHOOK_URL'].to_s.strip,
      webhook_headers: ENV['LOCAL_WEBHOOK_HEADERS'].to_s,
      single: true
    )
  end

  def setup_account(spec)
    user = User.find_by(email: spec.email.downcase) ||
           (spec.single && User.order(:id).first) ||
           create_admin!(spec)
    account = user.account

    spec.api_keys.compact_blank.uniq.each { |key| assign_api_key!(user, key) }
    update_app_url!(account)
    upsert_webhook!(account, spec)
    import_templates(user, spec) if ENV['LOCAL_IMPORT_TEMPLATES_FROM'].present?

    Rails.logger.info("[local bootstrap] account \"#{account.name}\" (#{user.email}) set up")
  rescue StandardError => e
    Rails.logger.error("[local bootstrap] account #{spec.email} not set up: #{e.class}: #{e.message}")
  end

  # A key belongs to one user: a key an earlier setup gave to another account moves to this one.
  def assign_api_key!(user, key)
    sha256 = Digest::SHA256.hexdigest(key)
    token = AccessToken.find_by(sha256:)

    if token.nil?
      user.access_tokens.create!(token: key, sha256:)
    elsif token.user_id != user.id
      token.update!(user:)
    end
  end

  def create_admin!(spec)
    raise ArgumentError, 'admin password is not set' if spec.password.blank?

    ApplicationRecord.transaction do
      account = Account.create!(name: spec.name, timezone: 'UTC', locale: 'en-US')
      user = account.users.create!(first_name: 'Local', last_name: 'Admin', email: spec.email, password: spec.password)

      account.encrypted_configs.create!(
        key: EncryptedConfig::ESIGN_CERTS_KEY, value: GenerateCertificate.call.transform_values(&:to_pem)
      )
      account.account_configs.create!(key: :fulltext_search, value: true) if SearchEntry.table_exists?

      user
    end
  end

  def update_app_url!(account)
    return if ENV['LOCAL_APP_URL'].blank?

    account.encrypted_configs.find_or_initialize_by(key: EncryptedConfig::APP_URL_KEY)
           .update!(value: ENV['LOCAL_APP_URL'])
  end

  def upsert_webhook!(account, spec)
    url = spec.webhook_url

    return if url.blank?

    headers = spec.webhook_headers.split(/[\n;]/).filter_map do |line|
      name, value = line.split(':', 2).map(&:strip)
      [name, value] if name.present? && value
    end.to_h

    webhook = WebhookUrl.where(account:).find { |item| item.url == url } || WebhookUrl.new(account:, url:)
    webhook.update!(events: WebhookUrl::EVENTS, secret: headers)
  end

  def import_templates(user, spec)
    source = ENV['LOCAL_IMPORT_TEMPLATES_FROM'].chomp('/')

    spec.api_keys.each_with_index do |key, index|
      next if key.blank?

      each_source_template_id(source, key, spec.folders[index].presence) do |id|
        if (existing = Template.find_by(id:))
          warn_other_account(existing, user)
          next
        end

        data = get_json(URI("#{source}/templates/#{id}"), key)
        ApplicationRecord.transaction { import_template!(user, data) }

        Rails.logger.info("[local bootstrap] template #{id} \"#{data['name']}\" imported to \"#{user.account.name}\"")
      rescue StandardError => e
        Rails.logger.error("[local bootstrap] template #{id} not imported: #{e.message}")
      end
    rescue StandardError => e
      Rails.logger.error("[local bootstrap] templates of #{source} not listed: #{e.message}")
    end
  end

  def warn_other_account(template, user)
    return if template.account_id == user.account_id

    Rails.logger.warn("[local bootstrap] template #{template.id} is in account #{template.account_id}, not in " \
                      "\"#{user.account.name}\", so its key cannot use it; start from an empty /data to re-import")
  end

  def each_source_template_id(source, key, folder)
    after = nil

    loop do
      query = { limit: PAGE_SIZE, folder:, after: }.compact
      page = get_json(URI("#{source}/templates?#{query.to_query}"), key)

      page['data'].each { |template| yield template['id'] }

      after = page.dig('pagination', 'next')
      break if after.blank? || page['data'].empty?
    end
  end

  def import_template!(user, data)
    template = Template.create!(
      id: data['id'],
      account: user.account,
      author: user,
      folder: TemplateFolders.find_or_create_by_name(user, data['folder_name']),
      name: data['name'],
      external_id: data['external_id'],
      submitters: data['submitters'],
      fields: data['fields'],
      preferences: data['preferences'] || {},
      variables_schema: data['variables_schema']
    )

    # Dynamic documents are a Pro feature whose source the API does not expose: the downloaded PDF becomes
    # a regular document, its text tags give the field positions (LocalTextTags) and its `[[variable]]`
    # placeholders are filled per submission (LocalVariableDocuments).
    dynamic_uuids = Array(data['schema']).select { |item| item['dynamic'] }.pluck('attachment_uuid')
    fields = data['fields']

    Array(data['documents']).each do |document|
      response = fetch(URI(document['url']))
      body = response.body
      type = response['content-type'].to_s.split(';').first.presence ||
             Marcel::MimeType.for(name: document['filename'])

      if dynamic_uuids.include?(document['uuid']) && type == Templates::CreateAttachments::PDF_CONTENT_TYPE
        body, fields = LocalTextTags.call(body, fields:, submitters: data['submitters'],
                                                attachment_uuid: document['uuid'])
      end

      attachment = Templates::CreateAttachments.handle_pdf_or_image(template,
                                                                    uploaded_file(body, document['filename'], type))
      attachment.update!(uuid: document['uuid'])
    end

    template.update!(fields:, schema: Array(data['schema']).map { |item| item.except('dynamic') })
  end

  def uploaded_file(body, filename, type)
    tempfile = Tempfile.new(['template-document', File.extname(filename.to_s)], binmode: true)

    tempfile.write(body)
    tempfile.rewind

    ActionDispatch::Http::UploadedFile.new(tempfile:, filename:, type:)
  end

  def get_json(uri, key)
    JSON.parse(fetch(uri, { 'X-Auth-Token' => key }).body)
  end

  def fetch(uri, headers = {}, redirects_left = MAX_REDIRECTS)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') do |http|
      http.request(Net::HTTP::Get.new(uri, headers))
    end

    if response.is_a?(Net::HTTPRedirection) && redirects_left.positive?
      return fetch(URI.join(uri, response['location']), {}, redirects_left - 1)
    end

    response.value

    response
  end
end
