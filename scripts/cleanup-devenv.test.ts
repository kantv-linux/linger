import { execFile, spawn } from "node:child_process";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { afterEach, describe, expect, it } from "vitest";

const execFileAsync = promisify(execFile);
const repositoryRoot = path.resolve(
  fileURLToPath(new URL("../", import.meta.url)),
);
const cleanupScript = path.join(repositoryRoot, "scripts/cleanup-devenv.sh");
const temporaryDirectories: string[] = [];

afterEach(async () => {
  await Promise.all(
    temporaryDirectories
      .splice(0)
      .map((directory) => rm(directory, { recursive: true, force: true })),
  );
});

async function fakeHome() {
  const home = await mkdtemp(path.join(os.tmpdir(), "linger-cleanup-test-"));
  temporaryDirectories.push(home);
  return home;
}

describe("cleanup-devenv", () => {
  it("removes this user's Linger state and the PostgreSQL cluster", async () => {
    const home = await fakeHome();
    // A workspace a Computer handed to an Agent seeds read-only Skill files.
    const skills = path.join(
      home,
      ".local/share/linger/computers/local-3000/state/workspace/.agents/skills/pdf",
    );
    await mkdir(skills, { recursive: true });
    await writeFile(path.join(skills, "SKILL.md"), "# pdf\n", { mode: 0o444 });
    await mkdir(path.join(home, ".local/pgsql/data"), { recursive: true });
    await mkdir(path.join(home, ".local/state/linger"), { recursive: true });
    await mkdir(path.join(home, ".local/bin"), { recursive: true });
    await writeFile(
      path.join(home, ".local/bin/linger-computer-local-3000"),
      "",
    );
    await writeFile(path.join(home, "kept.txt"), "not Linger\n");

    const { stdout } = await execFileAsync("bash", [cleanupScript, "--yes"], {
      env: { ...process.env, HOME: home },
    });

    expect(stdout).toContain("removed 4 entries");
    await expect(
      stat(path.join(home, ".local/share/linger")),
    ).rejects.toThrow();
    await expect(stat(path.join(home, ".local/pgsql"))).rejects.toThrow();
    await expect(
      stat(path.join(home, ".local/state/linger")),
    ).rejects.toThrow();
    await expect(
      stat(path.join(home, ".local/bin/linger-computer-local-3000")),
    ).rejects.toThrow();
    await expect(stat(path.join(home, "kept.txt"))).resolves.toBeTruthy();
  });

  it("says so when there is nothing to remove", async () => {
    const home = await fakeHome();
    const { stdout } = await execFileAsync("bash", [cleanupScript, "--yes"], {
      env: { ...process.env, HOME: home },
    });
    expect(stdout).toContain("nothing of Linger");
  });

  it("stops the stack before removing its state", async () => {
    const home = await fakeHome();
    const state = path.join(home, ".local/state/linger");
    await mkdir(state, { recursive: true });
    const stack = spawn("sleep", ["30"], { stdio: "ignore" });
    const exited = once(stack, "exit");
    await writeFile(path.join(state, "stack.pids"), `teamhub ${stack.pid}\n`);

    await execFileAsync("bash", [cleanupScript, "--yes"], {
      env: { ...process.env, HOME: home },
    });

    await exited;
    expect(() => process.kill(stack.pid!, 0)).toThrow();
    await expect(stat(state)).rejects.toThrow();
  });
});
