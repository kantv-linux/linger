import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import {
  cpuInferenceBudget,
  describeServerFailure,
  MIN_CPU_INFERENCE_CORES,
  MIN_CPU_INFERENCE_MEM_BYTES,
  modelAlias,
  serverArgs,
  statePaths,
  type HostInfo,
} from "../../local-model-host.mjs";

function host(overrides: Partial<HostInfo> = {}): HostInfo {
  return {
    cpuModel: "Test CPU",
    cores: 8,
    flags: ["avx2", "avx512f"],
    memTotalBytes: 16 * 1024 * 1024 * 1024,
    gpus: [],
    ...overrides,
  };
}

let stateDir: string;

afterEach(async () => {
  if (stateDir) await rm(stateDir, { force: true, recursive: true });
});

describe("serverArgs", () => {
  it("keeps CPU-only off every device and bounds the context window", () => {
    const args = serverArgs("/m/model.gguf", 8125, { alias: "model" });
    expect(args).toContain("--device");
    expect(args[args.indexOf("--device") + 1]).toBe("none");
    expect(args).toContain("--no-op-offload");
    expect(args[args.indexOf("-ngl") + 1]).toBe("0");
    expect(args[args.indexOf("--ctx-size") + 1]).toBe("16384");
    expect(args[args.indexOf("--reasoning-budget") + 1]).toBe("128");
    expect(args[args.indexOf("--alias") + 1]).toBe("model");
    expect(args[args.indexOf("-m") + 1]).toBe("/m/model.gguf");
  });

  it("leaves thread count and prompt batch to the engine", () => {
    // Pinning them measured 35% slower prompt processing on a 4.6k-token
    // prompt, which is most of an Agent's first wait.
    const args = serverArgs("/m/model.gguf", 8125);
    expect(args).not.toContain("-t");
    expect(args).not.toContain("--ubatch-size");
  });

  it("opts into GPU/Vulkan offload when asked", () => {
    const args = serverArgs("/m/model.gguf", 8125, {
      alias: "model",
      enableGpu: true,
    });
    expect(args[args.indexOf("-ngl") + 1]).toBe("99");
    expect(args).not.toContain("--device");
    expect(args).not.toContain("--no-op-offload");
  });
});

describe("cpuInferenceBudget", () => {
  it("accepts a modern 16GiB machine with AVX2", () => {
    expect(cpuInferenceBudget(host())).toEqual({ ok: true });
  });

  it("rejects memory below 8GiB", () => {
    const result = cpuInferenceBudget(
      host({ memTotalBytes: MIN_CPU_INFERENCE_MEM_BYTES - 1 }),
    );
    expect(result.ok).toBe(false);
    if (!result.ok) expect(result.reason).toMatch(/memory/);
  });

  it("rejects fewer than 4 logical CPUs", () => {
    const result = cpuInferenceBudget(
      host({ cores: MIN_CPU_INFERENCE_CORES - 1 }),
    );
    expect(result.ok).toBe(false);
    if (!result.ok) expect(result.reason).toMatch(/logical CPUs/);
  });

  it("rejects a CPU without AVX2 when flags are known", () => {
    const result = cpuInferenceBudget(host({ flags: ["sse4_2", "avx"] }));
    expect(result.ok).toBe(false);
    if (!result.ok) expect(result.reason).toMatch(/AVX2/);
  });

  it("does not require AVX-512: the engine builds are portable", () => {
    expect(cpuInferenceBudget(host({ flags: ["avx2"] }))).toEqual({ ok: true });
  });

  it("does not require SIMD flags when /proc/cpuinfo is unavailable", () => {
    expect(cpuInferenceBudget(host({ flags: [] }))).toEqual({ ok: true });
  });
});

describe("modelAlias", () => {
  it("keeps the file name, extension included", () => {
    expect(modelAlias("/home/you/gemma-4-E4B_q4_0-it.gguf")).toBe(
      "gemma-4-E4B_q4_0-it.gguf",
    );
  });

  it("sanitizes characters the API and llama-server reject", () => {
    expect(modelAlias("/m/my model (1).gguf")).toBe("my-model--1.gguf");
  });
});

describe("describeServerFailure", () => {
  it("turns a Vulkan start failure into one sentence with the fix", async () => {
    stateDir = await mkdtemp(join(tmpdir(), "linger-lmh-"));
    const logPath = join(stateDir, "llama-server.log");
    await writeFile(
      logPath,
      "ggml_vulkan: ErrorOutOfDeviceMemory at vkAllocateMemory\n",
    );
    expect(
      describeServerFailure({ logPath, signalCode: null, exitCode: 1 }),
    ).toMatch(/turn GPU off/u);
  });

  it("names the log for an unexplained exit", async () => {
    stateDir = await mkdtemp(join(tmpdir(), "linger-lmh-"));
    const logPath = join(stateDir, "llama-server.log");
    await mkdir(stateDir, { recursive: true });
    await writeFile(logPath, "llama_server: initializing ...\n");
    expect(
      describeServerFailure({ logPath, signalCode: null, exitCode: 1 }),
    ).toMatch(/exited with code 1/u);
  });

  it("reads the last error line when the log has one", async () => {
    stateDir = await mkdtemp(join(tmpdir(), "linger-lmh-"));
    const logPath = join(stateDir, "llama-server.log");
    await writeFile(logPath, "E llama_model_loader: unknown model format\n");
    expect(
      describeServerFailure({ logPath, signalCode: null, exitCode: 1 }),
    ).toMatch(/unknown model format/u);
  });
});

describe("statePaths", () => {
  it("keeps the launch artifacts together in the state directory", () => {
    const paths = statePaths("/state");
    expect(paths.argvPath).toBe("/state/llama-server.argv");
    expect(paths.pidPath).toBe("/state/llama-server.pid");
    expect(paths.logPath).toBe("/state/llama-server.log");
  });
});
