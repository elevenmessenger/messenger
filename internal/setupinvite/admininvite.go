package setupinvite

import (
	"encoding/base64"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"lchat/internal/cli"
	"lchat/internal/dnsname"
)

// 🤖 `lchat admin-invite` gives a space that has no admin its first one, without
// the space's admin token or the link's secret ever being in the same place.
//
//   - `new` runs on the operator's own computer. It makes the secret and prints
//     it with the two things derived from it, which aren't secret: the invite's
//     id, and a hash.
//   - `add` runs as the space (`carlos run`), where the admin token already is.
//     It's told only the id and the hash, so nothing in its arguments, its
//     output or the platform's logs opens anything.
//
// Someone who is already in the space opens the link and is made an admin on
// the account they have (adoptAdminInvite). The verb around it is
// deploy/ops-spaceadmin.sh.

// adminInviteLife is short because the person asking for the link is the one
// about to open it.
const adminInviteLife = 24 * time.Hour

var errHasAdmin = errors.New("this space already has an admin, who can make someone else one in Admin, under People. Nothing was changed")

// RunCmd is `lchat admin-invite new|add`.
func RunCmd(args []string) {
	verb := ""
	if len(args) > 0 {
		verb, args = args[0], args[1:]
	}
	switch verb {
	case "new":
		t, id, claimHash, err := newSecret()
		if err != nil {
			cli.Die("admin-invite: %v", err)
		}
		fmt.Println(t, id, claimHash)
	case "add":
		fs := flag.NewFlagSet("admin-invite add", flag.ExitOnError)
		id := fs.String("id", "", "the invite's id, from `admin-invite new`")
		claimHash := fs.String("claim-hash", "", "the hash, from `admin-invite new`")
		_ = fs.Parse(args)
		// CARLOS_HOST is the space this is running as, so there's no address to
		// get wrong; the token is in the space's own settings.
		host, token := os.Getenv("CARLOS_HOST"), strings.TrimSpace(os.Getenv("LCHAT_ADMIN_TOKEN"))
		if !dnsname.Valid(host) || token == "" {
			cli.Die("admin-invite add: this runs as a space, through `./deploy/ops spaceadmin link <host> --apply`")
		}
		client := &http.Client{Timeout: 30 * time.Second}
		if err := addAdminInvite(client, "https://"+host, token, *id, *claimHash); err != nil {
			cli.Die("admin-invite add: %v", err)
		}
		fmt.Println("registered")
	default:
		cli.Die("usage: lchat admin-invite new | add -id <id> -claim-hash <hash>")
	}
}

// addAdminInvite registers the invite, unless someone is an admin already: they
// can do this from Admin, where the others can see who did it.
func addAdminInvite(client *http.Client, base, token, id, claimHash string) error {
	// Each is 32 bytes, spelled one way. Checked here so that a slip (the secret
	// itself, say) is refused before it is sent anywhere.
	if b, err := base64.RawURLEncoding.DecodeString(id); err != nil || len(b) != 32 {
		return errors.New("that isn't an invite's id")
	}
	if b, err := hex.DecodeString(claimHash); err != nil || len(b) != 32 {
		return errors.New("that isn't an invite's hash")
	}
	var list struct {
		Users []struct {
			Role string `json:"role"`
		} `json:"users"`
	}
	if err := call(client, "GET", base+"/api/admin/users", token, nil, &list); err != nil {
		return fmt.Errorf("reading who is an admin: %w", err)
	}
	if len(list.Users) == 0 {
		return errors.New("nobody is in this space yet, so it needs its setup link instead")
	}
	for _, u := range list.Users {
		if u.Role == "admin" {
			return errHasAdmin
		}
	}
	return register(client, base, token, id, claimHash, adminInviteLife)
}
