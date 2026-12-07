FROM cgr.dev/chainguard/wolfi-base:latest@sha256:cc7d4006ee760d035bbfb8475cabbed324d2ee400bfce8972742a318608d31fd AS build

RUN apk add --no-cache go-1.27 git

ARG STEP_INTUNE_COMMIT=9c7ecf6531409fe0e04e031673b2a30d93b6fd49
WORKDIR /src
RUN git init -q . \
    && git remote add origin https://github.com/KerckhoffsLabs/step-intune.git \
    && git fetch -q --depth 1 origin "${STEP_INTUNE_COMMIT}" \
    && git checkout -q FETCH_HEAD
RUN go mod download
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /step-intune ./cmd/step-intune

FROM cgr.dev/chainguard/static:latest@sha256:218b3cb8fca3cd3a092905bf31228eaa4f1f9e5c3034ebfb3939e2661b2fec44
COPY --from=build /step-intune /usr/local/bin/step-intune
USER nonroot:nonroot
# step-intune run --config <file> (the bridge) or step-intune revoke --config <file>: the chart
# passes the subcommand and config path as args.
ENTRYPOINT ["/usr/local/bin/step-intune"]
