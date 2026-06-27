# ---- build ----
FROM golang:1.23-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# Pure-Go SQLite (modernc) means we can build a fully static binary with no cgo.
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /lchat .

# ---- run ----
# distroless/static: ~2MB, no shell, runs as root so it can write to the
# mounted data volume. The frontend and SQLite engine are embedded in /lchat.
FROM gcr.io/distroless/static-debian12
COPY --from=build /lchat /lchat
# Runtime config comes from env (see .miren/app.toml): LCHAT_DB, ADDR, ADMIN_TOKEN.
EXPOSE 1747
ENTRYPOINT ["/lchat"]
