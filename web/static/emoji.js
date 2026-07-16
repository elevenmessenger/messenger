// Emoji shortcode interpolation: ":tada:" → "🎉". A curated set of the common
// ones (not the full ~1800 — smaller and less obscure for a family/kids' chat).
// Pure + framework-free so it's unit-testable in Node. Replacement happens on
// send, so the encrypted message stores the real emoji and renders natively
// everywhere (bubbles, previews, notifications). Only known names convert, so
// URLs and times like 10:30 are left alone. Easily extended — just add entries.
export const EMOJI = {
  // smileys & emotion
  grinning: "😀", smiley: "😃", smile: "😄", grin: "😁", laughing: "😆", satisfied: "😆",
  sweat_smile: "😅", rofl: "🤣", joy: "😂", slightly_smiling_face: "🙂", upside_down_face: "🙃",
  wink: "😉", blush: "😊", innocent: "😇", heart_eyes: "😍", star_struck: "🤩", kissing_heart: "😘",
  yum: "😋", stuck_out_tongue: "😛", stuck_out_tongue_winking_eye: "😜", zany_face: "🤪",
  money_mouth_face: "🤑", hugs: "🤗", thinking: "🤔", shushing_face: "🤫", zipper_mouth_face: "🤐",
  neutral_face: "😐", expressionless: "😑", no_mouth: "😶", smirk: "😏", unamused: "😒",
  roll_eyes: "🙄", grimacing: "😬", lying_face: "🤥", relieved: "😌", pensive: "😔", sleepy: "😪",
  sleeping: "😴", mask: "😷", face_with_thermometer: "🤒", nauseated_face: "🤢", vomiting: "🤮",
  sneezing_face: "🤧", hot_face: "🥵", cold_face: "🥶", woozy_face: "🥴", dizzy_face: "😵",
  exploding_head: "🤯", cowboy_hat_face: "🤠", partying_face: "🥳", sunglasses: "😎", nerd_face: "🤓",
  confused: "😕", worried: "😟", frowning_face: "🙁", open_mouth: "😮", hushed: "😯", astonished: "😲",
  flushed: "😳", pleading_face: "🥺", cry: "😢", sob: "😭", scream: "😱", confounded: "😖",
  persevere: "😣", disappointed: "😞", sweat: "😓", weary: "😩", tired_face: "😫", yawning_face: "🥱",
  triumph: "😤", rage: "😡", angry: "😠", cursing_face: "🤬", smiling_imp: "😈", imp: "👿",
  skull: "💀", poop: "💩", hankey: "💩", clown_face: "🤡", ghost: "👻", alien: "👽", robot: "🤖",
  // hearts & symbols
  heart: "❤️", orange_heart: "🧡", yellow_heart: "💛", green_heart: "💚", blue_heart: "💙",
  purple_heart: "💜", black_heart: "🖤", broken_heart: "💔", two_hearts: "💕", sparkling_heart: "💖",
  heartbeat: "💓", heartpulse: "💗", cupid: "💘", gift_heart: "💝", "100": "💯", anger: "💢",
  boom: "💥", collision: "💥", sweat_drops: "💦", dash: "💨", zzz: "💤", fire: "🔥", star: "⭐",
  star2: "🌟", sparkles: "✨", dizzy: "💫", tada: "🎉", confetti_ball: "🎊", balloon: "🎈",
  gift: "🎁", white_check_mark: "✅", heavy_check_mark: "✔️", x: "❌", warning: "⚠️", question: "❓",
  exclamation: "❗", bell: "🔔", crown: "👑", gem: "💎", lock: "🔒", key: "🔑", bulb: "💡",
  // hands & people
  "+1": "👍", thumbsup: "👍", "-1": "👎", thumbsdown: "👎", ok_hand: "👌", punch: "👊", fist: "✊",
  wave: "👋", raised_hands: "🙌", clap: "👏", pray: "🙏", muscle: "💪", point_up: "☝️",
  point_down: "👇", point_left: "👈", point_right: "👉", v: "✌️", crossed_fingers: "🤞",
  handshake: "🤝", writing_hand: "✍️", eyes: "👀", brain: "🧠", baby: "👶",
  shrug: "🤷", facepalm: "🤦", strong: "💪", lol: "😂",
  // animals & nature
  dog: "🐶", cat: "🐱", mouse: "🐭", fox: "🦊", bear: "🐻", panda_face: "🐼", koala: "🐨",
  tiger: "🐯", lion: "🦁", cow: "🐮", pig: "🐷", frog: "🐸", monkey_face: "🐵", chicken: "🐔",
  penguin: "🐧", bird: "🐦", unicorn: "🦄", bee: "🐝", bug: "🐛", butterfly: "🦋", snail: "🐌",
  turtle: "🐢", fish: "🐟", dolphin: "🐬", whale: "🐳", paw_prints: "🐾", sun: "☀️", cloud: "☁️",
  rainbow: "🌈", snowflake: "❄️", snowman: "⛄", zap: "⚡", umbrella: "☔", droplet: "💧",
  ocean: "🌊", christmas_tree: "🎄", earth_africa: "🌍", moon: "🌙",
  // food & drink
  pizza: "🍕", hamburger: "🍔", fries: "🍟", hotdog: "🌭", taco: "🌮", popcorn: "🍿",
  doughnut: "🍩", cookie: "🍪", cake: "🍰", birthday: "🎂", icecream: "🍦", candy: "🍬",
  lollipop: "🍭", chocolate_bar: "🍫", apple: "🍎", banana: "🍌", strawberry: "🍓",
  watermelon: "🍉", grapes: "🍇", avocado: "🥑", coffee: "☕", tea: "🍵", beer: "🍺",
  wine_glass: "🍷", cocktail: "🍸", champagne: "🍾",
  // activity, objects & travel
  soccer: "⚽", basketball: "🏀", football: "🏈", baseball: "⚾", tennis: "🎾", trophy: "🏆",
  medal: "🏅", dart: "🎯", game_die: "🎲", video_game: "🎮", musical_note: "🎵", notes: "🎶",
  guitar: "🎸", microphone: "🎤", headphones: "🎧", art: "🎨", camera: "📷", iphone: "📱",
  computer: "💻", money_with_wings: "💸", moneybag: "💰", dollar: "💵", mag: "🔍", link: "🔗",
  pushpin: "📌", calendar: "📅", memo: "📝", pencil: "📝", book: "📖", books: "📚", email: "✉️",
  package: "📦", rocket: "🚀", airplane: "✈️", car: "🚗", bike: "🚲", house: "🏠", school: "🏫",
  // flags & misc
  checkered_flag: "🏁", tada_alias: "🎉", jack_o_lantern: "🎃", santa: "🎅",
};

