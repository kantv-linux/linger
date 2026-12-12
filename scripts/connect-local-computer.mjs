#!/usr/bin/env node
// Installs, pairs, and starts this machine's Local Computer daemon for the
// stack at WEB_PUBLIC_ORIGIN, so a first run lands the user in the product
// with the computer connected instead of onboarding's install and login
// steps. Idempotent: an already-paired computer is only started again.
//
// Signs in with the owner account this stack's launcher wrote to
// LINGER_STATE_DIR/local-owner.json, never printing its password.
import { createHash, randomBytes } from "node:crypto";
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { homedir, hostname } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

// WEB_PUBLIC_ORIGIN is the address TeamHub serves the Web UI from, which is
// what the installed Computer records as its web origin; LINGER_WEB_URL is the
// installer's own name for it.
const webOrigin = (
  process.env.WEB_PUBLIC_ORIGIN ||
  process.env.LINGER_WEB_URL ||
  "http://localhost:3000"
).replace(/\/+$/u, "");
const teamhub = (
  process.env.TEAMHUB_BASE_URL || "http://127.0.0.1:8080"
).replace(/\/+$/u, "");
const stateDir =
  process.env.LINGER_STATE_DIR ||
  path.join(
    process.env.XDG_STATE_HOME || path.join(homedir(), ".local/state"),
    "linger",
  );
const binDir =
  process.env.LINGER_COMPUTER_BIN_DIR || path.join(homedir(), ".local/bin");
const treeDir = path.dirname(fileURLToPath(import.meta.url));
const releaseDir = path.join(treeDir, "computer-release");

log(`web origin ${webOrigin}`);
let cli = findCli();
if (!cli) {
  install();
  cli = findCli();
  if (!cli) {
    fail(
      "no Local Computer installation recorded for this web origin after install",
    );
  }
}
if (isPaired(cli)) {
  log(`${cli.name} is already paired; starting it`);
} else {
  await pair(cli);
}
startDaemon(cli);

function log(message) {
  process.stdout.write(`[connect-local-computer] ${message}\n`);
}

function fail(message) {
  process.stderr.write(`[connect-local-computer] ${message}\n`);
  process.exitCode = 1;
  throw new Error(message);
}

// install runs the release tree's installer, which computes the
// environment's own name and records the web origin beside the bundle.
function install() {
  const release = readRelease();
  const target = release.targets[releaseTarget()];
  if (!target?.app?.file || !target?.deps?.file) {
    fail(
      `computer-release/release.json carries no ${releaseTarget()} release; rebuild the package`,
    );
  }
  const files = path.join(releaseDir, "files");
  log(`installing the Local Computer from ${releaseDir}`);
  const script = path.join(releaseDir, "linger-computer.sh");
  const result = spawnSync("bash", [script], {
    stdio: ["ignore", "inherit", "inherit"],
    env: {
      ...process.env,
      LINGER_WEB_URL: webOrigin,
      LINGER_COMPUTER_BIN_DIR: binDir,
      LINGER_COMPUTER_APP_ARCHIVE: path.join(files, target.app.file),
      LINGER_COMPUTER_APP_SHA256: target.app.sha256,
      LINGER_COMPUTER_DEPS_ARCHIVE: path.join(files, target.deps.file),
      LINGER_COMPUTER_DEPS_SHA256: target.deps.sha256,
      LINGER_COMPUTER_DEPS_SIZE: String(target.deps.size),
    },
  });
  if (result.status !== 0) {
    fail(`the Local Computer installer failed (exit ${result.status})`);
  }
}

function readRelease() {
  try {
    return JSON.parse(
      readFileSync(path.join(releaseDir, "release.json"), "utf8"),
    );
  } catch {
    fail(`no Computer release at ${releaseDir}; rebuild the package`);
  }
}

function releaseTarget() {
  const platform = { linux: "linux", darwin: "darwin", win32: "win32" }[
    process.platform
  ];
  const arch = { x64: "x64", arm64: "arm64" }[process.arch];
  if (!platform || !arch) {
    fail(`no Computer release target for ${process.platform}/${process.arch}`);
  }
  return `${platform}-${arch}`;
}

// findCli finds the installation this web origin recorded, rather than
// guessing the installer's name: a bin entry alone could belong to another
// stack on this machine.
function findCli() {
  const root = path.join(homedir(), ".local/share/linger/computers");
  let entries;
  try {
    entries = readdirSync(root, { withFileTypes: true });
  } catch {
    return null;
  }
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const dir = path.join(root, entry.name);
    let recorded;
    try {
      recorded = readFileSync(path.join(dir, "web-origin"), "utf8").trim();
    } catch {
      continue;
    }
    if (recorded !== webOrigin) continue;
    const name = `linger-computer-${entry.name}`;
    const full = path.join(binDir, name);
    if (existsSync(full)) return { name, path: full, dir };
  }
  return null;
}

