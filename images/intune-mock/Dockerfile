# Intune mock from step-intune: a test double of Entra ID, Graph discovery and the Intune SCEP API.
# For local development and tests only (docs/local-development.md); never deploy it in production.
# CI builds it to keep it working, but releases don't publish it: build it where you need it.
# Keep STEP_INTUNE_COMMIT the same as in images/step-intune, so the mock matches the bridge.
FROM cgr.dev/chainguard/wolfi-base:latest@sha256:bfabb3bc945076de490603cd5bd0592c5cc1ae32b5f98450816754a08bd0ab3b AS build

RUN apk add --no-cache go-1.27 git

ARG STEP_INTUNE_COMMIT=49925bc3955787e7977b49ef93d71122a51b4678
WORKDIR /src
RUN git init -q . \
    && git remote add origin https://github.com/KerckhoffsLabs/step-intune.git \
    && git fetch -q --depth 1 origin "${STEP_INTUNE_COMMIT}" \
    && git checkout -q FETCH_HEAD
RUN go mod download
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /intune-mock ./cmd/intune-mock

FROM cgr.dev/chainguard/static:latest@sha256:9616212efb30553fb3426d2ce6dc82ff0c0199b209052683a76401331b654b80
COPY --from=build /intune-mock /usr/local/bin/intune-mock
USER nonroot:nonroot
# Configured with MOCK_* environment variables (MOCK_CERT, MOCK_KEY, MOCK_BASE_URL, ...).
ENTRYPOINT ["/usr/local/bin/intune-mock"]