// emojiMatches ranks shortcodes for a typed ":query" (prefix hits first, then
// substring), returning up to `limit` { code, emoji } for the composer typeahead.
// De-dupes aliases that resolve to the same emoji (e.g. joy/laughing) — keeping
// the first (shortest-name) match — so the menu isn't full of duplicate glyphs.
export function emojiMatches(query, limit = 8) {
  const q = String(query || "").toLowerCase();
  if (!q) return [];
  const names = Object.keys(EMOJI).filter((n) => n.includes(q));
  names.sort((a, b) => {
    const ap = a.startsWith(q) ? 0 : 1;
    const bp = b.startsWith(q) ? 0 : 1;
    return ap - bp || a.length - b.length || a.localeCompare(b);
  });
  const out = [];
  const seen = new Set();
  for (const code of names) {
    if (seen.has(EMOJI[code])) continue;
    seen.add(EMOJI[code]);
    out.push({ code, emoji: EMOJI[code] });
    if (out.length >= limit) break;
  }
  return out;
}

const SHORTCODE_RE = /:([a-z0-9_+-]+):/gi;

// emojify replaces known :shortcodes: with their emoji, leaving unknown ones
// (and anything that isn't a :name: token) untouched.
export function emojify(text) {
  if (text == null) return "";
  return String(text).replace(SHORTCODE_RE, (m, name) => EMOJI[name.toLowerCase()] || m);
}
