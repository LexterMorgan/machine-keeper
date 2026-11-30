import { lstat, readdir } from "node:fs/promises";
import path from "node:path";
import { resolveRulePath } from "./guard.mjs";

const DAY_MS = 86_400_000;

/**
 * Find installer files in a rule's directory that are older than the rule's
 * age threshold. Top level only, regular files only, never recursive.
 */
export async function findInstallers({
  home,
  rule,
  now = new Date(),
  fileSystem = { readdir, lstat },
}) {
  const directory = resolveRulePath(home, rule.paths[0]);
  const extensions = (rule.extensions ?? []).map((value) => value.toLowerCase());
  const maxAgeMs = (rule.days ?? 30) * DAY_MS;

  let entries;
  try {
    entries = await fileSystem.readdir(directory);
  } catch (error) {
    if (error?.code === "ENOENT" || error?.code === "ENOTDIR") {
      return [];
    }
    throw new Error(
      `could not read installer directory ${directory}: ${error?.code ?? error?.message ?? "unknown error"}`
    );
  }

  const matches = [];
  for (const name of entries) {
    const lower = name.toLowerCase();
    if (!extensions.some((extension) => lower.endsWith(extension))) {
      continue;
    }
    const absolute = path.join(directory, name);
    let info;
    try {
      info = await fileSystem.lstat(absolute);
    } catch (error) {
      if (error?.code === "ENOENT" || error?.code === "ENOTDIR") {
        continue;
      }
      throw new Error(
        `could not inspect installer ${absolute}: ${error?.code ?? error?.message ?? "unknown error"}`
      );
    }
    // lstat, not stat: a final symlink is not an installer we can safely unlink.
    if (!info.isFile() || info.isSymbolicLink()) {
      continue;
    }
    const ageMs = now.getTime() - info.mtimeMs;
    if (ageMs < maxAgeMs) {
      continue;
    }
    matches.push({
      absolute,
      relative: path.posix.join(rule.paths[0], name),
      bytes: info.size,
      mtimeMs: info.mtimeMs,
      ctimeMs: info.ctimeMs,
      dev: info.dev,
      ino: info.ino,
      ageDays: Math.floor(ageMs / DAY_MS),
    });
  }

  return matches.sort((a, b) => b.bytes - a.bytes);
}
