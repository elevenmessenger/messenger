// 🤖 Package fleet runs the boxes the messenger lives on: everything an
// operator does with the `lchat` binary that isn't being a space.
//
// That covers standing a box up (bootstrap, the systemd units, the status
// collectors), the front door (the router, its registry and certificates),
// putting spaces on a box and taking them off (add-instance, readopt,
// remove, reset, canaries), the sidecars beside a space (add-bot,
// add-hooks), shipping code (stage, install, deploy, rollback and the
// hourly auto-updater), the control daemon the cloud provisioner drives,
// hibernation (the activator), and moving spaces between boxes (the mesh,
// replication, relocate).
//
// It reads a space's database only from outside — head counts, setup
// state and update preferences, straight from the file — and never imports
// the messenger. Each `lchat <verb>` is a Run function here that main
// dispatches to.
package fleet
