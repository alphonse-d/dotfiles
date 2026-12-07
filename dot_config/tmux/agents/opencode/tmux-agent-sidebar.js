// OpenCode v2 server plugin feeding the tmux agent sidebar (~/.config/tmux/agents/bin/hook.sh).
// Installed by symlink into ~/.config/opencode/plugins/tmux-agent-sidebar.js via agents/install.sh.
//
// V2 events carry their payload in `event.data` (V1 used `event.properties`), and the
// lifecycle events are session.execution.* / session.idle rather than message.*.
import { execFile, spawnSync } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

const HOOK = join(homedir(), ".config", "tmux", "agents", "bin", "hook.sh");

function extractTextFromParts(parts) {
  if (!Array.isArray(parts)) return "";
  return parts
    .filter((p) => p?.type === "text" && !p.synthetic && typeof p.text === "string")
    .map((p) => p.text)
    .join(" ")
    .trim();
}

function extractPromptText(event) {
  if (!event) return "";
  if (typeof event.prompt === "string") return event.prompt.trim();
  if (typeof event.prompt?.text === "string") return event.prompt.text.trim();
  if (typeof event.text === "string") return event.text.trim();
  if (typeof event.input === "string") return event.input.trim();
  return (
    extractTextFromParts(event.parts) ||
    extractTextFromParts(event.prompt?.parts) ||
    extractTextFromParts(event.input?.parts) ||
    ""
  );
}

