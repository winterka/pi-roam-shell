import { assistantRows } from "./transcript.mjs";
import { createRequire } from "node:module";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { createInterface } from "node:readline";
const [, , root, ...args] = process.argv;
const cli = `${root}/dist/pi-roam.js`;
const load = createRequire(cli);
const { createHost, webSocketLink } = await import(
  root + "/../chord/dist/index.js"
);
const { WebSocket } = load("ws");
const {
  SIGN_OUT_PATH,
  until,
  withAbortSignal,
  ThingsList,
  Workspace,
  BACKGROUND_CONTEXT: ctx,
} = await import(root + "/dist/src/api/v1/index.js");
const { AgentKind, AgentConversation, ROOT_MAIN } = await import(
  root + "/dist/plugins/sessions/contract.js"
);
async function connect() {
  if (
    args.length &&
    (args.length !== 2 || !["--pi", "--dir"].includes(args[0]))
  )
    throw Error("Expected --pi NAME or --dir PATH");
  const out = execFileSync(
    process.execPath,
    [cli, "login", "--link", ...args],
    { encoding: "utf8", timeout: 25000 },
  );
  const link = out.match(
    /http:\/\/127\.0\.0\.1:\d+\/_pi-roam\/sign-in\/owner\/#[-\w]+/,
  )?.[0];
  if (!link) throw Error("No local owner link");
  const url = new URL(link);
  const res = await fetch(url, {
    method: "POST",
    redirect: "error",
    headers: { origin: url.origin, "content-type": "application/json" },
    body: JSON.stringify({ token: url.hash.slice(1) }),
  });
  if (!res.ok) throw Error(`Sign-in HTTP ${res.status}`);
  const { token } = await res.json();
  if (!token) throw Error("Owner sign-in refused");
  const socket = new WebSocket(`ws://${url.host}/chord`, {
    origin: url.origin,
    headers: { authorization: `Bearer ${token}` },
  });
  await once(socket, "open");
  // This is a dedicated sign-in, not the user's browser session.
  let leaving = false;
  async function leave(code = 0) {
    if (leaving) return;
    leaving = true;
    try {
      const result = await fetch(new URL(SIGN_OUT_PATH, url), {
        method: "POST",
        redirect: "error",
        headers: { origin: url.origin, authorization: `Bearer ${token}` },
        signal: AbortSignal.timeout(2000),
      });
      if (!result.ok) console.error("Sign-out HTTP", result.status);
    } catch {
      console.error("Could not sign out");
    }
    process.exit(code);
  }
  for (const signal of ["SIGHUP", "SIGINT", "SIGTERM"])
    process.on(signal, () => leave());
  socket.on("close", () => leave(1));
  const host = createHost({ onError: console.error });
  host.connect(webSocketLink(socket), { principal: { kind: "server" } }, ctx);
  await host.load([], ctx);
  return { host, leave };
}
const { saidParts } = await import(root + "/dist/plugins/harness/contract.js");
const { ModelProviderModels } = await import(
  root + "/dist/plugins/providers/own.js"
);
const { SessionModels } = await import(
  root + "/dist/plugins/providers/contract.js"
);
const write = (data) => process.stdout.write(JSON.stringify(data) + "\n");
const { host, leave } = await connect().catch(() => {
  console.error(
    "Roam sign-in failed. Check the local Pi runtime and sign-in plugin.",
  );
  process.exit(1);
});
const feeds = new Map();
async function using(type, params, follow, fn) {
  const ref = await host.get(type, params, ctx, { follow });
  try {
    return await fn(ref);
  } finally {
    ref.release();
  }
}
const workspace = (workspace, follow, fn) =>
  using(Workspace, { workspace }, follow, fn);
const things = (workspace, fn) =>
  using(ThingsList, { workspace, kind: "", from: "here" }, ["list"], (r) =>
    fn(r.list.value.rows),
  );

