import { lstat } from "node:fs/promises";
import { parseDuKilobytes } from "./bytes.mjs";
import { run as defaultRun } from "./exec.mjs";
import { resolveRulePath } from "./guard.mjs";

/**
 * Inspect a target without following a final symlink. A genuinely absent
 * target is not an error; EACCES/EIO/ELOOP/etc. are unverifiable and must be
 * surfaced rather than reported as zero or missing.
 */
export async function inspectTarget(target, { fileSystem = { lstat } } = {}) {
  try {
    const info = await fileSystem.lstat(target);
    return { present: true, info };
  } catch (error) {
    if (error?.code === "ENOENT" || error?.code === "ENOTDIR") {
      return { present: false, info: null };
    }
    throw new Error(
      `could not inspect ${target}: ${error?.code ?? error?.message ?? "unknown error"}`
    );
  }
}

export async function pathExists(target) {
  return (await inspectTarget(target)).present;
}

/** Bytes used by one file or directory, or 0 when it is genuinely missing. */
export async function measureBytes(
  target,
  { runCmd = defaultRun, fileSystem = { lstat } } = {}
) {
  const state = await inspectTarget(target, { fileSystem });
  if (!state.present) {
    return 0;
  }
  const result = await runCmd("du", ["-sk", target]);
  if (!result.ok) {
    // A target can disappear between lstat and du. Only that case is zero;
    // any other du failure leaves size unverified and aborts the rule.
    const after = await inspectTarget(target, { fileSystem });
    if (!after.present) {
      return 0;
    }
    const detail = (result.stderr ?? "").trim();
    throw new Error(
      `could not measure ${target}: ${detail || `du exited ${result.code ?? "unknown"}`}`
    );
  }
  return parseDuKilobytes(result.stdout);
}

export function ruleTargets(home, rule) {
  return rule.paths.map((relPath) => ({
    relPath,
    absolute: resolveRulePath(home, relPath),
  }));
}

export async function measureRule(home, rule, { runCmd = defaultRun } = {}) {
  let total = 0;
  const parts = [];
  for (const target of ruleTargets(home, rule)) {
    const bytes = await measureBytes(target.absolute, { runCmd });
    if (bytes > 0) {
      parts.push({ ...target, bytes });
      total += bytes;
    }
  }
  return { totalBytes: total, parts };
}

/**
 * Whether the rule's owning app is running.
 *
 * `pgrep` exits 1 when nothing matches, which is a definite "no". Any other
 * failure (pgrep missing, timed out, permission denied) leaves the answer
 * unknown; treat that as running so a cleanup skips the cache instead of
 * guessing. The report surfaces such a rule as `appRunning: true`, which also
 * keeps it out of the app's "clean safe" set.
 */
export async function isAppRunning(app, { runCmd = defaultRun } = {}) {
  const result = await runCmd("pgrep", ["-f", `${app}.app/Contents/MacOS`]);
  if (!result.ok) {
    return result.code !== 1;
  }
  return result.stdout.trim() !== "";
}
