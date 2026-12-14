/**
 * Machine-side local model runtime: brings up the release tree's llama-server on a
 * .gguf the user names, so Settings › Models can wire the model source in one step.
 *
 * The launch settings are the ones kan-agent settled on (HLD §4.3): CPU-only by
 * default so a small or broken GPU still works, GPU/Vulkan offload opt-in, a bounded
 * context window instead of the model's full training context, and one readable
 * sentence when the server dies before becoming healthy.
 */

import { spawn } from "node:child_process";
import {
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { cpus, totalmem } from "node:os";
import { delimiter, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

/** The loopback endpoint the model source names. */
export const DEFAULT_LLM_PORT = 8125;

export const HEALTH_TIMEOUT_MS = 120_000;

/** Minimum totals for CPU-only inference; weaker boxes look broken at first token. */
export const MIN_CPU_INFERENCE_MEM_BYTES = 8 * 1024 * 1024 * 1024;
export const MIN_CPU_INFERENCE_CORES = 4;

/**
 * The launch settings. The context window is bounded rather than the model's
 * training context: the bundled gemma-4 reports 131072 and would size its KV
 * cache for it. `--reasoning-budget 128` is what keeps that window enough for
 * an answer — a thinking model otherwise spends the whole completion budget on
 * reasoning and the reply is cut. Thread count and the prompt batch are left to
 * the engine: pinning them here measured 35% slower prompt processing on a
 * 4.6k-token prompt (90 vs 139 tok/s), which is most of an Agent's first wait.
 */
export function serverArgs(model, port, options = {}) {
  const enableGpu = options.enableGpu === true;
  const alias = options.alias;
  return [
    "-ngl",
    enableGpu ? "99" : "0",
    // CPU-only must not touch a device at all: every buffer stays on the host.
    ...(enableGpu ? [] : ["--device", "none", "--no-op-offload"]),
    "--ctx-size",
    "16384",
    "--poll",
    "1000",
    "--no-warmup",
    "--load-mode",
    "none",
    "-fa",
    "on",
    "-np",
    "1",
    "--host",
    "127.0.0.1",
    "--port",
    String(port),
    "--jinja",
    "--reasoning-budget",
    "128",
    "--temp",
    "0.2",
    "--top-p",
    "0.9",
    "--cache-reuse",
    "256",
    ...(alias ? ["--alias", alias] : []),
    "-m",
    model,
  ];
}

/** Snapshot of CPU / memory / GPU as the OS reports them. */
export function readHostInfo() {
  const cpuList = cpus();
  return {
    cpuModel: cpuList[0]?.model.trim() || "unknown",
    cores: cpuList.length,
    flags: readCpuFlags(),
    memTotalBytes: totalmem(),
    gpus: readGpuNames(),
  };
}

/**
 * Whether this box can serve CPU-only inference without multi-minute first tokens.
 * AVX2 is the hard floor (the engine's always-on code needs it); AVX-512 is
 * optional and shown in the host line only.
 */
export function cpuInferenceBudget(info) {
  if (info.memTotalBytes < MIN_CPU_INFERENCE_MEM_BYTES) {
    return {
      ok: false,
      reason: `memory ${formatBytes(info.memTotalBytes)} is below ${formatBytes(MIN_CPU_INFERENCE_MEM_BYTES)}`,
    };
  }
  if (info.cores < MIN_CPU_INFERENCE_CORES) {
    return {
      ok: false,
      reason: `only ${info.cores} logical CPUs, need at least ${MIN_CPU_INFERENCE_CORES}`,
    };
  }
  if (info.flags.length > 0 && !info.flags.includes("avx2")) {
    return { ok: false, reason: "CPU lacks AVX2" };
  }
  return { ok: true };
}

/** One line per host fact, the way the old product printed them at startup. */
export function formatHostInfo(info) {
  const gpus = info.gpus.length > 0 ? info.gpus.join(", ") : "none";
  return [
    `host CPU: ${info.cpuModel} (${info.cores} logical CPUs)`,
    `host CPU SIMD: ${formatSimdSupport(info.flags)}`,
    `host memory: ${formatBytes(info.memTotalBytes)} total`,
    `host GPU: ${gpus}`,
  ].join("\n");
}

function formatSimdSupport(flags) {
  if (flags.length === 0) return "unknown (/proc/cpuinfo unavailable)";
  const has = (name) => flags.includes(name);
  return [
    `AVX2=${has("avx2") ? "yes" : "no"}`,
    `AVX-512=${has("avx512f") ? "yes" : "no"}`,
  ].join(" ");
}

export function formatBytes(bytes) {
  const gib = bytes / (1024 * 1024 * 1024);
  return `${gib % 1 === 0 ? gib : gib.toFixed(1)}GiB`;
}

function readCpuFlags() {
  try {
    const text = readFileSync("/proc/cpuinfo", "utf8");
    const line = text
      .split("\n")
      .find((l) => l.startsWith("flags") || l.startsWith("Features"));
    if (!line) return [];
    const parts = line.split(":");
    return (parts[1] ?? "").trim().split(/\s+/).filter(Boolean);
  } catch {
    return [];
  }
}

function readGpuNames() {
  try {
    return readdirSync("/sys/class/drm")
      .filter((n) => /^card\d+$/.test(n))
      .map((n) => gpuName(n))
      .filter((n) => n !== undefined);
  } catch {
    return [];
  }
}

function gpuName(card) {
  try {
    const uevent = readFileSync(`/sys/class/drm/${card}/device/uevent`, "utf8");
    const driver = /^DRIVER=(.+)$/m.exec(uevent)?.[1];
    const pci = /^PCI_ID=(.+)$/m.exec(uevent)?.[1];
    return [card, driver, pci].filter(Boolean).join(" ");
  } catch {
    return card;
  }
}

/**
 * Turn a dead llama-server into one concrete sentence. The exit code alone is a
 * dead end ("exited with code 1"); the log holds the actual reason.
 */
export function describeServerFailure(options) {
  const { logPath, signalCode, exitCode } = options;
  const log =
    logPath && existsSync(logPath) ? readFileSync(logPath, "utf8") : "";
  const tail = log.length > 4000 ? log.slice(-4000) : log;
  if (
    /ggml_vulkan:|ErrorOutOfDeviceMemory|failed to allocate Vulkan|Vulkan0 buffer/i.test(
      tail,
    )
  ) {
    return `Vulkan backend initialization failed (GPU unavailable or out of device memory); turn GPU off and try again${logPath ? `; see ${logPath}` : ""}`;
  }
  if (signalCode === "SIGILL") {
    return `llama-server was killed by SIGILL (this CPU lacks instructions the binary uses)${logPath ? `; see ${logPath}` : ""}`;
  }
  if (signalCode !== null) {
    return `llama-server was killed by ${signalCode} before becoming healthy${logPath ? `; see ${logPath}` : ""}`;
  }
  const reason = tail
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => /\b(E |error:|failed)/i.test(line))
    .pop();
  const logHint = logPath ? `; see ${logPath}` : "";
  if (reason) return `llama-server failed to start: ${reason}${logHint}`;
  return `llama-server exited with code ${exitCode} before becoming healthy${logHint}`;
}

/**
 * The model id a .gguf is served under: its file name as it is. The extension
 * stays so the name matches the file wherever the product shows it.
 */
export function modelAlias(modelPath) {
  const base = modelPath.split(/[\\/]/).pop() ?? "model.gguf";
  const stem = base.replace(/\.gguf$/i, "") || "model";
  const clean = stem.replace(/[^A-Za-z0-9._-]/g, "-").replace(/^-+|-+$/g, "");
  return `${clean || "model"}.gguf`;
}

/** The directory holding llama-server.log, llama-server.pid and llama-server.argv. */
export function statePaths(stateDir) {
  return {
    logPath: join(stateDir, "llama-server.log"),
    pidPath: join(stateDir, "llama-server.pid"),
    argvPath: join(stateDir, "llama-server.argv"),
    statePath: join(stateDir, "llama-server.state.json"),
  };
}

/** Where this installation keeps its runtime state (the stack's launcher agrees). */
export function resolveStateDir(env = process.env) {
  return (
    env.LINGER_STATE_DIR ??
    join(env.XDG_STATE_HOME ?? `${env.HOME ?? ""}/.local/state`, "linger")
  );
}

/**
 * The model recorded in this machine's local-model state: its path and launch
 * settings regardless of whether the file is present yet. A model on a volume
 * that mounts after the stack starts is recorded before it is reachable.
 */
export function recordedModel(stateDir) {
  const state = readJson(statePaths(stateDir).statePath);
  return state?.modelPath
    ? { modelPath: state.modelPath, enableGpu: state.enableGpu === true }
    : undefined;
}

/**
 * The .gguf the stack should serve at startup: an explicit LINGER_LLAMA_MODEL,
 * else the model Settings › Models last chose, else the single llm/*.gguf beside
 * the tree. No model is not an error — the stack runs and the product's model
 * flow supplies one later.
 */
export function resolveLaunchModel(stateDir, env = process.env) {
  const explicit = env.LINGER_LLAMA_MODEL;
  if (explicit) return isFile(explicit) ? explicit : undefined;
  const recorded = readJson(statePaths(stateDir).statePath)?.modelPath;
  if (typeof recorded === "string" && isFile(recorded)) return recorded;
  const dir = join(resolveTreeDir(), "llm");
  let names;
  try {
    names = readdirSync(dir)
      .filter((name) => name.endsWith(".gguf"))
      .sort();
  } catch {
    return undefined;
  }
  if (names.length !== 1) return undefined;
  const model = join(dir, names[0]);
  return isFile(model) ? model : undefined;
}

/**
 * Where the release tree keeps its llama-server: an explicit override, else
 * bin/ beside the web host (…/web/local-host.mjs → …/bin/llama-server).
 */
export function resolveTreeDir() {
  return resolve(dirname(fileURLToPath(import.meta.url)), "..");
}

export function llamaServerBinary(env = process.env) {
  if (env.LINGER_LLAMA_BIN) return resolve(env.LINGER_LLAMA_BIN);
  return join(resolveTreeDir(), "bin", "llama-server");
}

function readPid(pidPath) {
  try {
    const pid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);
    return Number.isInteger(pid) && pid > 0 ? pid : undefined;
  } catch {
    return undefined;
  }
}

