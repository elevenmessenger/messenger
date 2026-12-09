// 🤖 The admin model picker follows the provider's reported catalog.
import { test } from "node:test";
import assert from "node:assert";
import { modelOptions } from "../web/static/aimodels.js";

const tensorx = {
  provider: "TensorX",
  default: "z-ai/glm-5.3",
  models: [
    { id: "z-ai/glm-5.3", label: "GLM 5.3, balanced" },
    { id: "deepseek/deepseek-v4-flash-0731", label: "DeepSeek V4 Flash, fast and cheap" },
  ],
};

test("lists the provider's models after its default", () => {
  assert.deepStrictEqual(modelOptions(tensorx), [
    ["", "Default model (GLM 5.3, balanced)"],
    ["z-ai/glm-5.3", "GLM 5.3, balanced"],
    ["deepseek/deepseek-v4-flash-0731", "DeepSeek V4 Flash, fast and cheap"],
  ]);
});

test("no catalog yet offers only the default", () => {
  assert.deepStrictEqual(modelOptions(null), [["", "Default model"]]);
});

test("a saved model the provider doesn't list stays selectable", () => {
  const opts = modelOptions(tensorx, "claude-opus-4-8");
  assert.deepStrictEqual(opts.at(-1), ["claude-opus-4-8", "claude-opus-4-8 (not offered by TensorX)"]);
  assert.strictEqual(modelOptions(null, "claude-opus-4-8").length, 2);
});
