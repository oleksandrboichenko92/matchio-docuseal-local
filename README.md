# matchio-docuseal-local

[DocuSeal](https://github.com/docusealco/docuseal) (open-source edition) with the server endpoints
that the hosted embedded signing form needs, so an app that embeds `<docuseal-form>` /
`@docuseal/react` `DocusealForm` can be run and tested end to end against a **local** DocuSeal
instead of the cloud.

**For local development and automated tests only.** Not affiliated with DocuSeal. Do not use it to
run production signing.

```
ghcr.io/oleksandrboichenko92/matchio-docuseal-local:latest
```

## Why

The open-source edition has the full API, signing pages, webhooks, emails, signed PDFs and audit
logs, but not the embedded form: its `/js/form.js` is an "Upgrade to Pro" stub and it has no
`/embed/*` endpoints. The embedded form script itself is served from `cdn.docuseal.com` and talks to
the server taken from its `src` (`embed_src` of a submitter), so it only needs that server to answer.

## What the patch adds

All in [`patch/`](patch), copied over the official image:

| File | What it does |
| --- | --- |
| `app/controllers/local_embed_forms_controller.rb` | `POST /embed/forms` (form data, built with the same models and helpers as the built-in `/s/:slug` page), `POST /embed/submit_form_decline`, `POST /embed/send_submission_email` (no-op) |
| `app/controllers/local_embed_submit_controller.rb` | Form steps from the embed: the built-in submit logic without the CSRF token; the final step answers with the submitter JSON, which the form needs to fire `completed` / `onComplete` |
| `config/initializers/zz_local_embed.rb` | CORS (incl. preflight) for the paths the form calls, drops the `/embed` prefix the form puts in front of the regular endpoints, routes cross-origin submits to the controller above |
| `lib/local_bootstrap.rb`, `config/initializers/zz_local_bootstrap.rb` | Optional setup from env on start: admin, API keys, app URL, webhook, templates copied from another DocuSeal (see below) |
| `lib/local_text_tags.rb` | Copied dynamic-document templates: field positions from the text tags (`{{name;role=...;width=...;height=...}}`) left in their PDF, tags covered |
| `lib/local_variable_documents.rb`, `config/initializers/zz_local_variable_documents.rb` | Submissions with variables: the submission's own documents, with `[[variable]]` placeholders replaced by the values |
| `lib/local_pdf_text.rb` | Shared: text with positions (PDFium) and drawing over it (HexaPDF) |

The built-in signing page keeps its own controller and CSRF check. Nothing else is changed.

Checked with DocuSeal `3.4.0`: an embedded form opened from another origin loads, is filled and
signed (drawn signature, date, prefilled read-only fields), fires `load` and `completed`, and
DocuSeal sends `form.viewed`, `form.started`, `form.completed`, `submission.completed` (with the
signed PDF) as usual; `form.declined` with the reason, `submission.expired` and
`submission.archived` also work.

## Run

```yaml
services:
  docuseal:
    image: ghcr.io/oleksandrboichenko92/matchio-docuseal-local:latest
    ports:
      - 3020:3000
    environment:
      - HOST=localhost:3020
      # optional: emails through a local SMTP catcher (e.g. mailhog)
      - SMTP_ADDRESS=mailhog
      - SMTP_PORT=1025
      - SMTP_ENABLE_STARTTLS=false
    extra_hosts:
      - host.docker.internal:host-gateway
    volumes:
      - docuseal-data:/data # SQLite database + uploaded files

volumes:
  docuseal-data:
```

Idle footprint is about 200 MB RAM; it starts in 20–30 s.

## Setup from env

On each start (in the background, after migrations) the instance configures itself when
`LOCAL_ACCOUNT_1_ADMIN_EMAIL` (or, for a single account, `LOCAL_ADMIN_EMAIL`) is set. Every step is
idempotent.

### Accounts

Like the cloud, where each tenant of your backend has its own DocuSeal account, the instance can hold
several accounts: each with its own admin, API key, templates and webhook. A key only sees its own
account's templates and submissions, and each account's events go to its own webhook. Accounts are
numbered from 1, up to the first number without `LOCAL_ACCOUNT_<N>_ADMIN_EMAIL`.

| Variable | What it does |
| --- | --- |
| `LOCAL_ACCOUNT_<N>_ADMIN_EMAIL` | admin of account N, created on the first start, like `/setup`; the account is found by it on later starts |
| `LOCAL_ACCOUNT_<N>_ADMIN_PASSWORD` | its password; default `LOCAL_ADMIN_PASSWORD` |
| `LOCAL_ACCOUNT_<N>_NAME` | account name; default `Local N` |
| `LOCAL_ACCOUNT_<N>_API_KEY` | key accepted as the admin's API key (`X-Auth-Token`), e.g. the key your backend already has for that tenant; a key an earlier start gave to another account moves to this one |
| `LOCAL_ACCOUNT_<N>_TEMPLATE_FOLDER` | folder whose templates are copied with that key (see `LOCAL_IMPORT_TEMPLATES_FROM`); blank copies all templates of the key |
| `LOCAL_ACCOUNT_<N>_WEBHOOK_URL` | webhook of the account for all events, e.g. `http://app:3000/api/webhooks` (compose service name) |
| `LOCAL_ACCOUNT_<N>_WEBHOOK_HEADERS` | headers sent with it, `Name: value`, several separated by `;` |

Shared by all accounts:

| Variable | What it does |
| --- | --- |
| `LOCAL_APP_URL` | app URL used in `embed_src`, signed document and audit log links; the browser must reach it, e.g. `http://localhost:3020` |
| `LOCAL_ADMIN_PASSWORD` | admin password of the accounts without their own |
| `LOCAL_IMPORT_TEMPLATES_FROM` | API of another DocuSeal, e.g. `https://api.docuseal.com`: each account's templates are copied there with its key, keeping the template ids and the uuids of documents, fields and submitters; ones already present are skipped |
| `LOCAL_BOOTSTRAP_DONE_FILE` | file written when the setup has finished, default `/tmp/local-bootstrap-done`; removed at the start of the setup, so a healthcheck can wait for the accounts and templates (`test -f /tmp/local-bootstrap-done`) |

```yaml
    environment:
      - LOCAL_APP_URL=http://localhost:3020
      - LOCAL_ADMIN_PASSWORD=local-docuseal
      - LOCAL_IMPORT_TEMPLATES_FROM=https://api.docuseal.com
      - LOCAL_ACCOUNT_1_NAME=Tenant A
      - LOCAL_ACCOUNT_1_ADMIN_EMAIL=admin@docuseal.local
      - LOCAL_ACCOUNT_1_API_KEY=${TENANT_A_DOCUSEAL_API_KEY}
      - LOCAL_ACCOUNT_1_TEMPLATE_FOLDER=dev
      - LOCAL_ACCOUNT_1_WEBHOOK_URL=http://app:3000/api/webhooks
      - LOCAL_ACCOUNT_1_WEBHOOK_HEADERS=X-API-KEY:tenant-a:${TENANT_A_WEBHOOK_SECRET}
      - LOCAL_ACCOUNT_2_NAME=Tenant B
      - LOCAL_ACCOUNT_2_ADMIN_EMAIL=admin-b@docuseal.local
      - LOCAL_ACCOUNT_2_API_KEY=${TENANT_B_DOCUSEAL_API_KEY}
      - LOCAL_ACCOUNT_2_TEMPLATE_FOLDER=Tenant B / development
      - LOCAL_ACCOUNT_2_WEBHOOK_URL=http://app:3000/api/webhooks
      - LOCAL_ACCOUNT_2_WEBHOOK_HEADERS=X-API-KEY:tenant-b:${TENANT_B_WEBHOOK_SECRET}
```

Template ids are global, as in the cloud: a template already copied into one account is not copied
again into another. A `/data` set up before the accounts were split keeps every template in the first
account (the log warns about each one); start from an empty `/data` to copy them into their own
accounts.

### Single account

Without `LOCAL_ACCOUNT_1_ADMIN_EMAIL` these variables set up one account, as before:

| Variable | What it does |
| --- | --- |
| `LOCAL_ADMIN_EMAIL`, `LOCAL_ADMIN_PASSWORD` | admin created on the first start, like `/setup` |
| `LOCAL_API_KEYS` | comma-separated keys accepted as the admin's API keys (`X-Auth-Token`) |
| `LOCAL_WEBHOOK_URL` | webhook for all events |
| `LOCAL_WEBHOOK_HEADERS` | headers sent with it, `Name: value`, several separated by `;` |
| `LOCAL_IMPORT_TEMPLATES_FOLDERS` | comma-separated folder per key, in the order of `LOCAL_API_KEYS` (e.g. `dev,IWT / development`); a blank one copies all templates of that key |

`LOCAL_APP_URL`, `LOCAL_IMPORT_TEMPLATES_FROM` and `LOCAL_BOOTSTRAP_DONE_FILE` work as above.

### Templates

The open-source API cannot create templates from files, so copying them this way is the only
scripted option; without it, create the templates in the UI.

Dynamic documents (a Pro feature: a document laid out from source with variables and text tags) are
copied as the PDF the API returns. Its text tags give the field positions, and per submission the
`[[variable]]` placeholders are replaced with the values at their place, in the bundled Go Noto font,
shrunk to fit the line. Unlike the Pro renderer the text is not reflowed.

Without either admin email: open http://localhost:3020, create the admin (app URL
`http://localhost:3020`), take the API key in **Settings → API**, set the webhook in
**Settings → Webhooks** and add the templates in the UI.

## Notes

- The embedded form script is loaded from `cdn.docuseal.com`, so the browser needs internet access.
  If DocuSeal changes the form's protocol, the patch may need an update.
- Signing order and other behaviour follow the open-source edition (`enforce signing order` and the
  template's `submitters_order` preference), the same rules as the built-in signing page.
- To move to a newer DocuSeal, change `DOCUSEAL_VERSION` in the `Dockerfile` and the workflow, and
  check the endpoints again.

## License

DocuSeal is licensed under AGPL-3.0 with additional terms ([`LICENSE`](LICENSE),
[`LICENSE_ADDITIONAL_TERMS`](LICENSE_ADDITIONAL_TERMS)); this patch is distributed under the same
license, and the DocuSeal attribution in the UI is kept.
