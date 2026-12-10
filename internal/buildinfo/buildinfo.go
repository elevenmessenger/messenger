// Package buildinfo holds the build id stamped into the lchat binary.
package buildinfo

// 🤖 Version is the binary's build id, compiled in via
// -ldflags "-X lchat/internal/buildinfo.Version=$(git rev-parse --short HEAD)"
// (see deploy/build-linux.sh). "dev" means an un-stamped local build.
// `lchat version` prints it; a running instance reports it at /api/version
// and a service at GET /healthz. A var, not a const, so tests can set it.
var Version = "dev"
