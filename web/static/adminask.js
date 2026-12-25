// 🤖 adminask.js: a question asked on one of Admin's pages, where the buttons
// were and never in a box over the page.
import { h } from "/static/dom.js";

// acts holds the buttons, done is the line that says how it went, and paint
// draws the page again. While asking() is true a page mustn't be redrawn.
export function asker({ acts, done, paint }) {
  let on = null; // the question that's up

  // ask puts it there. Escape and "Cancel" put the buttons back, and so does a
  // failure, with a line saying so: run hands back that line, or nothing once
  // the page has moved on. key is the button that asked, for the focus.
  //
  // field is something to fill in first. A failure leaves that one up, with the
  // line inside it, so nothing written is lost.
  const ask = (key, { title, body, yes, no = "Cancel", danger, field }, run) => {
    const mine = on = {};
    done.textContent = "";
    const first = title ? h("h2", { tabindex: "-1", id: "adminask" }, title) : h("p", { tabindex: "-1", id: "adminask" }, body);
    const problem = field && h("p", { class: "adminask-problem", role: "status" });
    const back = (say) => {
      on = null;
      if (say) done.textContent = say;
      paint();
      (say ? done : acts.querySelector(`[data-key="${key}"]`) || done).focus();
    };
    const go = h("button", { type: "button", class: danger ? "danger" : null }, yes), keep = h("button", { type: "button", class: "secondary", onclick: () => back() }, no);
    const wait = (yes) => { for (const x of [go, keep, field]) if (x) x.disabled = yes; };
    go.onclick = async () => {
      wait(true);
      if (problem) problem.textContent = "";
      const say = await run();
      if (on !== mine) return; // answered, or gone to another page meanwhile
      if (!say) { on = null; return; }
      if (!field) return back(say);
      wait(false);
      problem.textContent = say;
      go.focus();
    };
    acts.replaceChildren(h("div", { class: "adminrows adminask", role: "group", "aria-labelledby": "adminask", onkeydown: (e) => {
      if (e.key !== "Escape" || go.disabled || e.isComposing) return;
      e.stopPropagation();
      back();
    } }, first, title && body && h("p", null, body), field, problem, h("div", null, go, keep)));
    (field || first).focus();
  };
  return { ask, asking: () => !!on, drop: () => { on = null; } };
}
