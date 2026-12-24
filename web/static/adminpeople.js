// 🤖 What the console says about people, kept free of the DOM so it can be
// tested. The server never sees a person's name, so members are a count here;
// only bots and invites nobody has used yet get a row of their own. Acting on a
// particular member (removing them, say) happens in the app, where names show.
//
// `joined` decides which is which, never `devices`: someone who signed out
// everywhere has no devices and is still a member (internal/messenger/people.go).

export const ALREADY_JOINED = "They’ve already joined, so there’s no invite to resend or cancel.";

export function peopleSummary(users) {
  const members = users.filter((u) => !u.is_agent && u.joined);
  const away = members.filter((u) => !u.devices).length;
  const n = members.length;
  let text = `${n.toLocaleString()} ${n === 1 ? "member" : "members"}`;
  if (away) text += `, ${away.toLocaleString()} not signed in on any device`;
  return {
    text,
    anyJoined: users.some((u) => u.joined),
    rows: users.filter((u) => u.is_agent || !u.joined),
  };
}
