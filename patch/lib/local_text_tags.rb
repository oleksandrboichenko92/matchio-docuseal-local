# frozen_string_literal: true

# Field positions of an imported dynamic-document template. The API gives such fields no position
# (`areas` hold only uuids): the Pro renderer lays them out from text tags in the document, e.g.
# `{{signer full name;role=host;font_size=11;width=280;height=23}}` or
# `{{type=signature;role=host;width=280;height=53}}`. The PDF the API returns still contains the tags,
# so each tag gives its field's area (page, top left of the tag, `width` x `height` points), and the
# tags are removed from the document.
module LocalTextTags
  TAG = /\{\{([^}]+)\}\}/
  TYPE_ALIASES = { 'datenow' => 'date' }.freeze

  module_function

  # Returns [pdf_without_tags, fields_with_areas].
  def call(data, fields:, submitters:, attachment_uuid:)
    tags = LocalPdfText.find(data, TAG).map { |match| match.merge(parse(match[:value])) }

    return [data, fields] if tags.empty?

    fields = position_fields(fields.deep_dup, tags, submitters, attachment_uuid)
    data = LocalPdfText.erase(data, tags)

    [data, fields]
  end

  def parse(content)
    parts = content.split(';').map(&:strip)
    params = parts.filter_map { |part| part.split('=', 2) if part.include?('=') }.to_h

    { name: parts.find { |part| part.exclude?('=') }, params: }
  end

  def position_fields(fields, tags, submitters, attachment_uuid)
    tags.each do |tag|
      submitter = submitters.find { |item| normalize(item['name']) == normalize(tag[:params]['role']) }
      field = find_field(fields, tag, submitter)

      next unless field

      area = field['areas']&.first || {}
      field['areas'] = [area.merge(area_for(tag, attachment_uuid))]
    end

    fields
  end

  def find_field(fields, tag, submitter)
    open = fields.reject { |field| field['areas'].present? && field['areas'].all? { |area| area.key?('page') } }
    open = open.select { |field| field['submitter_uuid'] == submitter['uuid'] } if submitter

    type = TYPE_ALIASES.fetch(tag[:params]['type'].to_s, tag[:params]['type'].presence || 'text')
    name = normalize(tag[:name])

    open.find { |field| name.present? && normalize(field['name']) == name } ||
      open.find { |field| field['name'].blank? && field['type'] == type }
  end

  def area_for(tag, attachment_uuid)
    rect = tag[:lines].first
    width = (tag[:params]['width'].presence || (rect[:right] - rect[:left])).to_f
    height = (tag[:params]['height'].presence || (rect[:top] - rect[:bottom])).to_f

    {
      'attachment_uuid' => attachment_uuid,
      'page' => tag[:page],
      'x' => rect[:left] / tag[:page_width],
      'y' => (tag[:page_height] - rect[:top]) / tag[:page_height],
      'w' => width / tag[:page_width],
      'h' => height / tag[:page_height]
    }
  end

  def normalize(value)
    value.to_s.gsub(/\s+/, '').downcase
  end
end
