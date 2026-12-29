// A tool call is data, not part of the surrounding Markdown message.
export function assistantRows(message) {
  const rows = [];
  const text = [];
  function flush() {
    if (text.length) rows.push(["Pi", text.join("\n"), "markdown"]);
    text.length = 0;
  }
  const parts = message.content ?? [];
  if (typeof parts === "string") {
    if (parts) text.push(parts);
  } else {
    for (const part of parts) {
      if (part.type === "text" && part.text) text.push(part.text);
      if (part.type === "image") text.push("[image]");
      if (part.type === "toolCall") {
        flush();
        rows.push([
          `→ ${part.name ?? "tool"}`,
          JSON.stringify(part.arguments ?? {}, null, 2),
          "json",
        ]);
      }
    }
  }
  flush();
  if (!rows.length && message.errorMessage)
    rows.push(["Error", message.errorMessage]);
  return rows;
}
