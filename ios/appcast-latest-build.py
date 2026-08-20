#!/usr/bin/env python3
# Print the highest CFBundleVersion (Sparkle's sparkle:version) in an appcast —
# i.e. the build number the Mac track is currently on. Used by release-mac.sh
# to refuse a build number that Sparkle would rank as older than what's live.
#
# Usage: appcast-latest-build.py <appcast.xml>   # prints 0 for an empty feed
import sys, xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
builds = []
for item in ET.parse(sys.argv[1]).getroot().iter("item"):
    # Sparkle accepts sparkle:version as either a child element or an attribute
    # on the enclosure. generate_appcast writes the element form (verified
    # against the live feed), but hand-written appcasts out there use the
    # attribute, so read both rather than trusting one shape.
    el = item.find(f"{{{SPARKLE}}}version")
    enclosure = item.find("enclosure")
    raw = el.text if el is not None else (
        enclosure.get(f"{{{SPARKLE}}}version") if enclosure is not None else None)
    if raw and raw.strip().isdigit():
        builds.append(int(raw))

print(max(builds) if builds else 0)
