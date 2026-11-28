package main

// buildVersion is stamped at build time (deploy/build-linux.sh,
// -X main.buildVersion=<sha>) and reported by GET /healthz, which is how
// `ops carloku deploy` proves the new build is the one answering.
var buildVersion = "dev"
