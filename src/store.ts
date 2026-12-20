import {Database} from "bun:sqlite";
import {chmodSync, lstatSync, mkdirSync} from "node:fs";
import {dirname, join, resolve} from "node:path";
import {homedir} from "node:os";
import type {HistoryEnvelope} from "./history-types";

export const dataDirectory = process.env.WAVELENGTH_DATA_DIR || join(homedir(), "Library/Application Support/Wavelength");

function restrictDatabaseFiles(path: string, allowMissingDatabase = false) {
  if (path === ":memory:") return;
  const files: string[] = [];
  for (const file of [path, `${path}-wal`, `${path}-shm`, `${path}-journal`]) {
    try {
      if (!lstatSync(file).isFile()) throw new Error("Database paths must be regular files, not symbolic links.");
      files.push(file);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT" && (allowMissingDatabase || file !== path)) continue;
      throw error;
    }
  }
  for (const file of files) chmodSync(file, 0o600);
}

function openDatabase(path: string, setup: string) {
  if (path !== ":memory:") mkdirSync(dirname(path), {recursive: true, mode: 0o700});
  restrictDatabaseFiles(path, true);
  const db = new Database(path, {create: true});
  try {
    db.exec(setup);
    restrictDatabaseFiles(path);
    return db;
  } catch (error) {db.close(); throw error;}
}

// Startup recovery must never run on another live engine's drafts or jobs.
// Hold a separate SQLite write lock so state transactions can still commit.
export function acquireEngineLock() {
  // Give an exiting engine the same two seconds as the native stop sequence.
  try {return openDatabase(join(dataDirectory, "engine-lock.sqlite"), "PRAGMA busy_timeout=2000; BEGIN IMMEDIATE");}
  catch (error) {
    if ((error as {code?: string}).code === "SQLITE_BUSY") return;
    throw error;
  }
}

export class Store {
  private db: Database;
  private path: string;
  constructor(path = join(dataDirectory, "state.sqlite")) {
    this.path = path === ":memory:" ? path : resolve(path);
    this.db = openDatabase(this.path, "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS state (kind TEXT NOT NULL, id TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY(kind, id))");
  }
  put(kind: string, id: string, value: unknown) {
    this.db.query("INSERT INTO state VALUES (?, ?, ?) ON CONFLICT(kind, id) DO UPDATE SET json=excluded.json").run(kind, id, JSON.stringify(value));
  }
  get<T>(kind: string, id: string): T | undefined {
    const row = this.db.query("SELECT json FROM state WHERE kind=? AND id=?").get(kind, id) as {json: string} | null;
    return row ? JSON.parse(row.json) : undefined;
  }
  all<T>(kind: string): T[] {
    return (this.db.query("SELECT json FROM state WHERE kind=? ORDER BY rowid").all(kind) as {json: string}[]).map(row => JSON.parse(row.json));
  }
  history(): HistoryEnvelope[] {
    const envelopes: HistoryEnvelope[] = [];
    for (const source of ["library", "export"] as const) {
      const envelope = this.get<HistoryEnvelope>("history", source);
      if (envelope === undefined) continue;
      this.validateHistory(envelope);
      if (envelope.source !== source) throw new Error("Unsupported history schema. Forget and reimport history.");
      envelopes.push(envelope);
    }
    return envelopes;
  }
  replaceHistory(envelope: HistoryEnvelope): void {
    this.validateHistory(envelope);
    restrictDatabaseFiles(this.path);
    this.db.transaction(() => {
      this.put("history", envelope.source, envelope);
      restrictDatabaseFiles(this.path);
    })();
  }
  forgetHistory(): void {
    restrictDatabaseFiles(this.path);
    this.db.transaction(() => {
      this.db.exec("DELETE FROM state WHERE kind='history' AND id IN ('library','export')");
      restrictDatabaseFiles(this.path);
    })();
  }
  private validateHistory(envelope: HistoryEnvelope): void {
    if (!envelope || envelope.schemaVersion !== 1 || !["library", "export"].includes(envelope.source)) {
      throw new Error("Unsupported history schema. Forget and reimport history.");
    }
  }
  close() {this.db.close();}
}
