/**
 * Kan-Agent Pi extension entry point: the OS-orchestration tool surface.
 *
 * Registers the 7 atomic tools into Pi's tool-calling channel and installs the permission gate.
 * Unlike the standalone Kan-Agent product, this extension adds tools to whatever Agent Linger is
 * running: it neither narrows the active tool set nor replaces the system prompt, because Pi here
 * is Linger's general agent runtime and the Agent's own instructions come from TeamHub.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { registerPermissionGate } from "./permission.ts";
import { registerProgressReporter } from "./progress.ts";
import { createKanAgentTools } from "./tools.ts";

export { KAN_AGENT_SYSTEM_PROMPT } from "./system-prompt.ts";

/** The tool surface this extension declares to the model: its 7 atomic tools and nothing else. */
export const KAN_AGENT_TOOL_NAMES = [
  "repo_fetch",
  "install_audit",
  "source_patch",
  "sandbox_build",
  "atomic_deploy",
  "system_rollback",
  "sys_inspect",
] as const;

export default function kanAgentExtension(pi: ExtensionAPI): void {
  for (const tool of createKanAgentTools()) {
    pi.registerTool(tool);
  }
  registerPermissionGate(pi);
  // Headless runs otherwise look hung: pi writes the final text only at the end of the run.
  registerProgressReporter(pi);
}
