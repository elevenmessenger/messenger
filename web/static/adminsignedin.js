// 🤖 adminsignedin.js: /admin opened without the admin link's token. An admin
// who is signed in here goes to Admin in the app. Anyone else is told, as
// before, that this page needs the link.
export async function goToAdmin(otherwise) {
  try {
    const { token } = JSON.parse(localStorage.getItem("lchat_session")) || {};
    const me = token && (await (await fetch(`/api/me?token=${encodeURIComponent(token)}`, { cache: "no-store" })).json());
    if (me && me.role === "admin") return location.replace("/#admin");
  } catch {} // not signed in, or no answer
  otherwise();
}