export default {
  id: "tmux-agent-sidebar",

  async setup(ctx) {
    if (!process.env.TMUX_PANE) return;

    // Serialize async hook invocations so tmux pane state updates arrive in event order.
    let queue = Promise.resolve();
    const runHook = (eventName, payload) => {
      queue = queue
        .then(
          () =>
            new Promise((resolve) => {
              const child = execFile(
                "bash",
                [HOOK, eventName, "opencode"],
                { timeout: 5000 },
                () => resolve(),
              );
              child.stdin?.end(JSON.stringify(payload ?? {}));
            }),
        )
        .catch(() => {});
      return queue;
    };

    const runHookSync = (eventName, payload) => {
      try {
        spawnSync("bash", [HOOK, eventName, "opencode"], {
          input: JSON.stringify(payload ?? {}),
          timeout: 2000,
          stdio: ["pipe", "ignore", "ignore"],
        });
      } catch {
        // Never fail the OpenCode session if tmux/hook cleanup fails.
      }
    };

    const rootSessions = new Set();
    const childSessions = new Set();
    const activeTurns = new Set();
    const finished = new Set(); // dedupe Stop across execution.* and session.idle
    // sessionID -> { messageID, parts: Map<ordinal, text> } for the latest assistant message.
    const assistantText = new Map();
    let rootSessionID = null;
    let paneAnnounced = true; // setup emits SessionStart

    const isChild = (sessionID) => Boolean(sessionID && childSessions.has(sessionID));

    const rememberText = (sessionID, messageID, ordinal, text) => {
      let entry = assistantText.get(sessionID);
      if (!entry || entry.messageID !== messageID) {
        entry = { messageID, parts: new Map() };
        assistantText.set(sessionID, entry);
      }
      entry.parts.set(ordinal, text);
    };

    const getText = (sessionID) => {
      const entry = assistantText.get(sessionID);
      if (!entry) return "";
      return Array.from(entry.parts.entries())
        .sort(([a], [b]) => a - b)
        .map(([, text]) => text)
        .join(" ")
        .trim();
    };

    const markActive = (sessionID) => {
      if (!sessionID || isChild(sessionID)) return;
      rootSessions.add(sessionID);
      rootSessionID = sessionID;
      activeTurns.add(sessionID);
      finished.delete(sessionID);
    };

    // force: terminal events must always settle the pane, even if we missed the start
    // of the turn (for example, the plugin reloaded while the session was running).
    const emitStop = (sessionID, payload, force = false) => {
      if (!sessionID || isChild(sessionID) || finished.has(sessionID)) return;
      if (!force && !activeTurns.has(sessionID) && !payload?.error) return;
      activeTurns.delete(sessionID);
      finished.add(sessionID);
      return runHook("Stop", payload);
    };

    const handleEvent = async (event) => {
      if (!event?.type) return;
      const data = event.data || event.properties || {};

      switch (event.type) {
        case "session.created": {
          const sessionID = data.sessionID;
          if (!sessionID) break;
          if (data.parentID) {
            childSessions.add(sessionID);
            break;
          }
          if (rootSessions.size === 0) {
            if (!paneAnnounced) {
              await runHook("SessionStart", { source: "startup" });
              paneAnnounced = true;
            }
          }
          rootSessions.add(sessionID);
          rootSessionID = sessionID;
          break;
        }

        case "session.execution.started": {
          const sessionID = data.sessionID;
          if (!sessionID || isChild(sessionID)) break;
          markActive(sessionID);
          assistantText.delete(sessionID);
          await runHook("UserPromptSubmit", { prompt: "" });
          break;
        }

        case "session.status": {
          const sessionID = data.sessionID;
          if (!sessionID || isChild(sessionID)) break;
          const status = data.status;
          const type = typeof status === "string" ? status : status?.type;
          if (type === "busy" || type === "retry") {
            markActive(sessionID);
            if (type === "busy") assistantText.delete(sessionID);
            await runHook("UserPromptSubmit", { prompt: "" });
          } else if (type === "idle") {
            await emitStop(sessionID, { last_assistant_message: getText(sessionID) });
          }
          break;
        }

        case "session.execution.succeeded": {
          const sessionID = data.sessionID;
          if (!sessionID || isChild(sessionID)) break;
          await emitStop(sessionID, { last_assistant_message: getText(sessionID) }, true);
          break;
        }

        case "session.execution.failed": {
          const sessionID = data.sessionID;
          if (!sessionID || isChild(sessionID)) break;
          const msg = data.error?.message || data.error?.type || "error";
          await emitStop(sessionID, { error: msg }, true);
          break;
        }

        case "session.execution.interrupted": {
          const sessionID = data.sessionID;
          if (!sessionID || isChild(sessionID) || finished.has(sessionID)) break;
          activeTurns.delete(sessionID);
          finished.add(sessionID);
          await runHook(data.reason === "user" ? "Interrupt" : "Stop", {});
          break;
        }

        case "session.idle": {
          const sessionID = data.sessionID;
          if (!sessionID || isChild(sessionID)) break;
          await emitStop(sessionID, { last_assistant_message: getText(sessionID) });
          break;
        }

        case "session.text.ended": {
          const { sessionID, assistantMessageID, ordinal, text } = data;
          if (!sessionID || isChild(sessionID) || typeof text !== "string") break;
          rememberText(sessionID, assistantMessageID, ordinal ?? 0, text);
          break;
        }

        case "permission.asked": {
          // Subagent approvals still need the user, so do not filter child sessions here.
          await runHook("Notification", {
            message: `approve ${data.action || data.message || "tool"}`,
          });
          break;
        }

        case "permission.replied": {
          if (data.sessionID && !isChild(data.sessionID)) markActive(data.sessionID);
          await runHook("UserPromptSubmit", { prompt: "" });
          break;
        }

        case "form.created": {
          const form = data.form;
          await runHook("Notification", {
            message: `question: ${form?.title || "input"}`,
          });
          break;
        }

        case "form.replied":
        case "form.cancelled": {
          if (data.sessionID && !isChild(data.sessionID)) markActive(data.sessionID);
          await runHook("UserPromptSubmit", { prompt: "" });
          break;
        }

        case "session.deleted": {
          const sessionID = data.sessionID;
          if (!sessionID) break;
          childSessions.delete(sessionID);
          assistantText.delete(sessionID);
          activeTurns.delete(sessionID);
          finished.delete(sessionID);
          rootSessions.delete(sessionID);
          if (sessionID === rootSessionID) {
            rootSessionID = Array.from(rootSessions).at(-1) ?? null;
          }
          if (rootSessions.size === 0) {
            runHookSync("SessionEnd", {});
            paneAnnounced = false;
          }
          break;
        }
      }
    };

    // Mark the pane idle as soon as OpenCode loads plugins.
    await runHook("SessionStart", { source: "startup" });

    const controller = new AbortController();
    if (ctx?.event?.subscribe) {
      void (async () => {
        try {
          for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
            await handleEvent(event);
          }
        } catch {
          // Ignore abort / stream teardown errors on plugin unload.
        }
      })();
    }

    if (ctx?.session?.hook) {
      await ctx.session.hook("prompt", async (event) => {
        const sessionID = event?.sessionID || rootSessionID;
        if (!sessionID || isChild(sessionID)) return;
        markActive(sessionID);
        assistantText.delete(sessionID);
        const prompt = extractPromptText(event);
        await runHook("UserPromptSubmit", { prompt });
      });
    }

    if (ctx?.tool?.hook) {
      await ctx.tool.hook("execute.after", async (event) => {
        if (!event?.tool) return;
        const args = event?.input ?? event?.args ?? {};
        await runHook("PostToolUse", {
          tool_name: event.tool,
          tool_input: args,
        });
      });
    }

    return () => {
      controller.abort();
      runHookSync("SessionEnd", {});
    };
  },
};
