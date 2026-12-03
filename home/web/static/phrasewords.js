// 🤖 Phrase sign-in — word generator and the strength counter that decides
// whether a phrase may be saved. DOM-free, so it runs under Node
// (home/test/phrasewords.test.mjs) exactly as in the browser.
//
// There is NO password-strength estimator here, on purpose. Strength is counted:
// every random word is one uniform draw from the 7,776-word EFF list (12.925
// bits); a word the user types earns zero. Keeping K random words out of D ever
// drawn leaks the choice of which to keep, so we subtract log2(C(D, K)):
//
//     bits = WORD_BITS * K - log2(C(D, K))
//
// D counts every random word ever drawn: the initial draw, every reroll, every
// added box. Six kept of seven drawn comes to 74.74 bits, which is the floor.
//
// A slot is one box. A slot's text may itself contain "-" (the EFF list has
// drop-down, felt-tip, t-shirt, yo-yo); normalisePhrase keeps internal dashes,
// so the canonical phrase is the same however it was produced, and the minimum
// length applies to the letters and digits in the slot's whole normalised text,
// never to dash-separated pieces inside it.

import { normalisePhrase } from "./phrase.js";

export const PHRASE_FLOOR_BITS = 74.7;
export const LIST_SIZE = 7776;
export const WORD_BITS = Math.log2(LIST_SIZE);
export const MIN_WORD_LEN = 3;
export const DEFAULT_WORDS = 7;

// Largest multiple of the list size that fits in 2^32; draws at or above it are
// discarded so every word is equally likely (no modulo bias).
const LIMIT = Math.floor(2 ** 32 / LIST_SIZE) * LIST_SIZE;

// 🤖 The EFF list is ~100 KB and only the make card draws from it, so it
// loads on demand: loadWordList() before newPhrase/rerollSlot/addRandomSlot.
// randomWord refuses to run without it rather than draw from anything else,
// and a list of the wrong size is refused outright (LIMIT and WORD_BITS
// assume exactly 7,776 words).
let WORDS = null;
export async function loadWordList() {
  if (!WORDS) {
    const list = (await import("./vendor/eff-large-wordlist.mjs")).default;
    if (!Array.isArray(list) || list.length !== LIST_SIZE) throw new Error("phrase word list: unexpected size");
    WORDS = list;
  }
  return WORDS;
}

function cryptoUint32() {
  return crypto.getRandomValues(new Uint32Array(1))[0];
}

// rand returns a uint32; injectable for tests.
export function randomWord(rand = cryptoUint32) {
  if (!WORDS) throw new Error("phrase word list not loaded (loadWordList)");
  for (;;) {
    const v = rand();
    if (v < LIMIT) return WORDS[v % WORDS.length];
  }
}

const rndSlot = (rand) => ({ text: randomWord(rand), random: true });
const withSlots = (state, slots, drawn = state.drawn) => ({ slots, drawn });

export function newPhrase(rand) {
  const slots = [];
  for (let i = 0; i < DEFAULT_WORDS; i++) slots.push(rndSlot(rand));
  return { slots, drawn: DEFAULT_WORDS };
}

export function rerollSlot(state, i, rand) {
  const slots = state.slots.slice();
  slots[i] = rndSlot(rand);
  return withSlots(state, slots, state.drawn + 1);
}

export function typeSlot(state, i, text) {
  const slots = state.slots.slice();
  slots[i] = { text: String(text), random: false };
  return withSlots(state, slots);
}

export function insertTyped(state, i, text) {
  const slots = state.slots.slice();
  slots.splice(i, 0, { text: String(text), random: false });
  return withSlots(state, slots);
}

export function addRandomSlot(state, rand) {
  return withSlots(state, [...state.slots, rndSlot(rand)], state.drawn + 1);
}

// Removing a box never refunds a draw: D stays.
export function removeSlot(state, i) {
  const slots = state.slots.slice();
  slots.splice(i, 1);
  return withSlots(state, slots);
}

export function assemble(state) {
  return state.slots.map((s) => s.text).join("-");
}

// log2(C(d, k)) as a sum of ratios; no factorials, so no overflow.
function log2Choose(d, k) {
  let sum = 0;
  for (let i = 1; i <= k; i++) sum += Math.log2((d - k + i) / i);
  return sum;
}

// "Three letters" means three Unicode letters or digits; dashes and punctuation
// do not count, so "!!!" and "a-b" are too short while "t-shirt" is fine.
function countLettersDigits(text) {
  return (text.match(/[\p{L}\p{N}]/gu) || []).length;
}

export function strength(state) {
  const k = state.slots.filter((s) => s.random).length;
  const d = Math.max(state.drawn, k);
  const bits = k === 0 ? 0 : WORD_BITS * k - log2Choose(d, k);
  const problems = [];
  if (bits < PHRASE_FLOOR_BITS) problems.push("too-weak");
  let empty = false;
  let short = false;
  for (const s of state.slots) {
    const norm = normalisePhrase(s.text);
    if (norm === "") empty = true;
    else if (countLettersDigits(norm) < MIN_WORD_LEN) short = true;
  }
  if (empty) problems.push("empty-slot");
  if (short) problems.push("short-word");
  return { bits, ok: problems.length === 0, randomKept: k, problems };
}
