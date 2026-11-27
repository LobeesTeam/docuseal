# DocuSeal para Lobees

Copia de [docusealco/docuseal](https://github.com/docusealco/docuseal) (edición
abierta, AGPL-3.0 con los términos adicionales de `LICENSE_ADDITIONAL_TERMS`:
se mantiene la mención a DocuSeal en la interfaz). Lobees la usa para firmar
documentos (pieza E136, `services/firma/proveedores/docuseal.js` en
lobees-api).

- Rama de trabajo: `lobees`, encima de la última etiqueta estable de DocuSeal
  (hoy **3.4.0**).
- `master` se deja igual que la de DocuSeal.

## Qué se ha cambiado y por qué

La edición abierta no trae `POST /api/submissions/pdf` (enviar a firmar un PDF
cualquiera sin plantilla hecha a mano): es de la edición Pro. Lobees genera
sus PDF y necesita esa ruta. Se ha añadido con **la misma forma que la de
Pro** ([documentación](https://www.docuseal.com/docs/api/create-a-submission-from-pdf)),
para que, si algún día se paga Pro, Lobees no cambie nada.

Ficheros (todo lo nuestro lleva un comentario «Lobees»):

| Fichero | Qué |
| --- | --- |
| `app/controllers/api/submissions_pdf_controller.rb` | La ruta. Hereda de `Api::SubmissionsController` y reutiliza su `create` (correos, orden, `require_email_2fa`, caducidad, webhook `submission.created`). |
| `lib/templates/find_text_tags.rb` | Lee los text tags `{{...}}` del PDF (la edición abierta no los lee) y los borra del PDF. |
| `config/routes.rb` | Una línea: `post 'submissions/pdf'`. |
| `spec/requests/submissions_pdf_spec.rb` | Pruebas RSpec de la ruta. |
| `docker-compose.lobees.yml` | Compose solo para probar en local (PostgreSQL, puerto 3300). |
| `LOBEES.md` | Este fichero. |

### Cómo funciona la ruta

1. Lee cada `documents[].file` (base64, con o sin `data:...;base64,`, o URL
   `https://`). Admite PDF e imágenes.
2. Busca los text tags `{{Nombre;type=signature;role=Cliente}}` y, salvo
   `remove_tags: false`, los borra del PDF que se firma.
   **Ojo:** para borrarlos se «aplana» la página (los campos de formulario
   del PDF de esa página pasan a ser dibujo).
3. Crea una plantilla con `source: api` en la carpeta «API» (o la de
   `folder_name`), con los roles de `submitters[].role`, de los tags y de
   `fields[].role`, en ese orden.
4. Casillas: las de formulario del PDF (al primer rol), las de los tags y las
   de `documents[].fields`. Sin ninguna casilla: **422**
   `{"error": "Documents do not contain fields"}` y no queda plantilla.
5. Envía con el mismo código que `POST /api/submissions` y responde el envío
   como `GET /api/submissions/:id`.

Cuerpo admitido (como Pro): `name`, `folder_name` (nuestro), `send_email`,
`order` (`preserved` | `random`), `expire_at`, `message: {subject, body}`,
`remove_tags`, `completed_redirect_url`, `bcc_completed`, `reply_to`,
`require_email_2fa`, `documents: [{name, file, position, fields: [{name, type,
role, required, readonly, title, description, default_value, options,
preferences, validation, areas: [{x, y, w, h, page, option}]}]}]`,
`submitters: [{role, email, name, phone, send_email, order, require_email_2fa,
metadata, values, external_id, completed, message, …}]` (lo mismo que
`POST /api/submissions`).

**Coordenadas de `areas`:** `x`, `y`, `w`, `h` relativas (0..1) al ancho y al
alto de la página, con `y` medida desde arriba; `page` empieza en **1**.
Internamente DocuSeal guarda `page` desde 0 (se resta 1 al guardar).

**`type: "datenow"`** (en tags y en `fields`, como Pro): la edición abierta no
tiene ese tipo; se guarda como `date` de solo lectura con valor `{{date}}`, que
DocuSeal cambia por la fecha de firma al completar. Formato: el de
`preferences: {format: "DD/MM/YYYY"}` si se manda; si no, según el idioma de la
cuenta (en inglés de EE. UU., `MM/DD/YYYY`; en los demás, `DD/MM/YYYY`).

**Text tags:** `{{Nombre;atributo=valor;…}}`. Atributos leídos: `type`
(`text` por defecto; `signature`, `initials`, `date`, `datenow`, `checkbox`,
`select`, `radio`, `multiple`, `image`, `file`, `number`, `phone`, `stamp`…),
`role`, `required` (sí por defecto), `readonly`, `default`, `title`,
`description`, `options` (separadas por comas), `option` (radio y multiple),
`validation`, `width` y `height` (en puntos del PDF; si no, el tamaño del
propio texto del tag), y como preferencias `format`, `font`, `font_size`,
`font_type`, `color`, `align`, `valign`, `mask`, `reasons`, `method`.
No se leen `condition`, `min`, `max`, `hidden`, `invite_via_field_role`.
Solo páginas sin girar.

## Construir la imagen

En Windows, clonar sin convertir finales de línea; si no, `bin/shakapacker`
queda con CRLF y la construcción falla con «exit code: 127»:

```
git clone -c core.autocrlf=false https://github.com/LobeesTeam/docuseal.git
```

```
docker build -t lobees/docuseal:3.4.0-lobees .
```

Probar en local:

```
docker compose -f docker-compose.lobees.yml up -d
```

y abrir `http://localhost:3300/setup` (crear la cuenta) y Ajustes › API
(token). La imagen no se publica desde los portátiles: la construye y
despliega IASERVER.

### HTTPS delante: obligatorio para `require_email_2fa`

La imagen va en modo producción y marca `secure` la cookie que recuerda que el
firmante ya metió el código. Si DocuSeal recibe la petición como HTTP, Rails no
la escribe y el firmante vuelve una y otra vez a «Enviar código de
verificación». Detrás de un proxy (Traefik, Caddy, nginx) este tiene que
mandar `X-Forwarded-Proto: https`. Comprobado en local el 27/11/2026.

### Variables de entorno en un servidor

| Variable | Para |
| --- | --- |
| `DATABASE_URL` | PostgreSQL (`postgresql://usuario:clave@host:5432/docuseal`). Sin ella usa SQLite en `/data/docuseal`. |
| `SECRET_KEY_BASE` | Clave de la aplicación. Si falta, la genera en `/data/docuseal/docuseal.env`: guardar ese volumen o fijarla. |
| `ENCRYPTION_SECRET` | Cifrado de los secretos guardados (por defecto, derivado de `SECRET_KEY_BASE`). **No cambiarla** después. |
| `APP_URL` | URL pública (`https://dev2.firma.lobees.com`). Es la que va en enlaces y descargas. También se puede fijar en /setup. |
| `HOST` | Nombre del host (por defecto `localhost`). |
| `FORCE_SSL` | Cualquier valor no vacío: redirige a HTTPS y cookies seguras. |
| `SMTP_ADDRESS`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`, `SMTP_DOMAIN`, `SMTP_AUTHENTICATION`, `SMTP_ENABLE_STARTTLS`, `SMTP_ENABLE_SSL`, `SMTP_FROM` | Correo saliente (avisos y códigos de `require_email_2fa`). También se puede configurar en Ajustes › Correo. |

### Pasar la prueba RSpec sin Ruby en el equipo

Con el compose de prueba levantado (usa su PostgreSQL):

```
docker run --rm --network docuseal-lobees_default -u root -e RAILS_ENV=test -e BUNDLE_WITHOUT= \
  -e DATABASE_URL=postgresql://docuseal:pruebas-local@postgres:5432/docuseal_test \
  -v "$PWD/spec:/app/spec" -v "$PWD/db:/app/db" -v "$PWD/.rspec:/app/.rspec" -w /app lobees/docuseal:3.4.0-lobees \
  sh -c "apk add --no-cache build-base git libpq-dev yaml-dev && bundle install && bin/rails db:create db:schema:load && bundle exec rspec spec/requests/submissions_pdf_spec.rb"
```

(`-p docuseal-lobees` al levantar el compose para que la red se llame así.)
Resultado el 27/11/2026: 5 ejemplos, 0 fallos.

## Actualizar a una versión nueva de DocuSeal

```
git fetch upstream --tags
git switch lobees
git merge <etiqueta-nueva>           # p. ej. 3.5.0
bundle exec rspec spec/requests/submissions_pdf_spec.rb   # si hay entorno Ruby
docker build -t lobees/docuseal:<etiqueta-nueva>-lobees .
git push origin lobees
```

Se fusiona (no `rebase`) para no reescribir la rama publicada: en Lobees nunca
se usa `push --force`. Para ver solo lo nuestro: `git diff <etiqueta> lobees`.
Los cambios son ficheros nuevos y una línea en `config/routes.rb`, así que los
conflictos deberían ser raros. Si DocuSeal
cambia `Api::SubmissionsController#create`, `build_create_json` o
`Templates::CreateAttachments.handle_pdf_or_image`, revisar el controlador.
