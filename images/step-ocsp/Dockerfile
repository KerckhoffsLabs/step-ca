FROM cgr.dev/chainguard/wolfi-base:latest@sha256:cc7d4006ee760d035bbfb8475cabbed324d2ee400bfce8972742a318608d31fd AS build

RUN apk add --no-cache go-1.27 git

ARG STEP_OCSP_COMMIT=370a98dc897e4795edb14336d002e6eeecec92a6
WORKDIR /src
RUN git init -q . \
    && git remote add origin https://github.com/KerckhoffsLabs/step-ocsp.git \
    && git fetch -q --depth 1 origin "${STEP_OCSP_COMMIT}" \
    && git checkout -q FETCH_HEAD
RUN go mod download
# The Postgres tests skip without STEP_OCSP_TEST_DATABASE_URL; the rest run here.
RUN go test ./...
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /step-ocsp ./cmd/step-ocsp

FROM cgr.dev/chainguard/static:latest@sha256:218b3cb8fca3cd3a092905bf31228eaa4f1f9e5c3034ebfb3939e2661b2fec44
COPY --from=build /step-ocsp /usr/local/bin/step-ocsp
USER nonroot:nonroot
# step-ocsp run --config <file>: the chart passes the subcommand and config path as args.
ENTRYPOINT ["/usr/local/bin/step-ocsp"]
