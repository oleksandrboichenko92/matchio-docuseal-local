# frozen_string_literal: true

# Finding text in a PDF with its position and writing over it, for LocalTextTags and
# LocalVariableDocuments. Positions are PDF points of the page's user space (origin bottom left).
module LocalPdfText
  FONT_PATH = '/fonts/GoNotoKurrent-Regular.ttf'
  SAME_LINE = 3

  module_function

  # Every match of `regex` (with one capture group):
  # { page:, value:, lines: [rect], right_limit:, page_width:, page_height: }. A match that wraps has one
  # rect per line; `right_limit` is where the next text on its first line starts (e.g. the next table
  # column), nil when there is none.
  def find(data, regex)
    document = Pdfium::Document.open_bytes(data)

    (0...document.page_count).flat_map do |page_index|
      page = document.get_page(page_index)
      nodes = content_order_nodes(page)
      text = nodes.map(&:content).join

      text.to_enum(:scan, regex).map do
        match = Regexp.last_match
        lines = line_rects(nodes[match.begin(0)...match.end(0)], page.width, page.height)
        others = nodes[0...match.begin(0)] + nodes[match.end(0)..]

        {
          page: page_index,
          value: match[1],
          lines:,
          right_limit: right_limit(lines.first, others, page.width, page.height),
          page_width: page.width,
          page_height: page.height
        }
      end
    ensure
      page&.close
    end
  ensure
    document&.close
  end

  # Like Pdfium::Page#text_nodes, but in content order: text_nodes sorts by line, which interleaves
  # text that wraps side by side in two columns (e.g. two tags next to each other).
  def content_order_nodes(page)
    text_page = Pdfium.FPDFText_LoadPage(page.page_ptr)
    rect = FFI::MemoryPointer.new(:float, 4)

    (0...Pdfium.FPDFText_CountChars(text_page)).filter_map do |index|
      codepoint = Pdfium.FPDFText_GetUnicode(text_page, index)

      next if codepoint.between?(0xD800, 0xDFFF) # tags and placeholders are plain text
      next if Pdfium.FPDFText_GetLooseCharBox(text_page, index, rect).zero?

      left, top, right, bottom = rect.read_array_of_float(4)

      next if right <= left || top <= bottom

      Pdfium::TextNode.new(codepoint.chr(Encoding::UTF_8), left / page.width, (page.height - top) / page.height,
                           (right - left) / page.width, (top - bottom) / page.height)
    end
  ensure
    Pdfium.FPDFText_ClosePage(text_page) if text_page && !text_page.null?
  end

  def right_limit(rect, nodes, width, height)
    nodes.filter_map do |node|
      top = height - (node.y * height)
      bottom = height - (node.endy * height)
      left = node.x * width

      left if left >= rect[:right] - 1 && top > rect[:bottom] && bottom < rect[:top]
    end.min
  end

  def line_rects(chars, width, height)
    chars.chunk_while { |a, b| (a.y - b.y).abs * height < SAME_LINE }.map do |line|
      {
        left: line.map(&:x).min * width,
        right: line.map(&:endx).max * width,
        top: height - (line.map(&:y).min * height),
        bottom: height - (line.map(&:endy).max * height)
      }
    end
  end

  # Yields the overlay canvas, the font and the page box of each page in `page_indexes`; returns the new PDF.
  def edit(data, page_indexes)
    pdf = HexaPDF::Document.new(io: StringIO.new(data))
    font = pdf.fonts.add(FONT_PATH)

    page_indexes.uniq.each do |page_index|
      page = pdf.pages[page_index]

      yield page.canvas(type: :overlay), font, page.box(:media), page_index
    end

    io = StringIO.new
    pdf.write(io, validate: false)
    io.string
  end

  # Removes the text of the matches from the PDF (not just covering it, so it is gone from the text layer too).
  def erase(data, matches)
    document = Pdfium::Document.open_bytes(data)
    pages = matches.group_by { |match| match[:page] }.map do |page_index, page_matches|
      page = document.get_page(page_index)
      page.redact(page_matches.flat_map { |match| match[:lines].map { |rect| redaction(rect, match) } })
      page
    end

    io = StringIO.new
    document.save(io)
    pages.each(&:close)
    io.string
  ensure
    document&.close
  end

  # Pdfium::Page#redact takes the top left and size as fractions of the page; 'white' draws no box.
  def redaction(rect, match)
    {
      'x' => (rect[:left] - 0.5) / match[:page_width],
      'y' => (match[:page_height] - rect[:top] - 0.5) / match[:page_height],
      'w' => (rect[:right] - rect[:left] + 1) / match[:page_width],
      'h' => (rect[:top] - rect[:bottom] + 1) / match[:page_height],
      'color' => 'white'
    }
  end
end
