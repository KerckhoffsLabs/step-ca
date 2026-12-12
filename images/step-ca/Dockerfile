FROM cgr.dev/chainguard/wolfi-base:latest@sha256:bfabb3bc945076de490603cd5bd0592c5cc1ae32b5f98450816754a08bd0ab3b AS go

RUN apk add --no-cache go-1.27 git

FROM go AS build
ARG STEP_CA_VERSION=0.30.2
ARG STEP_CA_COMMIT=6e8ec61405239cf3f37b2bbf260a587b7d2e4e31
WORKDIR /src
RUN git clone -q --depth 1 --branch "v${STEP_CA_VERSION}" https://github.com/smallstep/certificates.git . \
    && commit="$(git rev-parse HEAD)" \
    && { [ "$commit" = "${STEP_CA_COMMIT}" ] \
         || { echo "v${STEP_CA_VERSION} is ${commit}, expected ${STEP_CA_COMMIT}" >&2; exit 1; }; }
RUN go mod download
RUN CGO_ENABLED=0 go build -ldflags="-w -X main.Version=${STEP_CA_VERSION}" -o /step-ca ./cmd/step-ca

FROM go AS build-kms-plugin
ARG STEP_KMS_PLUGIN_VERSION=0.17.0
ARG STEP_KMS_PLUGIN_COMMIT=ade1d6c998c6fb6dff4739d0cbbb52abfbf8c796
WORKDIR /src
RUN git clone -q --depth 1 --branch "v${STEP_KMS_PLUGIN_VERSION}" https://github.com/smallstep/step-kms-plugin.git . \
    && commit="$(git rev-parse HEAD)" \
    && { [ "$commit" = "${STEP_KMS_PLUGIN_COMMIT}" ] \
         || { echo "v${STEP_KMS_PLUGIN_VERSION} is ${commit}, expected ${STEP_KMS_PLUGIN_COMMIT}" >&2; exit 1; }; }
RUN go mod download
RUN CGO_ENABLED=0 go build -trimpath \
    -ldflags="-s -w -X github.com/smallstep/step-kms-plugin/cmd.Version=${STEP_KMS_PLUGIN_VERSION}" \
    -o /step-kms-plugin .

FROM cgr.dev/chainguard/static:latest@sha256:9616212efb30553fb3426d2ce6dc82ff0c0199b209052683a76401331b654b80
COPY --from=build /step-ca /usr/local/bin/step-ca
COPY --from=build-kms-plugin /step-kms-plugin /usr/local/bin/step-kms-plugin
USER nonroot:nonroot

ENTRYPOINT ["/usr/local/bin/step-ca"]
CMD ["/etc/step-ca/config/ca.json"]
