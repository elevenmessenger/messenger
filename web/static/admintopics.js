// 🤖 admintopics.js: what Admin's page is made of, and how its address names
// it. Pure, so it's tested (test/admintopics.test.mjs).

// In the order they're listed. Overview and the three under People are pages of
// their own (adminoverview.js, adminpeoplepage.js, adminlinkspage.js,
// adminreportspage.js); adminpanel.js says which topic each
// of its sections belongs to. Overview is what #admin itself shows: on a phone
// that's the list of topics, with what needs you above it.
export const TOPICS = [
  { id: "", title: "Overview" },
  { id: "people", title: "People" },
  { id: "invites", title: "Invites and links" },
  { id: "reports", title: "Reports" },
  { id: "profile", title: "Name and photo" },
  { id: "apps", title: "Apps and bots" },
  { id: "levels", title: "Access levels" },
  { id: "server", title: "Server" },
];

export const GONE = "You’re not an admin of this space any more.";
export const LOAD = "This page couldn’t be loaded. Check your connection and try again.";

// LOG, in place of a report's id, is the list of what admins have done.
export const LOG = "log";

// placeIn reads the address: null when it isn't Admin's, and otherwise a topic
// and, for #admin/people/<id> and the like, whose page, or which link or report. A topic we don't know, from a newer or older version, is Overview.
export function placeIn(hash) {
  const m = /^#admin(?:\/(?:(people|invites|reports)\/([\w-]+)|([^/]*)))?$/.exec(hash || "");
  if (!m) return null;
  if (m[1]) return { topic: m[1], id: m[2] };
  return { topic: TOPICS.some((t) => t.id === m[3]) ? m[3] : "", id: "" };
}
