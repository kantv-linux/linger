import { spawn } from "node:child_process";
import {
  chmod,
  mkdir,
  mkdtemp,
  readFile,
  rm,
  writeFile,
} from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import {
  cpuInferenceBudget,
  describeServerFailure,
  MIN_CPU_INFERENCE_CORES,
  MIN_CPU_INFERENCE_MEM_BYTES,
  ensureLocalModelServer,
  isHealthy,
  modelAlias,
  recordedModel,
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

describe("recordedModel", () => {
  it("returns undefined when no model is recorded", async () => {
    const dir = await mkdtemp(join(tmpdir(), "linger-rm-none-"));
    expect(recordedModel(dir)).toBeUndefined();
    await rm(dir, { force: true, recursive: true });
  });

  it("reports the recorded path and GPU flag regardless of file presence", async () => {
    const dir = await mkdtemp(join(tmpdir(), "linger-rm-rec-"));
    const statePath = join(dir, "llama-server.state.json");
    await writeFile(
      statePath,
      JSON.stringify({
        modelPath: "/nonexistent/model.gguf",
        enableGpu: true,
        alias: "model.gguf",
        port: 8125,
      }),
    );
    expect(recordedModel(dir)).toEqual({
      modelPath: "/nonexistent/model.gguf",
      enableGpu: true,
    });
    await rm(dir, { force: true, recursive: true });
  });
});

// A llama-server stand-in that binds the port only after a delay, so two
// concurrent starts overlap the way the stack launcher and the Settings entry
// do. It answers exactly what the runtime reads to describe a served model.
const FAKE_SERVER = `#!/usr/bin/env node
const http = require("node:http");
const args = process.argv.slice(2);
const port = Number(args[args.indexOf("--port") + 1]);
const model = args[args.indexOf("-m") + 1];
setTimeout(() => {
  http
    .createServer((req, res) => {
      res.setHeader("content-type", "application/json");
      if (req.url === "/health") return res.end(JSON.stringify({ status: "ok" }));
      if (req.url === "/props")
        return res.end(
          JSON.stringify({
            model_path: model,
            default_generation_settings: { n_ctx: 16384 },
          }),
        );
      if (req.url === "/v1/models")
        return res.end(
          JSON.stringify({ data: [{ id: "fake", meta: { n_ctx: 16384 } }] }),
        );
      res.end("{}");
    })
    .listen(port, "127.0.0.1");
}, 1200);
`;

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const probe = createServer();
    probe.once("error", reject);
    probe.listen(0, "127.0.0.1", () => {
      const address = probe.address();
      if (address === null || typeof address === "string") {
        probe.close(() => reject(new Error("cannot determine a free port")));
        return;
      }
      const { port } = address;
      probe.close(() => resolve(port));
    });
  });
}

async function waitFor(check: () => Promise<boolean>, timeoutMs: number) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(100);
  }
  throw new Error("condition did not hold in time");
}

async function fakeRuntime() {
  const dir = await mkdtemp(join(tmpdir(), "linger-lmh-race-"));
  const bin = join(dir, "llama-server");
  await writeFile(bin, FAKE_SERVER, { mode: 0o755 });
  await chmod(bin, 0o755);
  const modelPath = join(dir, "model.gguf");
  await writeFile(modelPath, "gguf");
  return { bin, modelPath, stateDir: join(dir, "state") };
}

async function recordedPid(stateDir: string) {
  try {
    const text = await readFile(join(stateDir, "llama-server.pid"), "utf8");
    return Number.parseInt(text.trim(), 10);
  } catch {
    return undefined;
  }
}

async function stopRecordedOf(stateDir: string) {
  const pid = await recordedPid(stateDir);
  if (!pid) return;
  try {
    process.kill(-pid, "SIGTERM");
  } catch {
    try {
      process.kill(pid, "SIGTERM");
    } catch {
      // Already gone.
    }
  }
}

