# The push relay: single static Go binary, built from the repo root so the
# shared go.mod resolves. deploy/miren/push.sh copies this file to the build context
# root as "Dockerfile.push".

# ---- build ----
FROM golang:1.23-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# Pure-Go SQLite (modernc) means we can build a fully static binary with no cgo.
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /push-relay ./push

# ---- run ----
# distroless/static: ~2MB, no shell. The SQLite engine is embedded; the only
# state is the minted-token table on the mounted volume.
FROM gcr.io/distroless/static-debian12
COPY --from=build /push-relay /push-relay
# Runtime config comes from env: LCHAT_PUSH_DB, LCHAT_ADMIN_TOKEN, LCHAT_APNS_*, ADDR.
EXPOSE 1749
ENTRYPOINT ["/push-relay"]