function isAlive(pid) {
  if (pid === undefined) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function stopRecorded(pidPath) {
  const pid = readPid(pidPath);
  if (pid === undefined) return;
  try {
    // The server is its own process group (detached), so the group goes together.
    process.kill(-pid, "SIGTERM");
  } catch {
    try {
      process.kill(pid, "SIGTERM");
    } catch {
      // Already gone.
    }
  }
  try {
    unlinkSync(pidPath);
  } catch {
    // Already gone.
  }
}

/** Whether a llama-server answers /health on `origin`. */
export async function isHealthy(origin) {
  try {
    const response = await fetch(`${origin}/health`, {
      signal: AbortSignal.timeout(2000),
    });
    return response.ok;
  } catch {
    return false;
  }
}

/**
 * What a llama-server on `origin` is serving: the .gguf it loaded and the
 * context window it reports. `undefined` when it does not answer.
 */
export async function readServedModel(origin) {
  try {
    const response = await fetch(`${origin}/props`, {
      signal: AbortSignal.timeout(4000),
    });
    if (!response.ok) return undefined;
    const body = await response.json();
    const contextWindow = body?.default_generation_settings?.n_ctx;
    return {
      contextWindow:
        Number.isInteger(contextWindow) && contextWindow > 0
          ? contextWindow
          : undefined,
      modelPath:
        typeof body?.model_path === "string" ? body.model_path : undefined,
    };
  } catch {
    return undefined;
  }
}

/**
 * The served context window, read the way the Computer's BYOK probe reads it
 * (`meta.n_ctx` on a listed model) so the model source is wired to what the
 * endpoint really serves. `/props` is the fallback for builds that report it
 * only there.
 */
export async function readServedContext(origin) {
  try {
    const response = await fetch(`${origin}/v1/models`, {
      signal: AbortSignal.timeout(4000),
    });
    if (response.ok) {
      const body = await response.json();
      const rows = Array.isArray(body?.data) ? body.data : [];
      for (const row of rows) {
        const value = row?.meta?.n_ctx;
        if (Number.isInteger(value) && value > 0) return value;
      }
    }
  } catch {
    // Fall through to /props.
  }
  return (await readServedModel(origin))?.contextWindow;
}

function sleep(ms) {
  return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

/**
 * Make sure a healthy llama-server serves `modelPath` and report its endpoint.
 * The stack's launcher and the Settings entry both call this: when one is
 * already bringing this model up, the other waits for it instead of fighting it
 * for the port, and a loser never stops the server that won. `replace` stops
 * this runtime's own recorded server so a different .gguf can take the port —
 * what Settings › Models does when the user names a new file.
 */
export async function ensureLocalModelServer(options) {
  const {
    modelPath,
    enableGpu = false,
    env = process.env,
    stateDir,
    replace = false,
    port = Number(env.LINGER_LLAMA_PORT ?? DEFAULT_LLM_PORT),
  } = options;
  if (!stateDir) throw new Error("stateDir is required");
  const serverPath = llamaServerBinary(env);
  if (!isFile(serverPath)) {
    throw new Error(
      `llama-server not found at ${serverPath}; the release tree must carry it in bin/`,
    );
  }
  if (!isFile(modelPath)) {
    throw new Error(`${modelPath} is not a .gguf model file`);
  }

  const { logPath, pidPath, argvPath, statePath } = statePaths(stateDir);
  mkdirSync(stateDir, { recursive: true });
  const origin = `http://127.0.0.1:${port}`;
  const alias = modelAlias(modelPath);

  // Something is already answering on this port: either the model wanted is
  // up (done) or another model is (not this call's to replace — say so).
  let already;
  try {
    already = await describeServedOrigin(origin, modelPath);
  } catch (error) {
    if (!replace) throw error;
    // A different .gguf is served: stop this runtime's own server so the new
    // model can take the port. A foreign process (no recorded pid) is left
    // alone — the spawn below will fail to bind and say so.
    stopRecorded(pidPath);
    for (let i = 0; i < 20 && (await isHealthy(origin)); i += 1) {
      await sleep(250);
    }
    already = undefined;
  }
  if (already) {
    return served(origin, alias, modelPath, port, {
      contextWindow: already.contextWindow,
      reused: true,
    });
  }

  const previous = readJson(statePath);
  const recorded = readPid(pidPath);
  const sameWish =
    previous?.modelPath === modelPath &&
    previous?.enableGpu === enableGpu &&
    previous?.port === port;

  if (sameWish && isAlive(recorded)) {
    // The other starter may still be loading this same model. Waiting for it
    // is what keeps two calls from spawning two servers for one port.
    const loading = await waitForServed(origin, modelPath);
    if (loading) {
      return served(origin, alias, modelPath, port, {
        contextWindow: loading.contextWindow,
        reused: true,
      });
    }
    stopRecorded(pidPath);
  } else if (isAlive(recorded)) {
    stopRecorded(pidPath);
  }

  const args = serverArgs(modelPath, port, { enableGpu, alias });
  // One arg per line so the stack's launcher can replay the exact same start.
  writeFileSync(argvPath, `${args.join("\n")}\n`, "utf8");
  writeFileSync(
    statePath,
    `${JSON.stringify({ modelPath, enableGpu, alias, port }, null, 2)}\n`,
    "utf8",
  );

  const logFd = openSync(logPath, "a");
  let child;
  try {
    child = spawn(serverPath, args, {
      env: {
        ...env,
        // The runtime tree is self-contained: binaries and their non-system .so
        // sit flat together. CPU-only additionally keeps every buffer on the
        // host so a bad GPU driver cannot get in the way.
        LD_LIBRARY_PATH: [dirname(serverPath), env.LD_LIBRARY_PATH]
          .filter(Boolean)
          .join(delimiter),
        ...(enableGpu ? { GGML_VK_ALLOW_SYSMEM_FALLBACK: "1" } : {}),
      },
      stdio: ["ignore", "ignore", logFd],
      detached: true,
    });
  } finally {
    closeSync(logFd);
  }
  // Record this process only when nothing live is recorded: a racer must not
  // overwrite the pid of the server that won the port.
  if (!isAlive(readPid(pidPath))) {
    writeFileSync(pidPath, `${child.pid}\n`, "utf8");
  }

  const deadline = Date.now() + HEALTH_TIMEOUT_MS;
  try {
    while (Date.now() < deadline) {
      if (child.signalCode !== null || child.exitCode !== null) {
        // Another starter won the port while this one was spawning; the model
        // being up is the outcome both asked for.
        const winner = await describeServedOrigin(origin, modelPath);
        if (winner) {
          return served(origin, alias, modelPath, port, {
            contextWindow: winner.contextWindow,
            reused: true,
          });
        }
        throw new Error(
          describeServerFailure({
            logPath,
            signalCode: child.signalCode,
            exitCode: child.exitCode,
          }),
        );
      }
      const ready = await describeServedOrigin(origin, modelPath);
      if (ready) {
        child.unref();
        return served(origin, alias, modelPath, port, {
          contextWindow: ready.contextWindow,
          reused: false,
        });
      }
      await sleep(500);
    }
    throw new Error(
      `llama-server did not become healthy within ${HEALTH_TIMEOUT_MS / 1000}s at ${origin}; see ${logPath}`,
    );
  } catch (error) {
    // Only this call's own process and its own pid entry: a losing racer must
    // not stop the server that won the port or its record of it.
    stopChild(child);
    if (child && readPid(pidPath) === child.pid) {
      try {
        unlinkSync(pidPath);
      } catch {
        // Already gone.
      }
    }
    throw error;
  }
}

async function served(origin, alias, modelPath, port, options) {
  return {
    alias,
    baseUrl: origin,
    contextWindow:
      options.contextWindow ?? (await readServedContext(origin)) ?? undefined,
    modelPath,
    port,
    reused: options.reused,
  };
}

async function waitForServed(origin, modelPath, timeoutMs = HEALTH_TIMEOUT_MS) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const serving = await describeServedOrigin(origin, modelPath);
    if (serving) return serving;
    await sleep(500);
  }
  return undefined;
}

