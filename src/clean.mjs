import { rm } from "node:fs/promises";
import path from "node:path";
import { run as defaultRun } from "./exec.mjs";
import { assertDeletable } from "./guard.mjs";
import { findInstallers } from "./installers.mjs";
import { JSON_SCHEMA_VERSION } from "./schema.mjs";
import {
  inspectTarget as defaultInspectTarget,
  isAppRunning,
  measureBytes,
  ruleTargets,
} from "./targets.mjs";

const REMOVE_OPTIONS = { recursive: true, force: true, maxRetries: 2 };
const DAY_MS = 86_400_000;

function contextualError(action, target, error) {
  const message = error?.message ?? String(error);
  if (message.includes(target)) {
    return error;
  }
  return new Error(`could not ${action} ${target}: ${message}`);
}

async function inspectWithContext(inspectTarget, target) {
  try {
    return await inspectTarget(target);
  } catch (error) {
    throw contextualError("inspect", target, error);
  }
}

async function measureWithContext(measure, target, runCmd) {
  try {
    return await measure(target, { runCmd });
  } catch (error) {
    throw contextualError("measure", target, error);
  }
}

async function sumTargets(targets, measure, runCmd) {
  let total = 0;
  for (const target of targets) {
    total += await measureWithContext(measure, target.absolute, runCmd);
  }
  return total;
}

function installerEligible(rule, file, info, now) {
  if (!info?.isFile() || info.isSymbolicLink()) {
    return false;
  }
  const extensions = (rule.extensions ?? []).map((value) => value.toLowerCase());
  const extension = path.extname(file.absolute).toLowerCase();
  if (!extensions.includes(extension)) {
    return false;
  }
  // Discovery captured these; a changed entry must not be removed using stale
  // eligibility (age/size/type) from the scan.
  if (
    info.size !== file.bytes ||
    info.mtimeMs !== file.mtimeMs ||
    info.ctimeMs !== file.ctimeMs ||
    (file.dev !== undefined && info.dev !== file.dev) ||
    (file.ino !== undefined && info.ino !== file.ino)
  ) {
    return false;
  }
  const ageMs = now.getTime() - info.mtimeMs;
  return ageMs >= (rule.days ?? 30) * DAY_MS;
}

/**
 * Apply rules. Dry-run unless the caller explicitly opts in.
 *
 * Every rule is evaluated independently: a running app skips its cache, an
 * opt-in rule stays out until included, and a failure on one rule never stops
 * the rest. Sizes are measured for skipped rules too, so a dry run shows what
 * is blocked rather than just hiding it.
 *
 * Target lookup is strict: absent is not an error, but permission/I/O/other
 * lookup failures abort that rule before any destructive action. Every present
 * target is validated before the command/removal phase and rechecked
 * immediately before each removal.
 */
export async function clean({
  home,
  rules,
  dryRun = true,
  includeOptIn = false,
  runCmd = defaultRun,
  now = () => new Date(),
  appRunning = isAppRunning,
  remove = (target, options) => rm(target, options),
  measure = measureBytes,
  inspectTarget = defaultInspectTarget,
  beforeRemove = async () => {},
}) {
  const results = [];

  for (const rule of rules) {
    const base = { id: rule.id, title: rule.title, bytes: 0, status: "missing" };

    try {
      const isInstallers = rule.kind === "installers";
      const nowDate = now();
      let before = 0;
      let targets = [];
      let presentTargets = [];
      let files = [];

      if (isInstallers) {
        files = await findInstallers({ home, rule, now: nowDate });
        before = files.reduce((sum, file) => sum + file.bytes, 0);
      } else {
        targets = ruleTargets(home, rule);
        for (const target of targets) {
          const state = await inspectWithContext(inspectTarget, target.absolute);
          if (!state.present) {
            continue;
          }
          presentTargets.push(target);
        }
        for (const target of presentTargets) {
          before += await measureWithContext(measure, target.absolute, runCmd);
        }
      }

      if (isInstallers && files.length > 0) {
        // This is read-only and must happen before a dry-run preview or an
        // opt-in/app skip: a redirected Downloads entry is not previewable as
        // reclaimable and must never become a would-remove row.
        for (const file of files) {
          await assertDeletable(home, path.dirname(file.absolute));
        }
      }

      // No destructive action yet: validate every present target before an
      // early exit or preview. A missing alternate stays absent; an
      // unverifiable/protected one aborts the rule and leaves siblings
      // untouched.
      if (!isInstallers) {
        for (const target of presentTargets) {
          await assertDeletable(home, target.absolute);
        }
      }

      if (rule.optIn && !includeOptIn) {
        results.push({ ...base, bytes: before, status: "opt-in-skipped" });
        continue;
      }
      if (rule.app && (await appRunning(rule.app, { runCmd }))) {
        results.push({ ...base, bytes: before, status: "skipped-app-running" });
        continue;
      }
      const hasCandidates = isInstallers ? files.length > 0 : before > 0;
      if (!hasCandidates) {
        results.push({ ...base, status: "missing" });
        continue;
      }
      if (dryRun) {
        results.push({ ...base, bytes: before, status: "would-remove" });
        continue;
      }

      if (isInstallers) {
        const eligible = [];
        for (const file of files) {
          const state = await inspectWithContext(inspectTarget, file.absolute);
          if (!state.present) {
            continue;
          }
          if (installerEligible(rule, file, state.info, nowDate)) {
            eligible.push(file);
          }
        }

        let removed = 0;
        let removedCount = 0;
        for (const file of eligible) {
          await beforeRemove(file.absolute, file);
          await assertDeletable(home, path.dirname(file.absolute));
          const state = await inspectWithContext(inspectTarget, file.absolute);
          if (!state.present) {
            continue;
          }
          if (!installerEligible(rule, file, state.info, nowDate)) {
            continue;
          }
          await remove(file.absolute, { force: true });
          removed += file.bytes;
          removedCount += 1;
        }
        results.push({
          ...base,
          bytes: removed,
          status: removedCount > 0 ? "removed" : "missing",
        });
        continue;
      }

      if (rule.command) {
        // Tool-aware cleanup first (npm, uv, go, …). A failed command must not
        // fall through to rm: the tool may have left a cache in a state where
        // recursive deletion is unsafe.
        const commandResult = await runCmd(rule.command[0], rule.command.slice(1));
        if (!commandResult?.ok) {
          const code = commandResult?.code ?? "unknown";
          const detail = (commandResult?.stderr ?? "").trim();
          throw new Error(
            `cleanup command failed (${code})${detail ? `: ${detail}` : ""}`
          );
        }
      }

      for (const target of presentTargets) {
        await beforeRemove(target.absolute, target);
        const state = await inspectWithContext(inspectTarget, target.absolute);
        if (!state.present) {
          continue;
        }
        await assertDeletable(home, target.absolute);
        await remove(target.absolute, REMOVE_OPTIONS);
      }

      const after = await sumTargets(targets, measure, runCmd);
      const freed = Math.max(before - after, 0);
      results.push({ ...base, bytes: freed, status: "removed" });
    } catch (error) {
      results.push({ ...base, status: "error", error: error.message });
    }
  }

  return {
    schemaVersion: JSON_SCHEMA_VERSION,
    dryRun,
    results,
    freedBytes: results
      .filter((result) => result.status === "removed")
      .reduce((sum, result) => sum + result.bytes, 0),
  };
}
