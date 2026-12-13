import { strict as assert } from "node:assert";
import { existsSync, readdirSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
// @ts-ignore — plain .mjs on purpose: Pi loads it from a git clone with no build step.
import extension, { isPixelMutation } from "../pi/aseprite-ai-artist.mjs";
// @ts-ignore
import { LOOK_NUDGE } from "../hooks/shared.mjs";

// Nothing listens here, so the status probe answers fast and never touches a
// real Aseprite session.
process.env.ASEPRITE_AI_CONTROL_PORT = "19981";

type Handler = (event?: unknown, ctx?: unknown) => unknown;
type CommandDef = { description?: string; handler: Handler };

function load() {
  const handlers = new Map<string, Handler>();
  const commands = new Map<string, CommandDef>();
  const servers: { name: string; config: Record<string, unknown> }[] = [];
  const sent: { text: string; options?: Record<string, unknown> }[] = [];
  extension({
    on: (name: string, fn: Handler) => handlers.set(name, fn),
    registerCommand: (name: string, def: CommandDef) => commands.set(name, def),
    registerMcpServer: (name: string, config: Record<string, unknown>) => void servers.push({ name, config }),
    sendUserMessage: (text: string, options?: Record<string, unknown>) => void sent.push({ text, options }),
  });
  const emit = (name: string, event?: unknown) => {
    const fn = handlers.get(name);
    assert.ok(fn, `extension registers ${name}`);
    return fn(event);
  };
  return { emit, commands, servers, sent };
}

const text = (t: string) => ({ type: "text", text: t });
const result = (toolName: string, isError = false) => ({
  type: "tool_result",
  toolName,
  toolCallId: "1",
  input: {},
  content: [text("412 pixels changed")],
  isError,
});

test("the extension registers the MCP server from the package tree", () => {
  const { servers } = load();
  assert.equal(servers.length, 1);
  const { name, config } = servers[0]!;
  assert.equal(name, "aseprite-ai-artist");
  // Pi's default `codemode` exposure keeps `look` images away from the model.
  assert.equal(config.exposure, "direct");
  const args = config.args as string[];
  assert.equal(args[args.length - 1], "serve");
  // From a checkout the launcher builds on first use; the registry is the
  // fallback when the package tree is incomplete.
  assert.ok(config.command === process.execPath || config.command === "npx");
  if (config.command === process.execPath) {
    const launcher = fileURLToPath(new URL("../bin/aseprite-ai-artist.mjs", import.meta.url));
    assert.equal(args[0], launcher, "runs the shipped launcher");
  }
});

test("every skill becomes an /aseprite:<workflow> command", () => {
  const { commands } = load();
  // Every skill directory on disk, not a hardcoded count: a new skill that the
  // extension silently skipped is the bug this test exists to catch.
  const onDisk = readdirSync(new URL("../skills/", import.meta.url)).filter((name) =>
    existsSync(new URL(`../skills/${name}/SKILL.md`, import.meta.url)),
  );
  assert.deepEqual([...commands.keys()].sort(), onDisk.map((n) => `aseprite:${n}`).sort());
});

test("a command sends the skill body with the typed request", async () => {
  const { commands, sent } = load();
  const draw = commands.get("aseprite:draw");
  assert.ok(draw, "draw maps to aseprite:draw");

  await draw.handler(" a knight ", { isIdle: () => true, waitForIdle: async () => {} });
  assert.equal(sent.length, 1);
  assert.ok(sent[0]!.text.includes("User request: a knight"));
  assert.equal(sent[0]!.options, undefined, "an idle session needs no delivery mode");

  // Busy: the workflow queues behind the current run instead of failing the send.
  await draw.handler("", { isIdle: () => false, waitForIdle: async () => {} });
  assert.equal(sent.length, 2);
  assert.equal(sent[1]!.options?.deliverAs, "followUp");
  assert.ok(!sent[1]!.text.includes("User request"), "no empty request line");
});

test("mutating tools match under Pi's MCP naming", () => {
  for (const name of [
    // The server registered by this extension: hyphens become underscores.
    "mcp__aseprite_ai_artist__draw",
    "mcp__aseprite_ai_artist__recolor",
    "mcp__aseprite_ai_artist__transform",
    // The same pattern also matches the hand-wired and omp namings.
    "mcp__aseprite_aseprite_draw",
    "mcp__plugin_aseprite_aseprite__draw",
  ]) {
    assert.equal(isPixelMutation(name), true, name);
  }
  for (const name of [
    "mcp__aseprite_ai_artist__look",
    "mcp__aseprite_ai_artist__draw_extra",
    "mcp__other__draw",
    "write",
    undefined,
  ]) {
    assert.equal(isPixelMutation(name), false, String(name));
  }
});

test("look nudge is appended once per session, only after a successful mutation", async () => {
  const { emit } = load();
  emit("session_start", { type: "session_start" });

  assert.equal(await emit("tool_result", result("mcp__aseprite_ai_artist__look")), undefined);
  assert.equal(await emit("tool_result", result("mcp__aseprite_ai_artist__draw", true)), undefined);

  const first = (await emit("tool_result", result("mcp__aseprite_ai_artist__draw"))) as {
    content: unknown[];
  };
  assert.deepEqual(first.content, [text("412 pixels changed"), text(LOOK_NUDGE)]);
  assert.equal(await emit("tool_result", result("mcp__aseprite_ai_artist__recolor")), undefined);

  // A new session — Pi fires session_start for /new and /resume too — is
  // nudged once more.
  emit("session_start", { type: "session_start", reason: "new" });
  assert.ok(await emit("tool_result", result("mcp__aseprite_ai_artist__transform")));
});

test("bridge status reaches the model once per session, hidden from the transcript", async () => {
  const { emit } = load();
  emit("session_start", { type: "session_start" });

  const first = (await emit("before_agent_start", { prompt: "draw a knight" })) as {
    message: { content: string; display: boolean };
  };
  assert.match(first.message.content, /no bridge on :19981/);
  assert.equal(first.message.display, false);
  assert.equal(await emit("before_agent_start", { prompt: "now shade it" }), undefined);

  emit("session_start", { type: "session_start", reason: "resume" });
  assert.ok(await emit("before_agent_start", { prompt: "resumed" }));
});