describe("concurrent starts of one llama-server", () => {
  const cleanups: (() => Promise<void>)[] = [];
  afterEach(async () => {
    for (const cleanup of cleanups.splice(0)) await cleanup();
  });

  it("waits for a start that is still loading instead of racing it for the port", async () => {
    const fake = await fakeRuntime();
    cleanups.push(() => stopRecordedOf(fake.stateDir));
    const port = await freePort();
    const options = {
      enableGpu: false,
      env: { ...process.env, LINGER_LLAMA_BIN: fake.bin },
      modelPath: fake.modelPath,
      port,
      stateDir: fake.stateDir,
    };

    const first = ensureLocalModelServer(options);
    await sleep(200); // the first is still loading its model
    const second = ensureLocalModelServer(options);
    const [a, b] = await Promise.all([first, second]);

    expect(a.reused || b.reused).toBe(true);
    const pid = await recordedPid(fake.stateDir);
    expect(pid).toBeGreaterThan(0);
    expect(a.alias).toBe(b.alias);
  });

  it("does not let the loser stop the server that won the port", async () => {
    const fake = await fakeRuntime();
    cleanups.push(() => stopRecordedOf(fake.stateDir));
    const port = await freePort();
    const options = {
      enableGpu: false,
      env: { ...process.env, LINGER_LLAMA_BIN: fake.bin },
      modelPath: fake.modelPath,
      port,
      stateDir: fake.stateDir,
    };

    // Both start before either has a pid recorded, so both spawn.
    await Promise.all([
      ensureLocalModelServer(options),
      ensureLocalModelServer(options),
    ]);

    const pid = await recordedPid(fake.stateDir);
    expect(pid).toBeGreaterThan(0);
    // The winner must still be serving: a losing racer only stops its own.
    expect(() => process.kill(pid!, 0)).not.toThrow();
  });

  it("refuses when the port is held by a server this runtime did not start", async () => {
    const fake = await fakeRuntime();
    // Somebody else's llama-server on the port: nothing this runtime recorded.
    const port = await freePort();
    const stranger = spawn(
      fake.bin,
      ["-m", fake.modelPath, "--host", "127.0.0.1", "--port", String(port)],
      { detached: true, stdio: "ignore" },
    );
    stranger.unref();
    cleanups.push(async () => {
      try {
        process.kill(-stranger.pid!, "SIGTERM");
      } catch {
        // Already gone.
      }
    });
    await waitFor(() => isHealthy(`http://127.0.0.1:${port}`), 10_000);

    const other = join(fake.stateDir, "..", "other.gguf");
    await writeFile(other, "gguf");
    await expect(
      ensureLocalModelServer({
        enableGpu: false,
        env: { ...process.env, LINGER_LLAMA_BIN: fake.bin },
        modelPath: other,
        port,
        stateDir: fake.stateDir,
      }),
    ).rejects.toThrow(/already serving/u);
  });
});

describe("model replacement (replace option)", () => {
  const cleanups: (() => Promise<void>)[] = [];
  afterEach(async () => {
    for (const cleanup of cleanups.splice(0)) await cleanup();
  });

  it("stops the recorded server and serves a different .gguf when replace is set", async () => {
    const fake = await fakeRuntime();
    cleanups.push(() => stopRecordedOf(fake.stateDir));
    const port = await freePort();
    const env = { ...process.env, LINGER_LLAMA_BIN: fake.bin };

    // Start the first model.
    const first = await ensureLocalModelServer({
      enableGpu: false,
      env,
      modelPath: fake.modelPath,
      port,
      stateDir: fake.stateDir,
    });
    expect(first.reused).toBe(false);

    // A second .gguf takes the port through replace.
    const other = join(fake.stateDir, "..", "other.gguf");
    await writeFile(other, "gguf");
    const second = await ensureLocalModelServer({
      enableGpu: false,
      env,
      modelPath: other,
      port,
      replace: true,
      stateDir: fake.stateDir,
    });
    expect(second.reused).toBe(false);
    expect(second.alias).toBe("other.gguf");

    // The recorded server is the new one.
    const pid = await recordedPid(fake.stateDir);
    expect(pid).toBeGreaterThan(0);
  });

  it("reuses the running server when replace is set but the model is the same", async () => {
    const fake = await fakeRuntime();
    cleanups.push(() => stopRecordedOf(fake.stateDir));
    const port = await freePort();
    const env = { ...process.env, LINGER_LLAMA_BIN: fake.bin };

    const first = await ensureLocalModelServer({
      enableGpu: false,
      env,
      modelPath: fake.modelPath,
      port,
      stateDir: fake.stateDir,
    });
    expect(first.reused).toBe(false);

    const again = await ensureLocalModelServer({
      enableGpu: false,
      env,
      modelPath: fake.modelPath,
      port,
      replace: true,
      stateDir: fake.stateDir,
    });
    expect(again.reused).toBe(true);
    expect(again.alias).toBe(first.alias);
  });
});
