import { execFileSync } from "node:child_process"
import { fileURLToPath } from "node:url"
import { Plugin } from "@opencode/plugin"

const GUARD = fileURLToPath(new URL("../../scripts/agent-guard", import.meta.url))

function guard(tool, text) {
  if (!text) return { decision: "allow", reason: "" }
  try {
    const out = execFileSync(GUARD, {
      input: JSON.stringify({ tool, text }),
      encoding: "utf8",
      timeout: 10_000,
    })
    return JSON.parse(out)
  } catch {
    // Fail open on guard errors; OpenCode's own permission rules still apply.
    return { decision: "allow", reason: "" }
  }
}

function classify(tool, input) {
  const command = input?.command ?? input?.cmd
  if (typeof command === "string") return { tool: "command", text: command }
  const filePath = input?.filePath ?? input?.path ?? input?.file
  if (typeof filePath === "string") {
    const kind = tool === "read" ? "read" : "write"
    return { tool: kind, text: filePath }
  }
  return { tool: "command", text: JSON.stringify(input ?? {}) }
}

export default Plugin.define({
  id: "homebrew-nal-guard",
  async setup(ctx) {
    // Review every permission decision; escalate to deny/ask per policy.
    await ctx.permission.hook("evaluate", (event) => {
      const source = event.source
      if (!source || source.type !== "tool") return
      // The evaluate hook sees action/resources, not full tool args; the
      // resources carry the paths/commands OpenCode matched rules against.
      const kind = event.action === "read" ? "read" : event.action === "edit" || event.action === "write" ? "write" : "command"
      for (const resource of event.resources) {
        const verdict = guard(kind, resource)
        if (verdict.decision === "deny") {
          event.effect = "deny"
          event.message = verdict.reason
          return
        }
        if (verdict.decision === "ask" && event.effect === "allow") {
          event.effect = "ask"
          event.message = verdict.reason
        }
      }
    })

    // Hard backstop for tools that never raise a permission request
    // (auto-allowed rules): deny directly before execution.
    await ctx.tool.hook("execute.before", (event) => {
      const classified = classify(event.tool, event.input)
      const verdict = guard(classified.tool, classified.text)
      if (verdict.decision === "deny") {
        throw new Error(`homebrew-nal agent boundary: ${verdict.reason}`)
      }
    })
  },
})
