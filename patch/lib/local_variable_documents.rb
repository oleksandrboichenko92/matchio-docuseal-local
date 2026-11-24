# frozen_string_literal: true

# Documents of a submission created with variables. When a template has `variables_schema`, the
# open-source edition shows a submission its own documents (`submission.documents`), which only the
# Pro dynamic-document renderer creates; without them the form and the signed PDF have no pages.
#
# This fills them from the template's documents: every `[[variable name]]` placeholder found in a PDF's
# text is removed and the submission's value (or the schema default) is written in its place, at the
# placeholder's position and size, shrunk to fit before the next text on the line (e.g. the next table
# column) or the page margin. Documents without placeholders are
# reused as they are. Each copy keeps the template document's uuid, so field areas stay in place.
#
# Unlike the Pro renderer the text is not reflowed: a long value is written smaller on the same line.
module LocalVariableDocuments
  PLACEHOLDER = /\[\[([^\]]+)\]\]/
  PAGE_MARGIN = 36
  CELL_PADDING = 4
  MIN_FONT_SIZE = 5

  module CreateHook
    def call(...)
      super.tap { |submissions| submissions.each { |submission| LocalVariableDocuments.call(submission) } }
    end
  end

  module_function

  def call(submission)
    return if submission.template.blank? || submission.variables_schema.blank?
    return if Array(submission.template_schema).any? { |item| item['dynamic'] }
    return if submission.documents_attachments.exists?

    values = values_for(submission)
    template_documents = submission.template.schema_documents.preload(:blob, preview_images_attachments: :blob)

    (submission.template_schema.presence || submission.template.schema).each do |item|
      document = template_documents.find { |attachment| attachment.uuid == item['attachment_uuid'] }

      copy_document(submission, document, values) if document
    end
  rescue StandardError => e
    Rails.logger.error("[local variable documents] submission #{submission.id}: #{e.class}: #{e.message}")
  end

  def values_for(submission)
    submission.variables_schema.to_h.to_h do |name, schema|
      value = submission.variables.to_h.fetch(name) { schema.is_a?(Hash) ? schema['default'] : nil }

      [normalize(name), value.to_s]
    end
  end

  def normalize(name)
    name.to_s.gsub(/\s+/, '').downcase
  end

  def copy_document(submission, document, values)
    data = document.blob.download
    rendered = document.content_type == Templates::CreateAttachments::PDF_CONTENT_TYPE && render(data, values)

    unless rendered
      attachment = submission.documents_attachments.create!(blob: document.blob, uuid: document.uuid)
      attachment.preview_images.attach(document.preview_images.map(&:blob))

      return attachment
    end

    blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(rendered),
      filename: document.filename.to_s,
      content_type: document.content_type,
      metadata: document.blob.metadata.except('sha256')
                        .merge('sha256' => Base64.urlsafe_encode64(Digest::SHA256.digest(rendered)))
    )
    attachment = submission.documents_attachments.create!(blob:, uuid: document.uuid)
    pdf = Pdfium::Document.open_bytes(rendered)

    Templates::ProcessDocument.call(attachment, rendered, doc: pdf)
    attachment.blob.save!

    attachment
  ensure
    pdf&.close
  end

  # Returns the PDF with the placeholders replaced, or nil when it has none.
  def render(data, values)
    matches = LocalPdfText.find(data, PLACEHOLDER).select { |match| values.key?(normalize(match[:value])) }

    return if matches.empty?

    data = LocalPdfText.erase(data, matches)

    LocalPdfText.edit(data, matches.pluck(:page)) do |canvas, font, box, page_index|
      matches.select { |match| match[:page] == page_index }.each do |match|
        draw(canvas, font, box, match, values[normalize(match[:value])])
      end
    end
  end

  def draw(canvas, font, box, match, value)
    return if value.empty?

    rect = match[:lines].first
    height = rect[:top] - rect[:bottom]
    size = [height * 0.85, MIN_FONT_SIZE].max

    width = HexaPDF::Layout::TextFragment.create(value, font:, font_size: size).width
    available = (match[:right_limit] ? match[:right_limit] - CELL_PADDING : box.right - PAGE_MARGIN) - rect[:left]
    size = [size * available / width, MIN_FONT_SIZE].max if width > available && width.positive?

    canvas.fill_color(0, 0, 0).font(font, size:).text(value, at: [rect[:left], rect[:bottom] + (height * 0.2)])
  end
end