function words(content) {
  if (typeof content === "string") return content;
  return (content ?? [])
    .map((p) => {
      if (p.type === "text") return p.text;
      if (p.type === "image") return "[image]";
    })
    .filter(Boolean)
    .join("\n");
}
function entryRows(entry) {
  const message = entry.model?.[0];
  return message?.role === "assistant" ? assistantRows(message) : [row(entry)];
}
function row(entry) {
  const m = entry.model?.[0];
  if (entry.kind === "pi.sessions.chat")
    return [entry.data.author.name, entry.data.said];
  if (m?.role === "user")
    return [
      entry.data?.author?.name ?? "You",
      words(
        entry.kind === "pi.harness.input" && Array.isArray(m.content)
          ? saidParts(m.content, entry)
          : m.content,
      ),
    ];
  if (m?.role === "toolResult")
    return [
      m.toolName ?? "tool",
      m.isError ? words(m.content).slice(0, 500) : "✓",
    ];
  return [entry.kind, entry.data?.summary ?? "·"];
}
// Keep the overlap between successive Durable windows, not just the last frame.
function render(feed, view) {
  if (!view || feeds.get(feed.session) !== feed) return;
  for (const e of view.entries)
    if (!feed.rows.has(e.id)) feed.rows.set(e.id, entryRows(e));
  feed.view = view;
  const live = view.docs["pi.live"] ?? {};
  // During token streaming the committed transcript rarely changes.
  if (feed.sent !== feed.rows.size) {
    const lines = [...feed.rows].sort(([a], [b]) => a - b).flatMap(([, rows]) => rows);
    write({
      event: "history",
      session: feed.session,
      lines: lines.filter((r) => r[1]),
    });
    feed.sent = feed.rows.size;
  }
  const lines = [];
  if (live.generation?.message)
    lines.push(...assistantRows(live.generation.message));
  if (live.runFailure)
    lines.push(["Error", live.runFailure.detail ?? live.runFailure.reason]);
  const pending = (view.docs["pi.inbox"]?.items ?? []).filter(
    (i) => i.mode !== "write",
  );
  for (const item of pending) {
    const content =
      item.entry?.kind === "pi.harness.input" && Array.isArray(item.content)
        ? saidParts(item.content, item.entry)
        : item.content;
    lines.push([item.mode === "steer" ? "Steering" : "Queued", words(content)]);
  }
  const queued = pending.length;
  write({
    event: "view",
    session: feed.session,
    lines: lines.filter((r) => r[1]),
    status:
      (live.run ? "working" : live.runFailure ? "failed" : "idle") +
      (queued ? ` · ${queued} queued` : ""),
  });
}
function close(session) {
  const feed = feeds.get(session);
  feeds.delete(session);
  if (feed?.timer) clearTimeout(feed.timer);
  if (feed?.watch) void feed.watch.stop();
  feed?.ref?.release();
}
async function open(session) {
  close(session);
  const feed = { session, rows: new Map() };
  feeds.set(session, feed);
  try {
    feed.conversation = await workspace(
      session,
      ["activity"],
      (w) => w.activity.value.summary?.main ?? ROOT_MAIN,
    );
    const ref = await host.get(
      AgentConversation,
      { session, conversation: feed.conversation },
      ctx,
    );
    if (feeds.get(session) !== feed) return ref.release();
    feed.ref = ref;
    const watch = await ref.view.watch(ctx);
    if (feeds.get(session) !== feed) return void watch.stop();
    feed.watch = watch;
    render(feed, watch.value);
    watch.start(async (call) => {
      if (call.kind === "failed")
        return write({ session, event: "failed", error: call.error.message });
      if (call.kind !== "value") return;
      feed.latest = call.value;
      feed.timer ??= setTimeout(() => {
        feed.timer = null;
        render(feed, feed.latest);
      }, 75);
    });
  } catch (err) {
    if (feeds.get(session) === feed) close(session);
    throw err;
  }
}
async function request(q) {
  const { session, op } = q;
  const f = feeds.get(session);
  switch (op) {
    case "list":
      return workspace(q.workspace ?? "", ["children"], (w) => ({
        ...w.info.value,
        children: w.children.value.rows.map(
          ({ workspace, name, kind, presence }) => ({
            workspace,
            name,
            kind,
            status: presence.summary?.run,
            touched: presence.touchedAt,
          }),
        ),
      }));
    case "things":
      return things(q.workspace, (rows) =>
        rows.map(({ name, kind }) => ({ name, kind })),
      );
    case "create":
      return workspace(q.workspace, [], (w) =>
        w.makeWorkspace(
          {
            name: q.name,
            kind: q.folder ? "pi.coding.project" : "pi.sessions.session",
            input: q.folder ? { folder: q.folder } : {},
          },
          ctx,
        ),
      );
    case "open":
      return open(session);
    case "close":
      return close(session);
  }
  if (!f?.ref) throw Error("Session not connected; reopen it");
  switch (op) {
    case "send":
      return f.ref.submit(
        {
          parts: [q.text],
          whenBusy: q.steer ? "steer" : "followUp",
          requestId: crypto.randomUUID(),
        },
        ctx,
      );
    case "stop":
      return f.ref.abort(ctx);
    case "compact":
      return f.ref.compact({}, ctx);
    case "older": {
      const min = Math.min(...f.rows.keys());
      if (!Number.isFinite(min) || min <= 1) return 0;
      const { items } = await f.ref.entries(
        { maxEntry: min - 1, limit: 100, order: "descending" },
        ctx,
      );
      for (const e of items) f.rows.set(e.id, row(e));
      render(f, f.view);
      return items.length;
    }
    case "models":
      return using(
        SessionModels,
        { workspace: session, agents: "own" },
        ["listed"],
        async (r) => {
          await until(
            r.complete,
            Boolean,
            withAbortSignal(AbortSignal.timeout(15000), ctx),
          );
          return Promise.all(
            r.listed.value.rows.map(({ provider, name }) =>
              using(ModelProviderModels, { provider }, ["models"], (m) => ({
                provider,
                name,
                models: m.models.value.rows,
              })),
            ),
          );
        },
      );
    case "model":
      return things(session, (rows) => {
        const thing = rows.find((r) => r.kind === "pi.sessions.agent")?.thing;
        if (!thing) throw Error("No agent in this session");
        return using(
          AgentKind.contract,
          { workspace: session, thing },
          [],
          (r) =>
            r.setModel({ conversation: f.conversation, model: q.choice }, ctx),
        );
      });
    default:
      throw Error("Unknown command");
  }
}
const input = createInterface({ input: process.stdin });
input.on("close", () => leave());
input.on("line", async (line) => {
  let q;
  try {
    q = JSON.parse(line);
    write({ id: q.id, result: (await request(q)) ?? null });
  } catch (error) {
    write({ id: q?.id, error: error.message });
  }
});
