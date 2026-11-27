# frozen_string_literal: true

# Lobees: POST /api/submissions/pdf (forma de la edición Pro).
describe 'Submission from PDF API' do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:headers) { { 'x-auth-token': author.access_token.token } }

  def build_pdf(lines = [])
    doc = HexaPDF::Document.new
    canvas = doc.pages.add.canvas
    canvas.font('Helvetica', size: 12)

    lines.each_with_index { |text, index| canvas.text(text, at: [72, 700 - (index * 60)]) }

    io = StringIO.new
    doc.write(io)

    Base64.strict_encode64(io.string)
  end

  it 'creates a submission from text tags with two roles' do
    file = build_pdf(['{{Firma cliente;type=signature;role=Cliente}}', '{{Firma empresa;type=signature;role=Empresa}}'])

    post '/api/submissions/pdf', headers:, params: {
      name: 'Contrato',
      send_email: false,
      documents: [{ name: 'contrato', file: }],
      submitters: [{ role: 'Cliente', email: 'cliente@example.com' }, { role: 'Empresa', email: 'empresa@example.com' }]
    }.to_json

    expect(response).to have_http_status(:ok)

    body = response.parsed_body

    expect(body['submitters'].pluck('role')).to eq(%w[Cliente Empresa])
    expect(body['submitters'].pluck('status')).to all(eq('awaiting'))

    template = Submission.find(body['id']).template

    expect(template.source).to eq('api')
    expect(template.folder.name).to eq('API')
    expect(template.fields.pluck('type')).to eq(%w[signature signature])
    expect(template.fields.map { |f| f['areas'].first['page'] }).to eq([0, 0])
  end

  it 'creates a submission from fields with areas' do
    post '/api/submissions/pdf', headers:, params: {
      send_email: false,
      documents: [{
        name: 'sin-tags',
        file: build_pdf(['Documento sin tags']),
        fields: [{ name: 'Firma', type: 'signature', role: 'Firmante',
                   areas: [{ x: 0.1, y: 0.8, w: 0.3, h: 0.05, page: 1 }] }]
      }],
      submitters: [{ role: 'Firmante', email: 'firmante@example.com' }]
    }.to_json

    expect(response).to have_http_status(:ok)

    area = Submission.find(response.parsed_body['id']).template.fields.first['areas'].first

    expect(area.slice('x', 'y', 'w', 'h', 'page')).to eq('x' => 0.1, 'y' => 0.8, 'w' => 0.3, 'h' => 0.05, 'page' => 0)
  end

  it 'turns datenow fields into read-only signing dates' do
    post '/api/submissions/pdf', headers:, params: {
      send_email: false,
      documents: [{
        name: 'fecha',
        file: build_pdf(['Documento']),
        fields: [{ name: 'Firma', type: 'signature', areas: [{ x: 0.1, y: 0.7, w: 0.3, h: 0.05, page: 1 }] },
                 { name: 'Fecha', type: 'datenow', areas: [{ x: 0.5, y: 0.7, w: 0.2, h: 0.03, page: 1 }] }]
      }],
      submitters: [{ email: 'firmante@example.com' }]
    }.to_json

    expect(response).to have_http_status(:ok)

    date = Submission.find(response.parsed_body['id']).template.fields.find { |f| f['name'] == 'Fecha' }

    expect(date.slice('type', 'readonly', 'default_value')).to eq('type' => 'date', 'readonly' => true,
                                                                  'default_value' => '{{date}}')
  end

  it 'returns 422 when the documents do not contain fields' do
    expect do
      post '/api/submissions/pdf', headers:, params: {
        documents: [{ name: 'vacio', file: build_pdf(['Nada']) }],
        submitters: [{ email: 'firmante@example.com' }]
      }.to_json
    end.not_to change(Template, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['error']).to be_present
  end

  it 'returns 401 without token' do
    post '/api/submissions/pdf', params: { documents: [], submitters: [] }.to_json

    expect(response).to have_http_status(:unauthorized)
  end
end
