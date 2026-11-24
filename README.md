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
    extra_hosts:
      - host.docker.internal:host-gateway
    volumes:
      - docuseal-data:/data # SQLite database + uploaded files

volumes:
  docuseal-data:
```

Idle footprint is about 200 MB RAM; it starts in 20–30 s.

## First start

1. Open http://localhost:3020 and create the admin account. Use `http://localhost:3020` as the app
   URL: it is used in `embed_src`, signed document and audit log links, so the browser must reach it.
2. **Settings → API**: copy the API key (`X-Auth-Token`) for your backend.
3. **Settings → Webhooks**: point the webhook to your local backend (from the container, the host is
   `http://host.docker.internal:<port>/...`, or the compose service name), select the events, and add
   any header your backend checks.
4. **Templates**: upload the documents and add the fields and signer roles your backend expects. The
   open-source API cannot create templates from files, so this is done in the UI.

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
