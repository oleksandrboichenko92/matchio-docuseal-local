# frozen_string_literal: true

# Configures a local instance from env on start, so a development stack needs no clicks in the UI.
# Runs only when LOCAL_ADMIN_EMAIL is set; every step is idempotent.
#
#   LOCAL_ADMIN_EMAIL, LOCAL_ADMIN_PASSWORD  admin created on the first start (like /setup)
#   LOCAL_APP_URL                            app URL used in signing links and file URLs
#   LOCAL_API_KEYS                           comma-separated keys accepted as the admin's API keys
#   LOCAL_WEBHOOK_URL                        webhook for all events
#   LOCAL_WEBHOOK_HEADERS                    headers sent with it, "Name: value" separated by "\n" or ";"
#   LOCAL_IMPORT_TEMPLATES_FROM              API of another DocuSeal (e.g. https://api.docuseal.com):
#                                            its templates are copied with LOCAL_API_KEYS, keeping ids
#                                            and the uuids of documents, fields and submitters
#   LOCAL_IMPORT_TEMPLATES_FOLDER            copy only this folder
module LocalBootstrap
  MAX_REDIRECTS = 5
  PAGE_SIZE = 100

  module_function

  def call
    return if ENV['LOCAL_ADMIN_EMAIL'].blank?

    user = User.order(:id).first || create_admin!
    account = user.account

    api_keys.each { |key| user.access_tokens.find_or_create_by!(sha256: Digest::SHA256.hexdigest(key)) { |t| t.token = key } }
    update_app_url!(account)
    upsert_webhook!(account)
    Docuseal.refresh_default_url_options!
    import_templates(user) if ENV['LOCAL_IMPORT_TEMPLATES_FROM'].present?

    Rails.logger.info('[local bootstrap] done')
  end

  def api_keys
    ENV['LOCAL_API_KEYS'].to_s.split(',').map(&:strip).compact_blank.uniq
  end

  def create_admin!
    ApplicationRecord.transaction do
      account = Account.create!(name: 'Local', timezone: 'UTC', locale: 'en-US')
      user = account.users.create!(first_name: 'Local', last_name: 'Admin',
                                   email: ENV.fetch('LOCAL_ADMIN_EMAIL'), password: ENV.fetch('LOCAL_ADMIN_PASSWORD'))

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

  def upsert_webhook!(account)
    url = ENV['LOCAL_WEBHOOK_URL'].to_s

    return if url.blank?

    headers = ENV['LOCAL_WEBHOOK_HEADERS'].to_s.split(/[\n;]/).filter_map do |line|
      name, value = line.split(':', 2).map(&:strip)
      [name, value] if name.present? && value
    end.to_h

    webhook = WebhookUrl.where(account:).find { |item| item.url == url } || WebhookUrl.new(account:, url:)
    webhook.update!(events: WebhookUrl::EVENTS, secret: headers)
  end

  def import_templates(user)
    source = ENV['LOCAL_IMPORT_TEMPLATES_FROM'].chomp('/')

    api_keys.each do |key|
      each_source_template_id(source, key) do |id|
        next if Template.exists?(id:)

        data = get_json(URI("#{source}/templates/#{id}"), key)
        ApplicationRecord.transaction { import_template!(user, data) }

        Rails.logger.info("[local bootstrap] template #{id} \"#{data['name']}\" imported")
      rescue StandardError => e
        Rails.logger.error("[local bootstrap] template #{id} not imported: #{e.message}")
      end
    rescue StandardError => e
      Rails.logger.error("[local bootstrap] templates of #{source} not listed: #{e.message}")
    end
  end

  def each_source_template_id(source, key)
    after = nil

    loop do
      query = { limit: PAGE_SIZE, folder: ENV['LOCAL_IMPORT_TEMPLATES_FOLDER'].presence, after: }.compact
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

    Array(data['documents']).each do |document|
      attachment = Templates::CreateAttachments.handle_pdf_or_image(template, download(document))
      attachment.update!(uuid: document['uuid'])
    end

    template.update!(schema: data['schema'])
  end

  def download(document)
    response = fetch(URI(document['url']))
    tempfile = Tempfile.new(['template-document', File.extname(document['filename'].to_s)], binmode: true)

    tempfile.write(response.body)
    tempfile.rewind

    type = response['content-type'].to_s.split(';').first.presence || Marcel::MimeType.for(name: document['filename'])

    ActionDispatch::Http::UploadedFile.new(tempfile:, filename: document['filename'], type:)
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
