import test from "node:test";
import assert from "node:assert/strict";
import {
  lstat,
  mkdir,
  mkdtemp,
  rm,
  stat,
  symlink,
  utimes,
  writeFile,
} from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { main } from "../src/cli.mjs";
import { clean } from "../src/clean.mjs";
import { buildReport } from "../src/report.mjs";

const DAY_MS = 86_400_000;

const rule = (overrides = {}) => ({
  id: "test-cache",
  title: "test cache",
  kind: "delete",
  paths: ["Library/Caches/test-cache"],
  risk: "rebuild",
  ...overrides,
});

const installerRule = (overrides = {}) => ({
  id: "stale-installers",
  title: "Old installers",
  kind: "installers",
  paths: ["Downloads"],
  extensions: [".dmg"],
  days: 30,
  optIn: true,
  risk: "user-files",
  ...overrides,
});

async function makeHome() {
  return mkdtemp(path.join(os.tmpdir(), "mk-cleanup-guarantee-"));
}

async function exists(target) {
  try {
    await stat(target);
    return true;
  } catch {
    return false;
  }
}

async function seed(home, relative, bytes = 2048) {
  const target = path.join(home, relative);
  await mkdir(target, { recursive: true });
  await writeFile(path.join(target, "blob.bin"), Buffer.alloc(bytes));
  return target;
}

async function oldInstaller(directory, name = "old.dmg", bytes = 2048) {
  await mkdir(directory, { recursive: true });
  const target = path.join(directory, name);
  await writeFile(target, Buffer.alloc(bytes));
  const old = new Date(Date.now() - 40 * DAY_MS);
  await utimes(target, old, old);
  return target;
}

function recorder() {
  const calls = [];
  return {
    calls,
    remove: async (target, options) => calls.push({ target, options }),
  };
}

async function cliJSON(argv, home) {
  const output = [];
  const options = {
    platform: "darwin",
    out: (line) => output.push(line),
  };
  // Omit home when the test is exercising MK_HOME itself; main reads the env.
  if (home !== undefined) {
    options.home = home;
  }
  const code = await main(argv, options);
  assert.equal(code, 0);
  return JSON.parse(output.join("\n"));
}

test("normal CLI preview and clean stay in the selected home, not tool config", async () => {
  const selected = await makeHome();
  const toolCache = await makeHome();
  const sentinel = path.join(toolCache, "config-selected-sentinel.bin");
  await writeFile(sentinel, Buffer.alloc(64));
  const target = await seed(selected, ".npm/_cacache");
  const previous = {
    MK_HOME: process.env.MK_HOME,
    NPM_CONFIG_CACHE: process.env.NPM_CONFIG_CACHE,
  };
  process.env.MK_HOME = selected;
  process.env.NPM_CONFIG_CACHE = toolCache;
  try {
    // No explicit home: main must honor MK_HOME (selected) rather than the
    // process home or the tool cache selected by NPM_CONFIG_CACHE.
    const preview = await cliJSON(["--json", "clean", "--only", "npm-cache"]);
    assert.equal(preview.results[0].status, "would-remove");
    assert.ok(preview.results[0].bytes > 0);
    assert.equal(await exists(target), true);
    assert.equal(await exists(sentinel), true);

    const cleaned = await cliJSON([
      "clean",
      "--yes",
      "--json",
      "--only",
      "npm-cache",
    ]);
    assert.equal(cleaned.results[0].status, "removed");
    assert.equal(await exists(target), false);
    assert.equal(await exists(sentinel), true);
  } finally {
    if (previous.MK_HOME === undefined) delete process.env.MK_HOME;
    else process.env.MK_HOME = previous.MK_HOME;
    if (previous.NPM_CONFIG_CACHE === undefined) delete process.env.NPM_CONFIG_CACHE;
    else process.env.NPM_CONFIG_CACHE = previous.NPM_CONFIG_CACHE;
    await rm(selected, { recursive: true, force: true });
    await rm(toolCache, { recursive: true, force: true });
  }
});

