#!/usr/bin/env node
// Assembles the relocatable Node Services runtime for the kan-linux release
// tree: esbuild bundles beside the pruned production externals, the shape the
// official runtime ships (apps/desktop/scripts/build-native-runtime.mjs).
// Voice stays out: its bundles' native externals are not copied and the
// bundled voice workers are removed, so NODE_SERVICES_ROLES must not name
// `voice` (the release launcher enforces that).
import { spawnSync } from "node:child_process";
import { builtinModules } from "node:module";
import { cp, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { bundleNodeServices } from "../apps/desktop/scripts/bundle-node-services.mjs";
import {
  copyExternals,
  modelPackageGroup,
  OPTIONAL_IMPORTS,
} from "../apps/desktop/scripts/build-native-runtime.mjs";

const USAGE =
  "Usage: package-runtime.mjs <repo> <services-output-dir>\n" +
  "Assembles <services-output-dir>/{dist,prompts,package.json,node_modules}.";

const packageName = (specifier) =>
  specifier
    .split("/")
    .slice(0, specifier.startsWith("@") ? 2 : 1)
    .join("/");

function run(command, args, cwd) {
  const result = spawnSync(command, args, { cwd, stdio: "inherit" });
  if (result.error) throw result.error;
  if (result.status !== 0)
    throw new Error(
      `${command} ${args.join(" ")} failed (${result.signal ? `signal ${result.signal}` : `exit ${result.status}`})`,
    );
}

async function main() {
  const positional = process.argv.slice(2);
  if (positional.length !== 2) {
    console.error(USAGE);
    process.exit(2);
  }
  const repo = path.resolve(positional[0]);
  const output = path.resolve(positional[1]);

  await rm(output, { recursive: true, force: true });
  await mkdir(output, { recursive: true });

  const bundled = await bundleNodeServices(repo, output);
  await cp(
    path.join(repo, "apps/node-services/prompts"),
    path.join(output, "prompts"),
    {
      recursive: true,
    },
  );
  await writeFile(
    path.join(output, "package.json"),
    `${JSON.stringify({ name: "@linger/node-services", private: true, type: "module" }, null, 2)}\n`,
    "utf8",
  );

  const builtins = new Set(builtinModules);
  const roots = new Set();
  for (const specifier of bundled.imports) {
    const name = packageName(specifier);
    if (builtins.has(name) || OPTIONAL_IMPORTS.has(name)) continue;
    if (name === "@linger/voice-runtime" || name.startsWith("@livekit/"))
      continue;
    roots.add(name);
  }

  // Hoisted production install used only as the copy source for externals.
  const deployed = await mkdtemp(path.join(tmpdir(), "linger-deploy-"));
  try {
    run(
      "pnpm",
      [
        "--filter",
        "@linger/node-services",
        "deploy",
        "--config.inject-workspace-packages=true",
        "--config.node-linker=hoisted",
        "--prod",
        "--ignore-scripts",
        "--os=linux",
        "--cpu=x64",
        deployed,
      ],
      repo,
    );

    await copyExternals(
      deployed,
      output,
      [...roots].sort(),
      (name) =>
        name.startsWith("@livekit/") ||
        name === "@linger/voice-runtime" ||
        modelPackageGroup(name) !== undefined,
    );
  } finally {
    await rm(deployed, { recursive: true, force: true });
  }

  // The bundled voice workers live here; the voice role is not part of this
  // release, so nothing spawns them.
  await rm(path.join(output, "node_modules/@linger/voice-runtime"), {
    recursive: true,
    force: true,
  });

  console.log(`package-runtime: ${output}`);
  console.log(`package-runtime: bundles ${bundled.files.length} files`);
  console.log(
    `package-runtime: external roots ${[...roots].sort().join(", ") || "(none)"}`,
  );
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
