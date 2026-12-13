import { trash } from "@raycast/api";
import { access, mkdir, readdir, rename, stat } from "node:fs/promises";
import path from "node:path";
import {
  parseTitleFromContentOrFilename,
  renameClashCandidate,
  retireNoteId,
} from "./notes";
import { readFileUtf8 } from "./fs";

/**
 * Deleted notes wait in `<notes>/.trash` for TRASH_RETENTION_DAYS, then
 * move on to the macOS Trash. Archived notes live in `<notes>/archive`
 * until unarchived. Both folders sit inside the notes folder, so the
 * window and Browse Notes (which list only top-level files) never show
 * them. Mirrors helper/TrashArchive.swift; the names are checked
 * against the shared fixture test/trash-names.json.
 */
export const TRASH_DIR = ".trash";
export const ARCHIVE_DIR = "archive";
export const TRASH_RETENTION_DAYS = 30;
const DAY_MS = 24 * 60 * 60 * 1000;

/**
 * A note in the trash is named "<deleted-at ms> <original filename>", so
 * the deletion time survives a copy and the same name can be deleted
 * twice.
 */
export function trashFilename(original: string, deletedAtMs: number): string {
  return `${Math.floor(deletedAtMs)} ${original}`;
}

export function parseTrashFilename(
  name: string,
): { deletedAtMs: number; original: string } | null {
  const match = /^(\d{10,16}) (.+\.md)$/i.exec(name);
  if (!match) {
    return null;
  }
  return { deletedAtMs: Number(match[1]), original: match[2] };
}

/** When a note deleted at `deletedAtMs` leaves the notes trash. */
export function trashExpiresAt(deletedAtMs: number): number {
  return deletedAtMs + TRASH_RETENTION_DAYS * DAY_MS;
}

/** Whole days left before the purge, never below 0. */
export function trashDaysLeft(deletedAtMs: number, nowMs: number): number {
  return Math.max(0, Math.ceil((trashExpiresAt(deletedAtMs) - nowMs) / DAY_MS));
}

async function exists(filePath: string): Promise<boolean> {
  try {
    await access(filePath);
    return true;
  } catch {
    return false;
  }
}

/** `name` in `dir`, or the first rename clash candidate that is free. */
async function freePath(dir: string, name: string): Promise<string> {
  for (let attempt = 1; attempt < 1000; attempt += 1) {
    const candidate = path.join(dir, renameClashCandidate(name, attempt));
    if (!(await exists(candidate))) {
      return candidate;
    }
  }
  throw new Error(`No free name for ${name} in ${dir}`);
}

/**
 * Moves a note into its folder's `.trash` and retires its id. Returns the
 * note's path in the trash.
 */
export async function moveNoteToTrash(
  notePath: string,
  nowMs = Date.now(),
): Promise<string> {
  const dir = path.join(path.dirname(notePath), TRASH_DIR);
  await mkdir(dir, { recursive: true });
  const target = await freePath(
    dir,
    trashFilename(path.basename(notePath), nowMs),
  );
  await rename(notePath, target);
  // Its id is never handed to another note (old links and pins).
  await retireNoteId(notePath).catch(() => undefined);
  return target;
}

/** Moves a note into its folder's `archive`. Returns its new path. */
export async function archiveNote(notePath: string): Promise<string> {
  const dir = path.join(path.dirname(notePath), ARCHIVE_DIR);
  await mkdir(dir, { recursive: true });
  const target = await freePath(dir, path.basename(notePath));
  await rename(notePath, target);
  await retireNoteId(notePath).catch(() => undefined);
  return target;
}

/**
 * Puts a trashed or archived note back in the notes folder under its
 * original name (with "-2" on the slug if that name is taken). Returns
 * its new path.
 */
export async function restoreNote(
  storedPath: string,
  notesDir: string,
): Promise<string> {
  const name = path.basename(storedPath);
  const original =
    path.basename(path.dirname(storedPath)) === TRASH_DIR
      ? (parseTrashFilename(name)?.original ?? name)
      : name;
  const target = await freePath(notesDir, original);
  await rename(storedPath, target);
  return target;
}

export type StoredNote = {
  path: string;
  /** The name the note had (and gets back) in the notes folder. */
  filename: string;
  title: string;
  content: string;
  mtimeMs: number;
  /** Trash only: when the note was deleted. */
  deletedAtMs?: number;
};

async function listStored(
  dir: string,
  original: (name: string) => { filename: string; deletedAtMs?: number },
): Promise<StoredNote[]> {
  const names = await readdir(dir).catch(() => [] as string[]);
  const notes = await Promise.all(
    names
      .filter((name) => name.toLowerCase().endsWith(".md"))
      .map(async (name): Promise<StoredNote | null> => {
        const filePath = path.join(dir, name);
        try {
          const [content, fileStats] = await Promise.all([
            readFileUtf8(filePath),
            stat(filePath),
          ]);
          if (!fileStats.isFile()) {
            return null;
          }
          const { filename, deletedAtMs } = original(name);
          const note: StoredNote = {
            path: filePath,
            filename,
            // The title reads the original name, never the trash stamp.
            title: parseTitleFromContentOrFilename(
              path.join(dir, filename),
              content,
            ),
            content,
            mtimeMs: fileStats.mtimeMs,
          };
          if (deletedAtMs !== undefined) {
            note.deletedAtMs = deletedAtMs;
          }
          return note;
        } catch {
          return null;
        }
      }),
  );
  return notes.filter((note): note is StoredNote => note !== null);
}

/** Notes in the trash, most recently deleted first. */
export async function listTrash(notesDir: string): Promise<StoredNote[]> {
  const notes = await listStored(path.join(notesDir, TRASH_DIR), (name) => {
    const parsed = parseTrashFilename(name);
    return parsed
      ? { filename: parsed.original, deletedAtMs: parsed.deletedAtMs }
      : { filename: name };
  });
  // A file dropped in by hand has no stamp (and is never purged): its
  // modification date only sorts it.
  const when = (note: StoredNote) => note.deletedAtMs ?? note.mtimeMs;
  return notes.sort((a, b) => when(b) - when(a));
}

/** Archived notes, most recently modified first. */
export async function listArchive(notesDir: string): Promise<StoredNote[]> {
  const notes = await listStored(path.join(notesDir, ARCHIVE_DIR), (name) => ({
    filename: name,
  }));
  return notes.sort((a, b) => b.mtimeMs - a.mtimeMs);
}

/**
 * Moves every trashed note past its 30 days to the macOS Trash. Only
 * stamped names count, so a file dropped in by hand is never purged.
 * Returns how many moved.
 */
export async function purgeExpiredTrash(
  notesDir: string,
  nowMs = Date.now(),
): Promise<number> {
  const dir = path.join(notesDir, TRASH_DIR);
  const names = await readdir(dir).catch(() => [] as string[]);
  let purged = 0;
  for (const name of names) {
    const parsed = parseTrashFilename(name);
    if (!parsed || trashExpiresAt(parsed.deletedAtMs) > nowMs) {
      continue;
    }
    try {
      await trash(path.join(dir, name));
      purged += 1;
    } catch {
      // Left for the next purge.
    }
  }
  return purged;
}

/** Deletes a trashed note now: it goes to the macOS Trash. */
export async function deleteFromTrashNow(storedPath: string): Promise<void> {
  await trash(storedPath);
}