test("normal CLI installer cleanup removes only eligible files", async () => {
  const home = await makeHome();
  try {
    const downloads = path.join(home, "Downloads");
    const old = await oldInstaller(downloads);
    const fresh = path.join(downloads, "fresh.zip");
    await writeFile(fresh, Buffer.alloc(32));

    const result = await cliJSON(
      [
        "clean",
        "--yes",
        "--json",
        "--include-opt-in",
        "--only",
        "stale-installers",
      ],
      home
    );
    assert.equal(result.results[0].status, "removed");
    assert.equal(await exists(old), false);
    assert.equal(await exists(fresh), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("report exposes an unverifiable target as a row error", async () => {
  const home = await makeHome();
  try {
    await seed(home, "Library/Caches/report");
    const report = await buildReport({
      home,
      rules: [rule({ paths: ["Library/Caches/report"] })],
      system: {
        diskInfo: async () => null,
        memoryInfo: async () => null,
      },
      runCmd: async (command) => {
        if (command === "du") {
          return {
            ok: false,
            code: 1,
            stdout: "",
            stderr: "permission denied",
          };
        }
        return { ok: true, code: 0, stdout: "", stderr: "" };
      },
    });

    assert.match(report.rows[0].error, /permission denied/);
    assert.equal(report.rows[0].bytes, 0);
    assert.equal(report.rows.length, 1);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("an unverifiable target aborts its rule before any sibling removal", async () => {
  const home = await makeHome();
  try {
    const good = await seed(home, "Library/Caches/good");
    const bad = path.join(home, "Library/Caches/bad");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [rule({ paths: ["Library/Caches/good", "Library/Caches/bad"] })],
      dryRun: false,
      inspectTarget: async (target) => {
        if (target === bad) throw new Error("EACCES: permission denied");
        return { present: true };
      },
      measure: async () => 1,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /bad/);
    assert.equal(calls.length, 0);
    assert.equal(await exists(good), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("a command rule never runs when a later target is unverifiable", async () => {
  const home = await makeHome();
  try {
    const good = await seed(home, "Library/Caches/good");
    const bad = path.join(home, "Library/Caches/bad");
    const calls = [];
    const { calls: removeCalls, remove } = recorder();
    const result = await clean({
      home,
      rules: [
        rule({
          kind: "command",
          command: ["should-not-run"],
          paths: ["Library/Caches/good", "Library/Caches/bad"],
        }),
      ],
      dryRun: false,
      inspectTarget: async (target) => {
        if (target === bad) throw new Error("EACCES: cannot inspect");
        return { present: true };
      },
      measure: async () => 1,
      runCmd: async (command, args) => {
        calls.push([command, ...(args ?? [])].join(" "));
        return { ok: true, code: 0, stdout: "", stderr: "" };
      },
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.equal(calls.length, 0);
    assert.equal(removeCalls.length, 0);
    assert.equal(await exists(good), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("an unverifiable only target does not remove anything", async () => {
  const home = await makeHome();
  try {
    const bad = path.join(home, "Library/Caches/bad");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [rule({ paths: ["Library/Caches/bad"] })],
      dryRun: false,
      inspectTarget: async () => {
        throw new Error("EIO: input/output error");
      },
      measure: async () => 1,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /bad/);
    assert.equal(calls.length, 0);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("a target that becomes unverifiable at the removal recheck is untouched", async () => {
  const home = await makeHome();
  try {
    const target = await seed(home, "Library/Caches/recheck");
    const { calls, remove } = recorder();
    let inspections = 0;
    const result = await clean({
      home,
      rules: [rule({ paths: ["Library/Caches/recheck"] })],
      dryRun: false,
      inspectTarget: async () => {
        inspections += 1;
        if (inspections === 2) {
          throw new Error("EACCES: lookup failed before removal");
        }
        return { present: true };
      },
      measure: async () => 1,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /recheck|removal|EACCES/);
    assert.equal(calls.length, 0);
    assert.equal(await exists(target), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("a measurement failure is a rule error, not zero bytes", async () => {
  const home = await makeHome();
  try {
    const target = await seed(home, "Library/Caches/measure");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [rule({ paths: ["Library/Caches/measure"] })],
      dryRun: false,
      inspectTarget: async () => ({ present: true }),
      measure: async () => {
        throw new Error("EACCES: du could not read the target");
      },
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /du could not read/);
    assert.equal(calls.length, 0);
    assert.equal(await exists(target), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("unverifiable metadata is checked before opt-in and app early exits", async () => {
  const home = await makeHome();
  try {
    const target = await seed(home, "Library/Caches/early");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [rule({ paths: ["Library/Caches/early"], optIn: true, app: "SomeApp" })],
      dryRun: false,
      includeOptIn: false,
      inspectTarget: async () => {
        throw new Error("EPERM: cannot inspect");
      },
      measure: async () => 1,
      appRunning: async () => false,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /EPERM/);
    assert.equal(calls.length, 0);
    assert.equal(await exists(target), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("one unverifiable rule does not stop an unrelated rule", async () => {
  const home = await makeHome();
  try {
    const good = await seed(home, "Library/Caches/good");
    const bad = path.join(home, "Library/Caches/bad");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [
        rule({ id: "bad", paths: ["Library/Caches/bad"] }),
        rule({ id: "good", paths: ["Library/Caches/good"] }),
      ],
      dryRun: false,
      inspectTarget: async (target) => {
        if (target === bad) throw new Error("EACCES: cannot inspect");
        return { present: true };
      },
      measure: async () => 1,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.equal(result.results[1].status, "removed");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].target, good);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("installer discovery stays top-level only", async () => {
  const home = await makeHome();
  try {
    const nested = path.join(home, "Downloads", "nested");
    await mkdir(nested, { recursive: true });
    const hidden = path.join(nested, "deep.dmg");
    await writeFile(hidden, Buffer.alloc(32));
    const old = new Date(Date.now() - 40 * DAY_MS);
    await utimes(hidden, old, old);

    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      remove,
    });

    assert.equal(result.results[0].status, "missing");
    assert.equal(calls.length, 0);
    assert.equal(await exists(hidden), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("an eligible regular installer is removed", async () => {
  const home = await makeHome();
  try {
    const old = await oldInstaller(path.join(home, "Downloads"));
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      remove,
    });

    assert.equal(result.results[0].status, "removed");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].target, old);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("a redirected installer directory is refused even in preview", async () => {
  const home = await makeHome();
  const outside = await makeHome();
  try {
    const old = await oldInstaller(outside);
    await symlink(outside, path.join(home, "Downloads"), "dir");
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: true,
      includeOptIn: true,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /escapes home|outside/);
    assert.equal(await exists(old), true);
  } finally {
    await rm(home, { recursive: true, force: true });
    await rm(outside, { recursive: true, force: true });
  }
});

test("a zero-byte eligible installer is still removed", async () => {
  const home = await makeHome();
  try {
    const downloads = path.join(home, "Downloads");
    await mkdir(downloads, { recursive: true });
    const empty = path.join(downloads, "empty.dmg");
    await writeFile(empty, Buffer.alloc(0));
    const old = new Date(Date.now() - 40 * DAY_MS);
    await utimes(empty, old, old);
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      remove,
    });

    assert.equal(result.results[0].status, "removed");
    assert.equal(result.results[0].bytes, 0);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].target, empty);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("a same-size replacement after discovery is not removed", async () => {
  const home = await makeHome();
  try {
    const old = await oldInstaller(path.join(home, "Downloads"));
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      beforeRemove: async (target) => {
        const before = await lstat(target);
        await rm(target, { force: true });
        await writeFile(target, Buffer.alloc(before.size));
        await utimes(target, before.atime, before.mtime);
      },
      remove,
    });

    assert.equal(calls.length, 0);
    assert.equal(await exists(old), true);
    assert.equal(result.results[0].status, "missing");
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("a final installer symlink created after discovery survives", async () => {
  const home = await makeHome();
  try {
    const old = await oldInstaller(path.join(home, "Downloads"));
    const sentinel = path.join(home, "sentinel.bin");
    await writeFile(sentinel, Buffer.alloc(16));
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      beforeRemove: async (target) => {
        await rm(target, { force: true });
        await symlink(sentinel, target);
      },
      remove,
    });

    assert.equal(calls.length, 0);
    assert.equal((await lstat(old)).isSymbolicLink(), true);
    assert.equal(await exists(old), true);
    assert.equal(await exists(sentinel), true);
    assert.equal(result.results[0].status, "missing");
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("an installer changed after discovery is not removed", async () => {
  const home = await makeHome();
  try {
    const old = await oldInstaller(path.join(home, "Downloads"));
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      beforeRemove: async (target) => {
        await writeFile(target, Buffer.alloc(8192));
        const now = new Date();
        await utimes(target, now, now);
      },
      remove,
    });

    assert.equal(calls.length, 0);
    assert.equal(await exists(old), true);
    assert.equal(result.results[0].status, "missing");
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test("installer parent redirection outside home is refused before removal", async () => {
  const home = await makeHome();
  const outside = await makeHome();
  try {
    const old = await oldInstaller(outside);
    await symlink(outside, path.join(home, "Downloads"), "dir");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /escapes home|outside/);
    assert.equal(calls.length, 0);
    assert.equal(await exists(old), true);
  } finally {
    await rm(home, { recursive: true, force: true });
    await rm(outside, { recursive: true, force: true });
  }
});

test("installer parent redirection into protected Library is refused", async () => {
  const home = await makeHome();
  try {
    const protectedDir = path.join(home, "Library", "Containers", "secret");
    const old = await oldInstaller(protectedDir);
    await symlink(protectedDir, path.join(home, "Downloads"), "dir");
    const { calls, remove } = recorder();
    const result = await clean({
      home,
      rules: [installerRule()],
      dryRun: false,
      includeOptIn: true,
      remove,
    });

    assert.equal(result.results[0].status, "error");
    assert.match(result.results[0].error, /protected/);
    assert.equal(calls.length, 0);
    assert.equal(await exists(old), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});
