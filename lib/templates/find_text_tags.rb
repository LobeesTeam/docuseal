# frozen_string_literal: true

# Lobees: lee los text tags {{...}} de un PDF y los convierte en casillas de
# DocuSeal (misma sintaxis que la edición Pro). Opcionalmente los borra del PDF.
#
#   {{Nombre;type=signature;role=Cliente;required=true;width=150;height=40}}
#
# Coordenadas de salida como las guarda DocuSeal: x, y, w, h relativas (0..1)
# al tamaño de la página, y desde arriba, page desde 0.
module Templates
  module FindTextTags
    TAG_REGEXP = /\{\{([^{}]*?)\}\}/
    FALSE_VALUES = %w[false 0 no].freeze
    TRUE_VALUES = %w[true 1 yes].freeze
    PREFERENCE_KEYS = %w[format font font_size font_type color align valign mask reasons method].freeze
    OPTION_TYPES = %w[radio multiple].freeze
    SELECT_TYPES = %w[select radio multiple].freeze

    Tag = Struct.new(:page, :x, :y, :w, :h, :attrs, keyword_init: true)

    module_function

    # Devuelve [tags, pdf_bytes]. pdf_bytes es el PDF sin los tags si remove_tags
    # y había alguno; si no, los mismos bytes de entrada.
    def call(data, remove_tags: true)
      doc = Pdfium::Document.open_bytes(data)

      tags = []

      doc.page_count.times do |page_index|
        page = doc.get_page(page_index)

        tags.concat(find_page_tags(page))
      end

      return [tags, data] if tags.empty? || !remove_tags

      tags.group_by(&:page).each do |page_index, page_tags|
        rects = page_tags.map do |tag|
          { 'x' => tag.x, 'y' => tag.y, 'w' => tag.w, 'h' => tag.h, 'color' => 'white' }
        end

        doc.get_page(page_index).redact(rects)
      end

      io = StringIO.new
      doc.save(io)

      [tags, io.string]
    ensure
      doc&.close
    end

    def find_page_tags(page)
      chars, boxes = read_chars(page)

      return [] if chars.empty?

      text = chars.join

      text.to_enum(:scan, TAG_REGEXP).filter_map do
        match = Regexp.last_match

        tag_boxes = boxes[match.begin(0)...match.end(0)].compact

        next if tag_boxes.empty?

        left = tag_boxes.pluck(0).min
        right = tag_boxes.pluck(1).max
        bottom = tag_boxes.pluck(2).min
        top = tag_boxes.pluck(3).max

        attrs = parse_attrs(match[1])

        w = attrs['width'].to_f.positive? ? attrs['width'].to_f : right - left
        h = attrs['height'].to_f.positive? ? attrs['height'].to_f : top - bottom

        Tag.new(page: page.page_index,
                x: left / page.width,
                y: (page.height - top) / page.height,
                w: w / page.width,
                h: h / page.height,
                attrs:)
      end
    end

    # Un carácter por índice de Pdfium (los pares sustitutos se sustituyen por
    # U+FFFD para no descuadrar índices) y su caja [left, right, bottom, top].
    def read_chars(page)
      text_page = Pdfium.FPDFText_LoadPage(page.page_ptr)

      return [[], []] if text_page.null?

      count = Pdfium.FPDFText_CountChars(text_page)
      left_ptr, right_ptr, bottom_ptr, top_ptr = Array.new(4) { FFI::MemoryPointer.new(:double) }

      chars = []
      boxes = []

      count.times do |index|
        codepoint = Pdfium.FPDFText_GetUnicode(text_page, index)

        chars << (codepoint.between?(0xD800, 0xDFFF) || codepoint.zero? ? "�" : codepoint.chr(Encoding::UTF_8))

        boxes <<
          if Pdfium.FPDFText_GetCharBox(text_page, index, left_ptr, right_ptr, bottom_ptr, top_ptr).zero?
            nil
          else
            box = [left_ptr.read_double, right_ptr.read_double, bottom_ptr.read_double, top_ptr.read_double]

            box[1] > box[0] && box[3] > box[2] ? box : nil
          end
      end

      [chars, boxes]
    ensure
      Pdfium.FPDFText_ClosePage(text_page) if text_page && !text_page.null?
    end

    def parse_attrs(body)
      body.split(';').each_with_index.each_with_object({}) do |(part, index), acc|
        key, value = part.split('=', 2).map { |e| e.to_s.strip }

        if value.nil?
          acc['name'] = key if index.zero? && key.present?
        elsif key.present?
          acc[key.downcase] = value
        end
      end
    end

    # Convierte los tags en casillas de plantilla. roles: { 'nombre del rol' => uuid }.
    def build_fields(tags, attachment_uuid:, default_submitter_uuid:, roles:)
      fields = []

      tags.each do |tag|
        attrs = tag.attrs
        type = attrs['type'].presence || 'text'
        type = 'date' if type == 'datenow'

        area = { 'page' => tag.page, 'x' => tag.x, 'y' => tag.y, 'w' => tag.w, 'h' => tag.h,
                 'attachment_uuid' => attachment_uuid }

        submitter_uuid = roles.find { |name, _| name.casecmp?(attrs['role'].to_s) }&.last || default_submitter_uuid

        if type.in?(OPTION_TYPES) && attrs['name'].present?
          existing = fields.find do |f|
            f['type'] == type && f['name'] == attrs['name'] && f['submitter_uuid'] == submitter_uuid
          end
        end

        field = existing || build_field(attrs, type, submitter_uuid)

        if type.in?(OPTION_TYPES) && attrs['option'].present?
          option = field['options'].find { |o| o['value'] == attrs['option'] }
          option ||= { 'value' => attrs['option'], 'uuid' => SecureRandom.uuid }.tap { |o| field['options'] << o }

          area['option_uuid'] = option['uuid']
        end

        field['areas'] << area

        fields << field unless existing
      end

      fields
    end

    def build_field(attrs, type, submitter_uuid)
      field = {
        'uuid' => SecureRandom.uuid,
        'submitter_uuid' => submitter_uuid,
        'name' => attrs['name'].to_s,
        'type' => type,
        'required' => !FALSE_VALUES.include?(attrs['required'].to_s.downcase),
        'preferences' => attrs.slice(*PREFERENCE_KEYS),
        'areas' => []
      }

      field['readonly'] = true if TRUE_VALUES.include?(attrs['readonly'].to_s.downcase)
      field['title'] = attrs['title'] if attrs['title'].present?
      field['description'] = attrs['description'] if attrs['description'].present?
      field['default_value'] = attrs['default'] if attrs['default'].present?
      field['validation'] = { 'pattern' => attrs['validation'] } if attrs['validation'].present?

      if attrs['type'] == 'datenow'
        field['readonly'] = true
        field['default_value'] = '{{date}}'
      end

      if type.in?(SELECT_TYPES)
        field['options'] = attrs['options'].to_s.split(',').map(&:strip).compact_blank.map do |value|
          { 'value' => value, 'uuid' => SecureRandom.uuid }
        end
      end

      field
    end
  end
end
