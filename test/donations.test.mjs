import test from "node:test";
import assert from "node:assert/strict";
import { donationMinor, donationPresentation } from "../web/static/donations-ui.js";
import { app } from "../web/static/apps/donations.js";

test("amounts use exact minor units and reject ambiguous input", () => {
  for (const [value, amount] of [["1",100],["1.01",101],["11.10",1110],["999999.99",99999999]]) assert.equal(donationMinor(value),amount);
  for (const value of ["1e3","0.001","-1","1,10","NaN","Infinity","1000000",""]) assert.equal(donationMinor(value),null,value);
});
test("the first script remains the transcript when admin settings change", () => {
  const first = app.events["donations.intro"](app.initialState(), { name:"Tip jar",script:"Welcome!\n\nSupport our work." });
  assert.equal(first.intro.name,"Tip jar");
  assert.equal(app.events["donations.intro"](first,{name:"Contribute",script:"New script"}),first);
  assert.equal(app.events["donations.intro"](first,{script:null}),first);
  const empty=app.initialState();
  assert.equal(app.events["donations.intro"](empty,{script:""}),empty);
});
test("presentation defaults and bounds protect the scripted surface", () => {
  assert.equal(donationPresentation(null).name,"Donate");
  assert.equal(donationPresentation({name:"x".repeat(100),script:"y".repeat(7000)}).script.length,6000);
});

test("payment UI preserves retry identity and hands off only to a separate payment origin", async () => {
  const { renderDonationAmount } = await import("../web/static/donations-ui.js");
  // Like the real DOM: appended strings and textContent become text nodes,
  // and textContent reads back the concatenated text of the subtree.
  const text = c => typeof c === "string" ? { tag: "#text", children: [], textContent: c } : c;
  function element(tag) {
    return { nodeType: 1, tag, children: [], value: "", append(...children) { this.children.push(...children.map(text)); }, setAttribute() {}, focus() {},
      set textContent(value) { this.children = value === "" ? [] : [text(String(value))]; }, get textContent() { return this.children.map(c => c.textContent).join(""); } };
  }
  const oldDocument = globalThis.document, oldLocation = globalThis.location;
  globalThis.document = { createElement: element }; globalThis.location = { origin: "https://chat.example" };
  try {
    const root = element("div"), calls = []; let fail = true;
    renderDonationAmount(root, { currency:"eur",minimum_minor:100,default_minor:1100,name:"Tip jar" }, {
      donationIntent: async (amount,id) => {
        calls.push({amount,id}); if (fail) throw new Error("Network failed");
        return { client_secret:"pi_test_secret_test",publishable_key:"pk_test",account:"acct_team",payment_url:"https://payments.example/donations/pay" };
      },
    });
    const form = root.children[0], all = e => [e,...e.children.flatMap(all)];
    await form.onsubmit({preventDefault(){}});
    assert.ok(all(root).some(e=>e.textContent==="Network failed"));
    fail=false; await form.onsubmit({preventDefault(){}});
    assert.equal(calls[0].id,calls[1].id); assert.equal(calls[1].amount,1100);
    const link=all(root).find(e=>e.tag==="a");
    assert.equal(new URL(link.href).origin,"https://payments.example");
    assert.equal(new URL(link.href).search,"");
    assert.ok(!link.href.includes("token=")); assert.equal(link.rel,"noopener noreferrer");
  } finally { globalThis.document=oldDocument; globalThis.location=oldLocation; }
});

test("a brand-new app thread plays its introduction before any state exists", async () => {
  const { setSetupBridge, setupBridge } = await import("../web/static/apps.js");
  const oldBridge=setupBridge(), oldDocument=globalThis.document;
  const text = c => typeof c === "string" ? { tag: "#text", children: [], textContent: c } : c; // DOM-like text nodes
  function element(tag) {
    return { nodeType:1,tag,children:[],append(...children){this.children.push(...children.map(text));},querySelector(){return null;},
      set textContent(value){this.children=value===""?[]:[text(String(value))];},get textContent(){return this.children.map(c=>c.textContent).join("");} };
  }
  globalThis.document={createElement:element};
  setSetupBridge({donations:async()=>({enabled:true,available:true,name:"Tip jar",script:"Hello"}),isAdmin:async()=>false});
  try {
    const el=element('div'),events=[];
    app.render(undefined,el,{emit:async event=>{events.push(event);return true;}});
    await new Promise(resolve=>setTimeout(resolve,450));
    assert.equal(events[0]?.type,'donations.intro');
    assert.ok(el.children[0].children.some(child=>child.textContent==='Hello'));
    assert.ok(el.children[0].children.some(child=>child.tag==='button'&&child.textContent==='Tip jar'));
  } finally {setSetupBridge(oldBridge);globalThis.document=oldDocument;}
});
