/**
 * Pi extension: the Pi half of the parity Claude Code gets from its plugin.
 *
 * Pi installs this repository as a package (`pi install
 * npm:@pebbly/aseprite-ai-artist`) and discovers the `skills/` tree natively —
 * but a package has no plugin manifest, no hooks.json and no MCP prompts, so
 * this module restores the rest, declared in the `pi` manifest of
 * package.json:
 *
 * - The MCP server, registered here, so one `pi install` is the whole setup.
 *   A `mcp.json` entry with the same name takes precedence, so `install pi`
 *   and this registration never double up.
 * - The `/aseprite:<workflow>` commands, from the same SKILL.md files the
 *   other harnesses read.
 * - SessionStart → a hidden note on the first prompt saying whether the
 *   bridge is reachable.
 * - PostToolUse on draw/recolor/transform → the "look at it" nudge, appended
 *   to the first successful mutating result of the session.
 *
 * Plain `.mjs` with no imports from Pi: a package cloned from git has no
 * build step and no dev dependencies, and the handlers only use the event
 * payloads.
 */

import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { bridgeStatusMessage, LOOK_NUDGE, loadSkillCommands, skillPrompt } from "../hooks/shared.mjs";

const PKG_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

// Pi names MCP tools `mcp__<server>__<tool>`, with every character of the
// server name that is not a letter, digit or `_` replaced by `_`: the server
// registered below as `aseprite-ai-artist` gives `mcp__aseprite_ai_artist__draw`.
// The same pattern the omp extension uses matches every naming of this server.
const PIXEL_MUTATION = /^mcp__.*aseprite.*_(?:draw|recolor|transform)$/;

export function isPixelMutation(toolName) {
  return typeof toolName === "string" && PIXEL_MUTATION.test(toolName);
}

// The launcher the Claude Code plugin runs: from a git checkout it builds once
// on first use and then executes dist/cli.js; an npm install already carries
// dist. The npx fallback only matters when the package tree is incomplete.
function serverConfig() {
  const launcher = path.join(PKG_ROOT, "bin", "aseprite-ai-artist.mjs");
  return existsSync(launcher)
    ? { command: process.execPath, args: [launcher, "serve"] }
    : { command: "npx", args: ["-y", "@pebbly/aseprite-ai-artist@latest", "serve"] };
}

export default function asepriteAiArtist(pi) {
  let status = null;
  let statusSent = false;
  let nudged = false;

  const reset = () => {
    // Probe at session start so the first prompt never waits on it.
    status = bridgeStatusMessage();
    statusSent = false;
    nudged = false;
  };
  // Pi fires session_start for startup, reload, /new, /resume and /fork alike,
  // so this is the one reset point omp needs session_switch for.
  pi.on("session_start", reset);

  // The server first: the tools are the point. A failed registration — a name
  // another extension took, say — must not take the commands and the hooks
  // down with it.
  try {
    pi.registerMcpServer("aseprite-ai-artist", {
      ...serverConfig(),
      // Pi reaches MCP tools through `codemode` scripts unless told otherwise,
      // and a `look` image only reaches the model from a direct call. The
      // eighteen tools are declared like built-ins; `install pi` writes the
      // same exposure into mcp.json.
      exposure: "direct",
      description:
        "Draw and animate pixel art in a live Aseprite window: batch drawing, palettes, tiles, animation, review and export.",
    });
  } catch (err) {
    process.stderr.write(
      `[aseprite-ai-artist] could not register the MCP server: ${err.message}; the /aseprite:* commands and hooks still work. See docs/INSTALL.md.\n`,
    );
  }

  try {
    for (const command of loadSkillCommands()) {
      pi.registerCommand(command.name, {
        description: command.description,
        handler: async (args, ctx) => {
          const prompt = skillPrompt(command, args ?? "");
          if (ctx && !ctx.isIdle()) {
            // A workflow typed while the agent is busy queues behind the
            // current run instead of failing the send.
            pi.sendUserMessage(prompt, { deliverAs: "followUp" });
          } else {
            pi.sendUserMessage(prompt);
          }
          // Print/RPC runs exit when the command returns; wait for the turn it started.
          await ctx?.waitForIdle?.();
        },
      });
    }
  } catch {
    // A package load must not take the session down; the MCP tools and
    // resources work without the commands.
    process.stderr.write(
      "[aseprite-ai-artist] skills not found next to the extension; /aseprite:* commands are skipped. See docs/INSTALL.md.\n",
    );
  }

  pi.on("before_agent_start", async () => {
    if (statusSent) return;
    statusSent = true;
    return {
      message: {
        customType: "aseprite-ai-artist/status",
        content: await (status ?? bridgeStatusMessage()),
        display: false,
      },
    };
  });

  // Once per session: a reminder the model sees on every draw becomes noise it
  // learns to skip.
  pi.on("tool_result", async (event) => {
    if (nudged || event.isError || !isPixelMutation(event.toolName)) return;
    // A malformed result must not spend the session's one nudge.
    if (!Array.isArray(event.content)) return;
    nudged = true;
    return { content: [...event.content, { type: "text", text: LOOK_NUDGE }] };
  });
}