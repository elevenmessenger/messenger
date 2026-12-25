// 🤖 Command lchat is the whole Eleven server in one binary. With no
// subcommand (bare `lchat` plus flags) it runs one space's messenger
// (internal/messenger); a subcommand runs anything else the binary can be —
// the router and control daemon, the sidecars, the cloud provisioner, the
// deploy and update tools (internal/fleet and friends). `lchat help` lists
// them (subcommands.go).
package main

import (
	"fmt"
	"os"

	"lchat/internal/admin"
	"lchat/internal/agents"
	"lchat/internal/bot"
	"lchat/internal/buildinfo"
	"lchat/internal/cloud"
	"lchat/internal/fetch"
	"lchat/internal/fleet"
	"lchat/internal/hooks"
	"lchat/internal/links"
	"lchat/internal/messenger"
	"lchat/internal/release"
	"lchat/internal/setupinvite"
	"lchat/internal/tunnel"
)

func main() {
	// Subcommands: `lchat router` runs the multi-instance front door and the
	// add-instance/instances/admin-link commands manage it; anything else (bare
	// `lchat` plus all existing flags) runs a single instance, so existing
	// invocations are unchanged. See docs/instance-router.md.
	os.Args = withServiceMode(os.Args, os.Getenv("LCHAT_SERVICE"))
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "router":
			fleet.RunRouter(os.Args[2:])
			return
		case "bootstrap":
			fleet.RunBootstrap(os.Args[2:])
			return
		case "readopt":
			fleet.RunReadopt(os.Args[2:])
			return
		case "add-instance":
			fleet.RunAddInstance(os.Args[2:])
			return
		case "mesh-seed":
			fleet.RunMeshSeed(os.Args[2:])
			return
		case "deploy":
			fleet.RunDeploy(os.Args[2:])
			return
		case "add-service":
			fleet.RunAddService(os.Args[2:])
			return
		case "add-bot":
			fleet.RunAddBot(os.Args[2:])
			return
		case "bot":
			bot.RunCmd(os.Args[2:])
			return
		case "agents":
			agents.RunCmd(os.Args[2:])
			return
		// `sidecar` is `bot` under the platform-neutral name. A CARLOS box
		// spawns a host's sidecar as `<binary> sidecar run` unless the sidecar
		// record names its own argv (`carlos sidecars enable -args 'bot run'`,
		// platform #223); the synonym means the default works too, so neither
		// path can strand a space without its bots. `bot` stays the name in
		// our own docs, units and activator.
		case "sidecar":
			bot.RunCmd(os.Args[2:])
			return
		case "add-hooks":
			fleet.RunAddHooks(os.Args[2:])
			return
		case "hooks":
			hooks.RunCmd(os.Args[2:])
			return
		case "links":
			links.RunCmd(os.Args[2:])
			return
		case "admin":
			admin.RunCmd(os.Args[2:])
			return
		case "fetch":
			fetch.RunCmd(os.Args[2:])
			return
		case "remove":
			fleet.RunRemove(os.Args[2:])
			return
		case "instances":
			fleet.RunInstances(os.Args[2:])
			return
		case "env":
			fleet.RunEnv(os.Args[2:])
			return
		case "hosts":
			fleet.RunHosts(os.Args[2:])
			return
		case "service":
			fleet.RunService(os.Args[2:])
			return
		case "hibernate":
			fleet.RunHibernate(os.Args[2:])
			return
		case "canary":
			fleet.RunCanary(os.Args[2:])
			return
		case "reset":
			fleet.RunReset(os.Args[2:])
			return
		case "replication":
			fleet.RunReplication(os.Args[2:])
			return
		case "relocate":
			fleet.RunRelocate(os.Args[2:])
			return
		case "admin-link":
			fleet.RunAdminLink(os.Args[2:])
			return
		case "admin-invite":
			setupinvite.RunCmd(os.Args[2:])
			return
		case "setup-invite":
			fleet.RunSetupInvite(os.Args[2:])
			return
		case "version":
			// The build id compiled in via -ldflags "-X lchat/internal/buildinfo.Version=<id>".
			// `stage` reads it from a built binary; the running instance reports it
			// at /api/version so a deploy can confirm the swap actually took.
			fmt.Println(buildinfo.Version)
			return
		case "stage":
			fleet.RunStage(os.Args[2:])
			return
		case "install":
			fleet.RunInstall(os.Args[2:])
			return
		case "rollback":
			fleet.RunRollback(os.Args[2:])
			return
		case "init-versions":
			fleet.RunInitVersions(os.Args[2:])
			return
		case "release":
			release.RunCmd(os.Args[2:])
			return
		case "update":
			fleet.RunUpdate(os.Args[2:])
			return
		case "controld":
			fleet.RunControld(os.Args[2:])
			return
		case "cloud":
			cloud.RunCmd(os.Args[2:])
			return
		case "try":
			tunnel.RunTry(os.Args[2:])
			return
		case "relay":
			tunnel.RunRelay(os.Args[2:])
			return
		case "tunnel":
			tunnel.RunCmd(os.Args[2:])
			return
		}
		// No case matched. A flag falls through to the single-instance form
		// below (unchanged); a word does not — it is a typo, and starting a
		// server for it is how a stray `lchat help` ran for days on a live
		// box. See subcommands.go.
		checkSubcommand(os.Args[1])
	}

	messenger.Run(os.Args[1:])
}
