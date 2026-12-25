// 🤖 admintopics.js: what Admin's page is made of, and how its address names
// it. Pure, so it's tested (test/admintopics.test.mjs).

// In the order they're listed. adminpanel.js says which topic each of its
// sections belongs to.
export const TOPICS = [
  { id: "invites", title: "Invites and links" },
  { id: "reports", title: "Reports" },
  { id: "profile", title: "Name and photo" },
  { id: "apps", title: "Apps and bots" },
  { id: "levels", title: "Access levels" },
  { id: "server", title: "Server" },
];

export const GONE = "You’re not an admin of this space any more.";

// topicIn reads the address: null when it isn't Admin's, "" for the list, and
// a topic's id otherwise. One we don't know, from a newer or older version,
// opens the list.
export function topicIn(hash) {
  const m = /^#admin(?:\/([^/]*))?$/.exec(hash || "");
  if (!m) return null;
  return TOPICS.some((t) => t.id === m[1]) ? m[1] : "";
}
