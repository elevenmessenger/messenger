package bot

// The design studio: Eleven doesn't just DESCRIBE the bot it's proposing — it
// runs the draft's task once (a dry run: same fetches, same model loop,
// nothing posted) and puts the resulting output on the drafting table, a
// builder.draft event the client's builder panel renders beside the
// conversation. Iterating on the design re-runs the demo, so what the member
// approves is something they have already SEEN work — and a draft whose
// sources are dead says so before a bot is ever minted.

import (
	"time"
)

// dryRunMaxToolCalls caps a preview run tighter than a real one — a demo
// should be quick and cheap.
const dryRunMaxToolCalls = 4

// previewDrafts intercepts a reply carrying create_bot consent chips (the
// builder proposing a bot): dry-run each draft and post the result as a
// silent builder.draft event BEFORE the reply, so the panel is on screen when
// the chip lands. The dry run is a GATE: a bot whose test run failed can't be
// offered for creation — the chip is stripped, the reply asks to fix the
// design, and the panel carries the failure detail.
func (r *Runtime) previewDrafts(threadID string, key []byte, rep *Reply) {
	kept := rep.Actions[:0]
	for _, a := range rep.Actions {
		if a["type"] != "create_bot" {
			kept = append(kept, a)
			continue
		}
		spec, err := ParseSpec(a["spec"])
		if err != nil {
			continue // the chip validator already vets drafts; belt and braces
		}
		name, _ := a["bot"].(string)
		glyph, _ := a["glyph"].(string)
		draft := map[string]any{
			"type": "builder.draft", "bot": name, "glyph": glyph,
			"spec": spec, "summary": spec.Summary(), "ts": time.Now().UnixMilli(),
		}
		sampleText, sampleCard, runErr := r.dryRunSpec(spec)
		switch {
		case runErr != nil:
			// No working demo, no Create button. The panel gets the real
			// error; the chat line stays human — a raw API dump in Eleven's
			// voice is exactly the config-file feel the description removed.
			draft["sample_error"] = runErr.Error()
			rep.Text += "\n\nI gave the design a test run and it failed (details in the panel beside this chat), " +
				"so I'm holding the Create button — tell me what to change, or say \"try again\"."
		default:
			if sampleText != "" {
				sample := map[string]any{"text": sampleText}
				if sampleCard != nil {
					sample["card"] = sampleCard
				}
				draft["sample"] = sample
			}
			kept = append(kept, a) // the demo ran — the consent chip stands
		}
		if err := r.sendPayloadSilent(threadID, key, draft); err != nil {
			r.logf("builder: draft event: %v", err)
		}
	}
	rep.Actions = kept
}

// dryRunSpec runs a draft's standing task once, capturing the output. Specs
// with no task (conversational bots) have nothing to demo.
func (r *Runtime) dryRunSpec(spec *BotSpec) (string, map[string]any, error) {
	recipe, err := spec.Recipe()
	if err != nil {
		return "", nil, err
	}
	for i := range recipe.Rules {
		t := recipe.Rules[i].Task
		if t == nil {
			continue
		}
		capped := *t
		if capped.MaxToolCalls == 0 || capped.MaxToolCalls > dryRunMaxToolCalls {
			capped.MaxToolCalls = dryRunMaxToolCalls
		}
		r.dryRun = true
		defer func() { r.dryRun = false }()
		return r.execTask(&capped)
	}
	return "", nil, nil
}

// clearDraft collapses the drafting panel once the design is settled (posted
// by the factory after a successful creation).
func (r *Runtime) clearDraft(threadID string, key []byte) {
	_ = r.sendPayloadSilent(threadID, key, map[string]any{"type": "builder.done", "ts": time.Now().UnixMilli()})
}
