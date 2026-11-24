# DocuSeal (open-source edition) + the endpoints the hosted embedded signing form needs.
# For local development and automated tests only.
ARG DOCUSEAL_VERSION=3.4.0
FROM docuseal/docuseal:${DOCUSEAL_VERSION}

COPY patch/ /app/
