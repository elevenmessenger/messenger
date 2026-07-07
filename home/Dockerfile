# The home server: single static Go binary, built from the repo root so the
# shared go.mod resolves. deploy/miren/home.sh copies this file to the build context
# root as "Dockerfile.home".

# ---- build ----
FROM golang:1.23-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# Pure-Go SQLite (modernc) means we can build a fully static binary with no cgo.
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /home-server ./home

# ---- run ----
# distroless/static: ~2MB, no shell, runs as root so it can write to the
# mounted data volume. The frontend and SQLite engine are embedded.
FROM gcr.io/distroless/static-debian12
COPY --from=build /home-server /home-server
# Runtime config comes from env: LCHAT_HOME_DB, LCHAT_HOME_ORIGIN, ADDR.
EXPOSE 1748
ENTRYPOINT ["/home-server"]
