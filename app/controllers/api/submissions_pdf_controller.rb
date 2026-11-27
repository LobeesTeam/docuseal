# frozen_string_literal: true

# Lobees: POST /api/submissions/pdf con la misma forma que la edición Pro
# (https://www.docuseal.com/docs/api/create-a-submission-from-pdf).
#
# Crea una plantilla con source "api" en la carpeta «API» (o folder_name) a
# partir de los documentos (base64 o URL), con las casillas de los text tags
# {{...}}, las de formulario del PDF y las de documents[].fields, y la envía con
# el mismo código que POST /api/submissions (Api::SubmissionsController#create):
# correos, orden, require_email_2fa, caducidad y webhook submission.created.
#
# documents[].fields[].areas: x, y, w, h relativas (0..1) al tamaño de la
# página, con y desde arriba; page empieza en 1 (como Pro).
module Api
  class SubmissionsPdfController < SubmissionsController
    DEFAULT_FOLDER_NAME = 'API'
    DATA_URI_REGEXP = /\Adata:[^;,]*;base64,/
    SELECT_TYPES = %w[select radio multiple].freeze

    InvalidDocument = Class.new(StandardError)

    before_action only: :pdf do
      authorize!(:create, Template)
      authorize!(:create, Submission)
    end

    def pdf
      validate_pdf_params!

      documents = read_documents
      @template = build_template(documents)

      if @template.fields.blank?
        @template.destroy!

        return render json: { error: 'Documents do not contain fields' }, status: :unprocessable_content
      end

      params[:template_id] = @template.id

      WebhookUrls.enqueue_events(@template, 'template.created')

      create

      @template.destroy! if response.status != 200 && @template.submissions.blank?
    rescue InvalidDocument, Templates::CreateAttachments::PdfEncrypted, Templates::CreateAttachments::InvalidFileType,
           DownloadUtils::UnableToDownload, Pdfium::PdfiumError, ArgumentError => e
      @template&.destroy! if @template&.persisted?

      render json: { error: e.message }, status: :unprocessable_content
    end

    private

    def build_create_json(submissions)
      return super unless action_name == 'pdf'

      submission = Submission.find(submissions.first.id)

      json = Submissions::SerializeForApi.call(submission, nil, params)

      # Como Pro: cada firmante con su embed_src (enlace para firmar).
      json['submitters'].each do |s|
        s['embed_src'] =
          Rails.application.routes.url_helpers.submit_form_url(slug: s['slug'], **Docuseal.default_url_options)
      end

      json
    end

    def validate_pdf_params!
      error = Params::BaseValidator::InvalidParameterError

      raise error, 'documents is required' if params[:documents].blank?
      raise error, 'documents must be an Array' unless params[:documents].is_a?(Array)

      params[:documents].each_with_index do |doc, index|
        raise error, "documents[#{index}] must be a Hash" unless doc.respond_to?(:key?)
        raise error, "documents[#{index}].file is required" if doc[:file].blank?
        raise error, "documents[#{index}].fields must be an Array" if doc.key?(:fields) && !doc[:fields].is_a?(Array)
      end

      Params::SubmissionCreateValidator.call(params.merge(template_id: 0))
    end

    def read_documents
      docs = params[:documents].each_with_index.sort_by { |doc, index| [doc[:position] || index, index] }.map(&:first)

      docs.each_with_index.map do |doc, index|
        data = read_file(doc[:file].to_s)
        content_type = Marcel::MimeType.for(StringIO.new(data))

        unless content_type == Templates::CreateAttachments::PDF_CONTENT_TYPE || content_type.include?('image')
          raise InvalidDocument, "documents[#{index}].file must be a PDF or an image"
        end

        tags = []

        if content_type == Templates::CreateAttachments::PDF_CONTENT_TYPE
          tags, data = Templates::FindTextTags.call(data, remove_tags: !params[:remove_tags].in?([false, 'false']))
        end

        name = doc[:name].presence || "Document #{index + 1}"
        ext = content_type == Templates::CreateAttachments::PDF_CONTENT_TYPE ? '.pdf' : ".#{content_type.split('/').last}"

        { name:, filename: File.extname(name).present? ? name : "#{name}#{ext}", data:, content_type:, tags:,
          fields: Array.wrap(doc[:fields]) }
      end
    end

    def read_file(file)
      if file.match?(%r{\Ahttps?://}i)
        DownloadUtils.call(file, validate: true).body
      else
        Base64.decode64(file.sub(DATA_URI_REGEXP, ''))
      end
    end

    def build_template(documents)
      template = Template.new(account: current_account, author: current_user, source: :api)
      template.name = params[:name].presence || File.basename(documents.first[:name].to_s, '.*')
      template.folder = TemplateFolders.find_or_create_by_name(current_user,
                                                               params[:folder_name].presence || DEFAULT_FOLDER_NAME)
      template.submitters = collect_roles(documents).map { |name| { 'name' => name, 'uuid' => SecureRandom.uuid } }

      Templates.maybe_assign_access(template)

      template.save!

      roles = template.submitters.to_h { |s| [s['name'], s['uuid']] }
      default_uuid = template.submitters.first['uuid']

      schema = []
      fields = []

      documents.each do |doc|
        file = ActionDispatch::Http::UploadedFile.new(tempfile: StringIO.new(doc[:data]), filename: doc[:filename],
                                                      type: doc[:content_type])

        attachment = Templates::CreateAttachments.handle_pdf_or_image(template, file, doc[:data], {},
                                                                      extract_fields: true)

        schema << { 'attachment_uuid' => attachment.uuid, 'name' => doc[:name] }

        fields.concat(Templates::ProcessDocument.normalize_attachment_fields(template, [attachment]))
        fields.concat(Templates::FindTextTags.build_fields(doc[:tags], attachment_uuid: attachment.uuid,
                                                                       default_submitter_uuid: default_uuid, roles:))
        fields.concat(build_param_fields(doc[:fields], attachment.uuid, default_uuid, roles))
      end

      template.update!(schema:, fields:)

      template
    end

    def collect_roles(documents)
      roles = Array.wrap(params[:submitters]).filter_map { |s| s[:role].presence if s.respond_to?(:key?) }

      documents.each do |doc|
        roles.concat(doc[:tags].filter_map { |tag| tag.attrs['role'].presence })
        roles.concat(doc[:fields].filter_map { |f| f[:role].presence if f.respond_to?(:key?) })
      end

      roles = roles.map(&:to_s).uniq { |name| name.downcase }

      submitters_count = Array.wrap(params[:submitters]).size

      roles << I18n.t(:first_party) if roles.empty?

      while roles.size < submitters_count
        roles << "#{I18n.t(:party)} #{roles.size + 1}"
      end

      roles
    end

    def build_param_fields(fields_params, attachment_uuid, default_uuid, roles)
      fields_params.filter_map do |f|
        next unless f.respond_to?(:key?)

        type = f[:type].presence || 'text'
        datenow = type == 'datenow'
        type = 'date' if datenow
        submitter_uuid = roles.find { |name, _| name.casecmp?(f[:role].to_s) }&.last || default_uuid

        field = {
          'uuid' => SecureRandom.uuid,
          'submitter_uuid' => submitter_uuid,
          'name' => f[:name].to_s,
          'type' => type,
          'required' => !f[:required].in?([false, 'false']),
          'preferences' => f[:preferences].respond_to?(:to_unsafe_h) ? f[:preferences].to_unsafe_h : {},
          'areas' => []
        }

        field['readonly'] = true if f[:readonly].in?([true, 'true'])
        field['title'] = f[:title] if f[:title].present?
        field['description'] = f[:description] if f[:description].present?
        field['default_value'] = f[:default_value] if f[:default_value].present?
        field['validation'] = f[:validation].to_unsafe_h if f[:validation].respond_to?(:to_unsafe_h)

        # datenow (Pro): fecha de firma, rellenada sola y de solo lectura.
        if datenow
          field['readonly'] = true
          field['default_value'] = '{{date}}'
        end

        if type.in?(SELECT_TYPES)
          field['options'] = Array.wrap(f[:options]).map { |value| { 'value' => value.to_s, 'uuid' => SecureRandom.uuid } }
        end

        Array.wrap(f[:areas]).each do |area|
          next unless area.respond_to?(:key?)

          attrs = {
            'page' => [area[:page].to_i - 1, 0].max,
            'x' => area[:x].to_f, 'y' => area[:y].to_f, 'w' => area[:w].to_f, 'h' => area[:h].to_f,
            'attachment_uuid' => attachment_uuid
          }

          if area[:option].present? && field['options']
            option = field['options'].find { |o| o['value'] == area[:option].to_s }
            option ||= { 'value' => area[:option].to_s, 'uuid' => SecureRandom.uuid }.tap { |o| field['options'] << o }
            attrs['option_uuid'] = option['uuid']
          end

          field['areas'] << attrs if attrs['w'].positive? && attrs['h'].positive?
        end

        field if field['areas'].present?
      end
    end
  end
end
