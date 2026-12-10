/**
 * Pi extension directory entry: `extensions/kan-agent/index.ts` is the layout
 * pi's extension discovery loads (per-directory index).
 */
import kanAgentExtension from "./extension.ts";

export default kanAgentExtension;
export { KAN_AGENT_TOOL_NAMES } from "./extension.ts";
export { KAN_AGENT_SYSTEM_PROMPT } from "./system-prompt.ts";
