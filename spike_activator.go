// 🤖 SPIKE (issue #550 Part 4 v2): reference internal/activator from main so
// the linker includes embedded litestream and the binary-size delta is
// measurable. Delete this file (and the toolchain/dep bump) with the spike.
package main

import "lchat/internal/activator"

var _ = activator.ReplicateWithLease
