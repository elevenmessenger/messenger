package messenger

import (
	"encoding/json"
	"unicode/utf8"
)

// 🤖 The admin console's model picker follows the space's model provider
// (docs/ai-providers.md). The provider is sidecar config the server never
// holds, so the sidecar reports its catalog when it declares itself "ai"
// (declareBotKind) and the console reads it back from /api/admin/settings.
// It is operator config, like the provider's name: no content and no key.
// One sidecar serves a space, so one catalog per space; the latest wins.

type aiModelChoice struct {
	ID    string `json:"id"`
	Label string `json:"label"`
}

type aiModelCatalog struct {
	Provider string          `json:"provider"`
	Default  string          `json:"default"`
	Models   []aiModelChoice `json:"models"`
}

// valid bounds what a bot's token can write: a short list of short strings,
// with the default among them.
func (c aiModelCatalog) valid() bool {
	short := func(s string, max int) bool { return utf8.ValidString(s) && len(s) <= max }
	if !short(c.Provider, 80) || c.Default == "" || !short(c.Default, 120) ||
		len(c.Models) == 0 || len(c.Models) > 20 {
		return false
	}
	hasDefault := false
	for _, m := range c.Models {
		if m.ID == "" || !short(m.ID, 120) || !short(m.Label, 80) {
			return false
		}
		hasDefault = hasDefault || m.ID == c.Default
	}
	return hasDefault
}

func (db *DB) setAIModels(c aiModelCatalog) error {
	raw, err := json.Marshal(c)
	if err != nil {
		return err
	}
	return db.setConfig("ai_models", string(raw))
}

// aiModels is the last catalog a sidecar reported, or nil before one has (an
// older sidecar, or none yet): the console then offers only the default.
func (db *DB) aiModels() *aiModelCatalog {
	v, ok, _ := db.getConfig("ai_models")
	if !ok {
		return nil
	}
	var c aiModelCatalog
	if json.Unmarshal([]byte(v), &c) != nil || !c.valid() {
		return nil
	}
	return &c
}