function isPaired(cli) {
  const configPath =
    process.env.LINGER_COMPUTER_CONFIG || path.join(cli.dir, "config.json");
  try {
    const config = JSON.parse(readFileSync(configPath, "utf8"));
    return typeof config.runner_id === "string" && config.runner_id.length > 0;
  } catch {
    return false;
  }
}

async function pair(cli) {
  const owner = readOwner();
  const session = await request("POST", "/v0/auth/login", {
    body: { identifier: owner.owner_email, password: owner.owner_password },
    action: "Sign in as the local owner",
  });
  const cookie = session.response.headers
    .getSetCookie()
    .map((value) => value.split(";")[0])
    .join("; ");
  try {
    const tenant = tenantId(session.body);
    const verifier = randomBytes(32).toString("base64url");
    const displayName = hostname().slice(0, 120);
    const authorization = await request(
      "POST",
      `/v0/tenants/${encodeURIComponent(tenant)}/local-computer-enrollments`,
      {
        cookie,
        body: {
          display_name: displayName,
          redirect_uri: "http://127.0.0.1:9/callback",
          code_challenge: createHash("sha256")
            .update(verifier)
            .digest("base64url"),
        },
        action: "Create the Local Computer enrollment",
      },
    );
    const value = authorization.body;
    const token = {
      origin: webOrigin,
      display_name: displayName,
      enrollment_id: value.enrollment_id,
      computer_id: value.computer_id,
      tenant_id: tenant,
      authorization_code: value.authorization_code,
      code_verifier: verifier,
      expires_at: value.expires_at,
    };
    log(`pairing ${cli.name} with Computer ${value.computer_id}`);
    const result = spawnSync(cli.path, ["login", "--token-stdin"], {
      input: `linger-connect-v1.${Buffer.from(JSON.stringify(token)).toString("base64url")}\n`,
      stdio: ["pipe", "inherit", "inherit"],
    });
    if (result.status !== 0) {
      fail(`${cli.name} login failed (exit ${result.status})`);
    }
  } finally {
    await fetch(`${teamhub}/v0/auth/logout`, {
      method: "POST",
      headers: { cookie },
    }).catch(() => undefined);
  }
}

function tenantId(session) {
  const actors = (session.identity?.actors ?? []).filter(
    (actor) => actor.kind === "human",
  );
  if (actors.length !== 1) {
    fail(
      `the local owner must belong to exactly one workspace; it belongs to ${actors.length}`,
    );
  }
  return actors[0].tenant_id;
}

function readOwner() {
  const file = path.join(stateDir, "local-owner.json");
  try {
    return JSON.parse(readFileSync(file, "utf8"));
  } catch {
    fail(`no local owner account at ${file}; start the stack first`);
  }
}

function startDaemon(cli) {
  // `daemon start` refuses to start a second daemon, so a login that already
  // started one, or a rerun over a live daemon, must not count as a failure.
  if (daemonRunning(cli)) {
    log(`${cli.name} is already running`);
    return;
  }
  log(`starting ${cli.name}`);
  const result = spawnSync(cli.path, ["daemon", "start"], {
    stdio: ["ignore", "inherit", "inherit"],
  });
  if (result.status !== 0) {
    fail(`${cli.name} daemon start failed (exit ${result.status})`);
  }
}

// `daemon status` always exits 0 — it reports, it does not judge — so
// liveness comes from its structured state field.
function daemonRunning(cli) {
  const result = spawnSync(cli.path, ["daemon", "status", "--json"], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  });
  if (result.status !== 0) {
    return false;
  }
  try {
    return JSON.parse(result.stdout).daemon?.state === "running";
  } catch {
    return false;
  }
}

async function request(method, route, options) {
  let response;
  try {
    response = await fetch(`${teamhub}${route}`, {
      method,
      redirect: "error",
      signal: AbortSignal.timeout(30_000),
      headers: {
        accept: "application/json",
        "content-type": "application/json",
        ...(options.cookie ? { cookie: options.cookie } : {}),
      },
      body: JSON.stringify(options.body),
    });
  } catch (error) {
    fail(
      `${options.action} failed: TeamHub is unreachable at ${teamhub} (${error instanceof Error ? error.message : "network error"})`,
    );
  }
  if (response.ok) return { response, body: await response.json() };
  const code = await response
    .json()
    .then((body) => body?.error?.code)
    .catch(() => undefined);
  fail(
    `${options.action} failed: TeamHub answered ${response.status}${code ? ` ${code}` : ""}`,
  );
}
