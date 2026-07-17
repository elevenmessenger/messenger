// 🤖 Standalone module so the client library stays out of the server's build
// (the repo root module is `jelly`). Go 1.24's stdlib crypto/hkdf means zero
// dependencies.
module jellyclient

go 1.24
