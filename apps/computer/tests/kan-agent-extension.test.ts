import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { describe, expect, it } from "vitest";

import { registerToolNameGuard } from "../tools/kan-agent/extension.ts";

interface ToolCallEvent {
  toolName: string;
  input: Record<string, unknown>;
}
type ToolCallResult = { block?: boolean; reason?: string } | undefined;
type ToolCallHandler = (event: ToolCallEvent) => ToolCallResult;

function toolCallGuard(): ToolCallHandler {
  let handler: ToolCallHandler | undefined;
  const pi = {
    on: (_event: string, candidate: ToolCallHandler) => {
      handler = candidate;
      return () => {};
    },
  } as unknown as ExtensionAPI;
  registerToolNameGuard(pi);
  return (event) => handler?.(event);
}

describe("kan-agent tool name guard", () => {
  it("refuses a shell call that runs a tool name as a command", () => {
    const guard = toolCallGuard();
    const bash = guard({
      toolName: "bash",
      input: { command: "sys_inspect list_catalog" },
    });
    expect(bash).toEqual({
      block: true,
      reason:
        "sys_inspect is a tool, not a shell command. Call the sys_inspect tool " +
        "with its arguments instead of running its name in bash.",
    });
    const powershell = guard({
      toolName: "powershell",
      input: { command: "install_audit --help" },
    });
    expect(powershell?.block).toBe(true);
  });

  it("lets other shell commands and tools through", () => {
    const guard = toolCallGuard();
    expect(
      guard({ toolName: "bash", input: { command: "echo sys_inspect" } }),
    ).toBeUndefined();
    expect(
      guard({ toolName: "bash", input: { command: "ls" } }),
    ).toBeUndefined();
    expect(
      guard({
        toolName: "bash",
        input: { command: "teamhub message send --content 'hi'" },
      }),
    ).toBeUndefined();
    expect(
      guard({ toolName: "read", input: { command: "sys_inspect" } }),
    ).toBeUndefined();
    expect(guard({ toolName: "bash", input: {} })).toBeUndefined();
  });
});