/**
 * The server already on `origin`, when it serves the model asked for. A
 * different model on that port is not a substitute: say so instead of wiring
 * the model source at the wrong file.
 */
async function describeServedOrigin(origin, modelPath) {
  if (!(await isHealthy(origin))) return undefined;
  const servedModel = await readServedModel(origin);
  const servedFile = servedModel?.modelPath?.split(/[\\/]/).pop();
  const wantedFile = modelPath.split(/[\\/]/).pop();
  if (servedFile && servedFile !== wantedFile) {
    throw new Error(
      `${origin} is already serving ${servedModel.modelPath}, not ${modelPath}`,
    );
  }
  return { contextWindow: servedModel?.contextWindow };
}

function stopChild(child) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  try {
    // The server is its own process group (detached), so the group goes together.
    process.kill(-child.pid, "SIGTERM");
  } catch {
    try {
      child.kill("SIGTERM");
    } catch {
      // Already gone.
    }
  }
}

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return undefined;
  }
}

function isFile(path) {
  try {
    return statSync(path).isFile();
  } catch {
    return false;
  }
}

/**
 * `local-model-host-cli.mjs ensure` — how the stack's launcher starts llama-server
 * at boot with the same settings Settings › Models uses. Kept out of this
 * module's import side effects so bundling it into the web host is inert.
 */
export async function runEnsureCli(argv = process.argv, env = process.env) {
  const stateDir = resolveStateDir(env);
  const modelPath = resolveLaunchModel(stateDir, env);
  if (!modelPath) {
    process.stdout.write(
      "[linger] no local model (a model chosen in Settings, llm/*.gguf or LINGER_LLAMA_MODEL); llama-server not started\n",
    );
    return 0;
  }
  const recorded = readJson(statePaths(stateDir).statePath);
  const enableGpu = argv.includes("--gpu") || recorded?.enableGpu === true;
  try {
    const served = await ensureLocalModelServer({
      enableGpu,
      modelPath,
      stateDir,
    });
    process.stdout.write(
      `[linger] llama-server serving ${served.modelPath} on ${served.baseUrl} (${enableGpu ? "GPU" : "CPU"})\n`,
    );
    return 0;
  } catch (error) {
    process.stderr.write(
      `[linger] ${error instanceof Error ? error.message : String(error)}\n`,
    );
    return 1;
  }
}
