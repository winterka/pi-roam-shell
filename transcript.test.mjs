import assert from "node:assert/strict";
import test from "node:test";
import { assistantRows } from "./transcript.mjs";

test("keep full tool JSON separate from Markdown in message order", () => {
  const args = { command: `echo "**hello**"\n${"λ".repeat(300)}`, timeout: 5 };
  const rows = assistantRows({
    content: [
      { type: "text", text: "**Before**" },
      { type: "toolCall", name: "bash", arguments: args },
      { type: "toolCall", name: "read", arguments: { path: "foo" } },
      { type: "text", text: "After" },
    ],
  });
  assert.deepEqual(rows, [
    ["Pi", "**Before**", "markdown"],
    ["→ bash", JSON.stringify(args, null, 2), "json"],
    ["→ read", '{\n  "path": "foo"\n}', "json"],
    ["Pi", "After", "markdown"],
  ]);
  assert.deepEqual(JSON.parse(rows[1][1]), args);
});
