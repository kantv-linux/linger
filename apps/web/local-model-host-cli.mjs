#!/usr/bin/env node
/**
 * The stack launcher's entry for the local model runtime:
 * `node local-model-host-cli.mjs ensure` brings llama-server up on the model
 * Settings › Models chose (or LINGER_LLAMA_MODEL, or the single llm/*.gguf).
 * A separate file so bundling the runtime module into the web host has no side
 * effects at import time.
 */

import { runEnsureCli } from "./local-model-host.mjs";

process.exitCode = await runEnsureCli(process.argv.slice(2));
