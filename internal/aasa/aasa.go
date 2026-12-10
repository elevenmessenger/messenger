// Package aasa names the Apple apps this deployment's web origins associate
// with in their apple-app-site-association files (team + bundle ids). They
// are public by definition: they ship in every AASA file and in the apps
// themselves. The messenger and the links redirector each serve an AASA
// document built from them.
package aasa

const (
	// IOSAppID is the iPhone app.
	IOSAppID = "J5NDF5PCD8.com.elevenmessenger.messenger"
	// MacAppID is the Mac app: the server half of Mac universal links
	// (docs/native-onboarding.md E.1/E.2, issue #1376), inert until the Mac
	// app ships its applinks entitlement, at which point /join links open the
	// app directly instead of riding the custom-scheme handoff.
	MacAppID = "J5NDF5PCD8.com.elevenmessenger.messenger.mac"
)
