/**
 * Windows ConPTY stand-in for TmuxSession. Unix tests keep the tmux path.
 */
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync, appendFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import {
  CREDENTIAL_ENV_KEYS,
  DEFAULT_UNSET_ENV_KEYS,
  FX_BIN,
  fxChildEnv,
  fxEnvChanges,
  plainEnv,
  REPO_ROOT,
  refuseCopiedEnv,
  refuseFxChildEnv,
} from "../evals/eval-helpers";
import { VtGrid } from "./windows-vt-grid";

const COMPOSER_LINE = /^[ \t]*(?:┃|❯|>)(?:[ \t]|$)/;

function isComposerLine(line: string): boolean {
  return COMPOSER_LINE.test(line);
}

function isEmptyComposerLine(line: string): boolean {
  return isComposerLine(line) && line.trim().length === 1;
}

function hasEmptyComposer(pane: string): boolean {
  return pane.split("\n").some((line) => isEmptyComposerLine(line));
}

function turnSettled(pane: string): boolean {
  return hasEmptyComposer(pane) && !/^[• ] ?Running \(/m.test(pane);
}

const HOST_EXE = resolve(REPO_ROOT, "zig-out", "bin", "windows_conpty_host.exe");
const HOST_SRC = resolve(import.meta.dirname, "windows_conpty_host.zig");

let sessionCounter = 0;
const live = new Set<WindowsPtySession>();

export function windowsBash(): string {
  const candidates = [
    "C:\\Program Files\\Git\\bin\\bash.exe",
    "C:\\Program Files\\Git\\usr\\bin\\bash.exe",
  ];
  for (const path of candidates) {
    if (existsSync(path)) return path;
  }
  throw new Error("Windows terminal fixtures need Git Bash");
}

export function conptyAvailable(): boolean {
  return process.platform === "win32" && existsSync(windowsBashSafe());
}

function windowsBashSafe(): string {
  try {
    return windowsBash();
  } catch {
    return "";
  }
}

function zigBin(): string {
  return process.env.ZIG ?? "zig";
}

export function ensureConptyHost(): void {
  if (existsSync(HOST_EXE)) return;
  const emit = HOST_EXE.replace(/\.exe$/i, "");
  const result = spawnSync(zigBin(), ["build-exe", HOST_SRC, "-femit-bin=" + emit, "-O", "ReleaseSafe"], {
    encoding: "utf8",
    stdio: "pipe",
  });
  if (result.status !== 0) {
    throw new Error(`failed to build ConPTY host: ${result.stderr || result.stdout}`);
  }
  if (!existsSync(HOST_EXE) && existsSync(emit)) copyFileSync(emit, HOST_EXE);
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

function hexOf(bytes: Buffer | string): string {
  return Buffer.from(bytes).toString("hex");
}

const KEY_BYTES: Record<string, string> = {
  Enter: "\r",
  Escape: "\x1b",
  Tab: "\t",
  BTab: "\x1b[Z",
  Space: " ",
  BSpace: "\x7f",
  DC: "\x1b[3~",
  Up: "\x1b[A",
  Down: "\x1b[B",
  Right: "\x1b[C",
  Left: "\x1b[D",
  Home: "\x1b[H",
  End: "\x1b[F",
  PPage: "\x1b[5~",
  PageUp: "\x1b[5~",
  NPage: "\x1b[6~",
  PageDown: "\x1b[6~",
  F8: "\x1b[19~",
  "C-[": "\x1b",
  "M-Enter": "\x1b\r",
  "M-Up": "\x1b[1;3A",
  "M-Left": "\x1b[1;3D",
  "M-Right": "\x1b[1;3C",
  "M-b": "\x1bb",
};

function keyBytes(token: string): string {
  if (KEY_BYTES[token]) return KEY_BYTES[token];
  const ctrl = /^C-(.)$/.exec(token);
  if (ctrl) {
    const ch = ctrl[1];
    if (ch === "_") return "\x1f";
    return String.fromCharCode(ch.toUpperCase().charCodeAt(0) - 64);
  }
  const meta = /^M-(.)$/.exec(token);
  if (meta) return `\x1b${meta[1]}`;
  return token;
}

function encodeSendKeys(keys: string): string {
  const tokens = keys.split(" ").filter((token) => token.length > 0);
  let literal = false;
  let hex = false;
  let out = "";
  for (const token of tokens) {
    if (token === "-l") {
      literal = true;
      hex = false;
      continue;
    }
    if (token === "-H") {
      hex = true;
      literal = false;
      continue;
    }
    if (hex) {
      out += Buffer.from(token, "hex").toString("latin1");
      continue;
    }
    out += literal ? token : keyBytes(token);
  }
  return out;
}

function paneEnv(requested: Record<string, string | undefined>): Record<string, string> {
  refuseFxChildEnv(
    "TmuxSession",
    requested,
    "Set only the names the test needs: the pane's launch script in the temp directory holds every name of the " +
      "env but the credentials, and stays there if the test process dies before kill(). TmuxSession adds the rest " +
      "of the environment itself.",
  );
  refuseCopiedEnv(
    "TmuxSession",
    requested,
    process.env,
    "Set only the names the test needs: the pane's launch script in the temp directory holds every name of the " +
      "env but the credentials, and stays there if the test process dies before kill(). fxChildEnv(...) output is " +
      "refused too, since it would put the whole shell environment in that file.",
  );
  const env = plainEnv(fxChildEnv({ FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", ...fxEnvChanges().set, FX_TEST_INPUT_LOOP_NETWORK_GUARD: "1" }));
  for (const key of DEFAULT_UNSET_ENV_KEYS) {
    if (!Object.prototype.hasOwnProperty.call(requested, key)) delete env[key];
  }
  for (const [key, value] of Object.entries(requested)) {
    if (value === undefined) delete env[key];
    else env[key] = value;
  }
  for (const key of CREDENTIAL_ENV_KEYS) {
    if (requested[key] !== undefined) env[key] = requested[key]!;
  }
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(env)) {
    if (value !== undefined) out[key] = value;
  }
  return out;
}

export class WindowsPtySession {
  readonly name: string;
  readonly server: string;
  private readonly exitStatusPath: string;
  private readonly launchScriptPath: string;
  private readonly stderrPath?: string;
  private readonly host: ChildProcess;
  private readonly grid: VtGrid;
  private cols: number;
  private rows: number;
  private childPid = 0;
  private exitStatus: number | null = null;
  private killed = false;
  private raw = "";
  private capturePath: string | undefined;
  private remainOnExit: boolean;

  private constructor(
    name: string,
    server: string,
    exitStatusPath: string,
    launchScriptPath: string,
    host: ChildProcess,
    grid: VtGrid,
    cols: number,
    rows: number,
    remainOnExit: boolean,
    stderrPath?: string,
  ) {
    this.name = name;
    this.server = server;
    this.exitStatusPath = exitStatusPath;
    this.launchScriptPath = launchScriptPath;
    this.host = host;
    this.grid = grid;
    this.cols = cols;
    this.rows = rows;
    this.remainOnExit = remainOnExit;
    this.stderrPath = stderrPath;
  }

  static async create(opts?: {
    cmd?: string;
    cwd?: string;
    env?: Record<string, string | undefined>;
    width?: number;
    height?: number;
    stderrPath?: string;
    remainOnExit?: boolean;
    minimumHistoryLines?: number;
    startupWaitMs?: number;
    isolated?: boolean;
    socketName?: string;
    paneBackground?: string;
  }): Promise<WindowsPtySession> {
    ensureConptyHost();
    const {
      cmd = `'${FX_BIN.replace(/\\/g, "/").replace(/'/g, `'\\''`)}'`,
      cwd = REPO_ROOT,
      env: requestedEnv = {},
      width = 120,
      height = 40,
      stderrPath,
      remainOnExit = false,
      minimumHistoryLines,
      startupWaitMs = 1000,
      isolated = false,
      socketName,
      paneBackground,
    } = opts ?? {};

    const sequence = ++sessionCounter;
    const name = `fx-test-${process.pid}-${sequence}`;
    const server = socketName ?? (isolated ? `fx-e2e-${process.pid}-${sequence}` : `fx-e2e-${process.pid}`);
    const exitStatusPath = join(tmpdir(), `${name}.exit-status`);
    const launchScriptPath = join(tmpdir(), `${name}.launch.sh`);
    rmSync(exitStatusPath, { force: true });
    writeFileSync(launchScriptPath, `${cmd}\n`, { mode: 0o600 });

    const bash = windowsBash();
    const stderrRedirect = stderrPath ? ` 2>${JSON.stringify(stderrPath)}` : "";
    const script =
      `cd -- ${JSON.stringify(resolve(cwd))}${stderrRedirect}; ${cmd}; status=$?; ` +
      `printf '%s\\n' "$status" > ${JSON.stringify(exitStatusPath)}; exit "$status"`;
    const cmdline = `"${bash}" -lc ${JSON.stringify(script)}`;

    const childEnv = paneEnv(requestedEnv);
    const host = spawn(HOST_EXE, [String(width), String(height), resolve(cwd), cmdline], {
      env: childEnv,
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
    });

    const grid = new VtGrid(width, height, Math.max(10_000, minimumHistoryLines ?? 0));
    if (paneBackground) grid.background = paneBackground;
    const session = new WindowsPtySession(
      name,
      server,
      exitStatusPath,
      launchScriptPath,
      host,
      grid,
      width,
      height,
      remainOnExit,
      stderrPath,
    );
    grid.onReply = (bytes) => session.writeRaw(bytes);

    host.stdout?.on("data", (chunk: Buffer) => {
      const text = chunk.toString("utf8");
      session.raw += text;
      grid.feed(text);
      if (session.capturePath) appendFileSync(session.capturePath, chunk);
    });
    host.stderr?.on("data", (chunk: Buffer) => {
      const text = chunk.toString("utf8");
      for (const line of text.split(/\r?\n/)) {
        const pid = /^pid (\d+)$/.exec(line);
        if (pid) session.childPid = Number(pid[1]);
        const exit = /^exit (\d+)$/.exec(line);
        if (exit) session.exitStatus = Number(exit[1]);
      }
    });
    host.on("exit", (code) => {
      if (session.exitStatus === null && code !== null) session.exitStatus = code;
    });

    live.add(session);
    await sleep(startupWaitMs);
    return session;
  }

  private writeControl(line: string): void {
    if (!this.host.stdin || this.host.stdin.destroyed) return;
    this.host.stdin.write(`${line}\n`);
  }

  private writeRaw(text: string): void {
    this.writeControl(`W ${hexOf(Buffer.from(text, "latin1"))}`);
  }

  async sendKeys(keys: string): Promise<void> {
    this.writeRaw(encodeSendKeys(keys));
    await sleep(100);
  }

  async sendInterruptEscapePair(hintTimeoutMs = 15_000): Promise<void> {
    await this.sendKeys("Escape");
    await this.waitForText("esc again to interrupt", hintTimeoutMs);
    await sleep(150);
    await this.sendKeys("Escape");
    await sleep(250);
    const pane = await this.capturePane();
    if (
      pane.includes("esc again to interrupt") ||
      pane.includes("esc esc interrupt") ||
      pane.includes("esc esc to interrupt")
    ) {
      await this.sendKeys("Escape");
    }
  }

  sendKeysImmediate(keys: readonly string[]): void {
    if (keys[0] === "-H") {
      const bytes = keys.slice(1).map((byte) => Number.parseInt(byte, 16));
      this.writeRaw(Buffer.from(bytes).toString("latin1"));
      return;
    }
    this.writeRaw(keys.map((token) => keyBytes(token)).join(""));
  }

  sendRepeatedKeyThenImmediate(key: string, count: number, nextKey: string): void {
    this.writeRaw(keyBytes(key).repeat(count) + keyBytes(nextKey));
  }

  sendLiteralImmediate(text: string): void {
    this.writeRaw(text);
  }

  async sendLiteral(text: string): Promise<void> {
    await this.sendLiteralText(text);
  }

  async sendText(text: string): Promise<void> {
    await this.sendLiteralText(text);
    await this.sendKeys("Enter");
  }

  async pasteText(text: string): Promise<void> {
    this.writeRaw(`\x1b[200~${text}\x1b[201~`);
    await sleep(250);
  }

  async sendLiteralText(text: string): Promise<void> {
    this.writeRaw(text);
    await sleep(50);
  }

  async sendHexBytes(hexBytes: readonly string[]): Promise<void> {
    this.writeRaw(Buffer.from(hexBytes.map((byte) => Number.parseInt(byte, 16))).toString("latin1"));
    await sleep(150);
  }

  async sendFragmentedHexBytes(hexBytes: readonly string[], delayMs: number, injectionLogPath: string): Promise<void> {
    writeFileSync(
      injectionLogPath,
      hexBytes.map((byte, index) =>
        `write=${index + 1}/${hexBytes.length} byte=${byte} delay_before_ms=${index === 0 ? 0 : delayMs}`
      ).join("\n") + "\n",
    );
    for (const [index, byte] of hexBytes.entries()) {
      this.writeRaw(Buffer.from([Number.parseInt(byte, 16)]).toString("latin1"));
      if (index + 1 < hexBytes.length) await sleep(delayMs);
    }
    await sleep(150);
  }

  async capturePane(): Promise<string> {
    return this.grid.paneText();
  }

  async captureFullScrollback(): Promise<string> {
    return this.grid.scrollbackText();
  }

  async captureFullScrollbackEscapes(): Promise<string> {
    return this.grid.scrollbackEscapes();
  }

  async paneTitle(): Promise<string> {
    return this.grid.title;
  }

  async resizeWindow(cols: number, rows: number, settleMs = 250): Promise<void> {
    this.cols = cols;
    this.rows = rows;
    this.grid.resize(cols, rows);
    this.writeControl(`R ${cols} ${rows}`);
    await sleep(settleMs);
  }

  async capturePaneEscapes(): Promise<string> {
    return this.grid.paneEscapes();
  }

  startPaneOutputCapture(path: string): void {
    mkdirSync(dirname(path), { recursive: true });
    this.capturePath = path;
    writeFileSync(path, this.raw);
  }

  async capturePaneGrid(): Promise<string[]> {
    const raw = await this.capturePane();
    if (raw.length === 0) return [];
    return raw.replace(/\n$/, "").split("\n");
  }

  async snapshot(): Promise<{ grid: string[]; escapes: string; alive: boolean }> {
    return {
      grid: await this.capturePaneGrid(),
      escapes: await this.capturePaneEscapes(),
      alive: this.isAlive(),
    };
  }

  paneSize(): { cols: number; rows: number } {
    return { cols: this.cols, rows: this.rows };
  }

  panePid(): number {
    if (this.childPid <= 0) throw new Error(`Invalid ConPTY pane PID: ${this.childPid}`);
    return this.childPid;
  }

  processPid(): number {
    return this.panePid();
  }

  historyLimit(): number {
    return this.grid.historySize();
  }

  paneStatus(): { dead: boolean; status: number | null } {
    const dead = !this.isAlive();
    return { dead, status: dead ? this.recordedExitStatus() : null };
  }

  remainOnExitFormat(): string {
    return this.remainOnExit ? "#{?pane_dead,[dead],}" : "";
  }

  isPaneAlive(): boolean {
    return this.isAlive();
  }

  cursorPosition(): { row: number; col: number } {
    return { row: this.grid.cursorRow, col: this.grid.cursorCol };
  }

  async waitForCursor(
    predicate: (position: { row: number; col: number }) => boolean,
    timeoutMs = 3_000,
  ): Promise<{ row: number; col: number }> {
    const start = Date.now();
    let last = this.cursorPosition();
    while (Date.now() - start < timeoutMs) {
      last = this.cursorPosition();
      if (predicate(last)) return last;
      await sleep(25);
    }
    throw new Error(`Timed out waiting for cursor predicate in ${this.name}; last=${JSON.stringify(last)}`);
  }

  async waitForPane(predicate: (pane: string) => boolean, timeoutMs = 3_000): Promise<string> {
    const start = Date.now();
    let lastPane = "";
    while (Date.now() - start < timeoutMs) {
      lastPane = await this.capturePane();
      if (predicate(lastPane)) return lastPane;
      await sleep(25);
    }
    throw new Error(`Timed out waiting for pane predicate in ${this.name}.\nLast pane:\n${lastPane}`);
  }

  async waitForEscapes(predicate: (escapes: string) => boolean, timeoutMs = 3_000): Promise<string> {
    return this.waitForCapture(() => this.capturePaneEscapes(), predicate, timeoutMs, "pane colors");
  }

  async waitForScrollbackEscapes(predicate: (escapes: string) => boolean, timeoutMs = 3_000): Promise<string> {
    return this.waitForCapture(() => this.captureFullScrollbackEscapes(), predicate, timeoutMs, "scrollback colors");
  }

  private async waitForCapture(
    capture: () => Promise<string>,
    predicate: (captured: string) => boolean,
    timeoutMs: number,
    what: string,
  ): Promise<string> {
    const start = Date.now();
    let last = "";
    while (Date.now() - start < timeoutMs) {
      last = await capture();
      if (predicate(last)) return last;
      await sleep(25);
    }
    throw new Error(`Timed out waiting for ${what} in ${this.name}.\nLast capture:\n${JSON.stringify(last)}`);
  }

  async waitForStableGrid(
    expected: string[],
    normalize: (grid: string[]) => string[] = (grid) => grid,
    timeoutMs = 3_000,
  ): Promise<string[]> {
    const normalizedExpected = normalize(expected);
    const deadline = Date.now() + timeoutMs;
    let latest: string[] = [];
    while (Date.now() < deadline) {
      latest = await this.capturePaneGrid();
      const normalizedLatest = normalize(latest);
      if (
        normalizedLatest.length === normalizedExpected.length &&
        normalizedLatest.every((line, index) => line === normalizedExpected[index])
      ) {
        return latest;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable terminal grid.\nExpected:\n${expected.join("\n")}\nActual:\n${latest.join("\n")}`,
    );
  }

  async waitForText(pattern: string | RegExp, timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(
      (pane) => (typeof pattern === "string" ? pane.includes(pattern) : pattern.test(pane)),
      timeoutMs,
    );
  }

  async waitForScrollbackText(pattern: string | RegExp, timeoutMs = 15_000): Promise<string> {
    const start = Date.now();
    let last = "";
    while (Date.now() - start < timeoutMs) {
      last = await this.captureFullScrollback();
      if (typeof pattern === "string" ? last.includes(pattern) : pattern.test(last)) return last;
      await sleep(25);
    }
    throw new Error(`Timed out waiting for scrollback text in ${this.name}.\nLast:\n${last}`);
  }

  async waitForAllText(texts: readonly string[], timeoutMs = 15_000): Promise<string> {
    return this.waitForPane((pane) => texts.every((text) => pane.includes(text)), timeoutMs);
  }

  async waitForReplyAndTurnEnd(text: string, timeoutMs = 15_000): Promise<string> {
    return this.waitForPane((pane) => pane.includes(text) && turnSettled(pane), timeoutMs);
  }

  async waitForComposer(timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(hasEmptyComposer, timeoutMs);
  }

  async waitForStableComposer(timeoutMs = 15_000, stableMs = 100): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousPane = "";
    let lastPane = "";
    while (Date.now() < deadline) {
      const pane = await this.capturePane();
      lastPane = pane;
      if (hasEmptyComposer(pane)) {
        if (pane !== previousPane) {
          previousPane = pane;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return pane;
        }
      } else {
        previousPane = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(`Timed out waiting for stable composer in ${this.name}.\nLast pane:\n${lastPane}`);
  }

  async waitForSteadyPane(
    ready: (pane: string) => boolean,
    timeoutMs = 15_000,
    steadyMs = 500,
  ): Promise<string> {
    const still = (pane: string) => pane.replace(/^[• ] ?(Working|Running|Generating|Thinking) \(.*$/gm, "$1");
    let last = "";
    let since = Date.now();
    return await this.waitForPane((pane) => {
      if (still(pane) !== last) {
        last = still(pane);
        since = Date.now();
      }
      return ready(pane) && Date.now() - since >= steadyMs;
    }, timeoutMs);
  }

  async waitForStableScrollback(
    predicate: (scrollback: string) => boolean,
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousScrollback = "";
    let lastScrollback = "";
    while (Date.now() < deadline) {
      const scrollback = await this.captureFullScrollback();
      lastScrollback = scrollback;
      if (predicate(scrollback)) {
        if (scrollback !== previousScrollback) {
          previousScrollback = scrollback;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return scrollback;
        }
      } else {
        previousScrollback = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(`Timed out waiting for stable scrollback in ${this.name}.\nLast scrollback:\n${lastScrollback}`);
  }

  async waitForSessionEnd(timeoutMs = 10_000): Promise<boolean> {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      if (!this.isAlive()) return true;
      await sleep(50);
    }
    return false;
  }

  isAlive(): boolean {
    return this.host.exitCode === null && !this.killed;
  }

  async kill(): Promise<void> {
    if (this.killed) {
      live.delete(this);
      return;
    }
    this.writeControl("K");
    this.host.kill();
    live.delete(this);
    this.killed = true;
    rmSync(this.exitStatusPath, { force: true });
    rmSync(this.launchScriptPath, { force: true });
  }

  async killAtRunEnd(): Promise<void> {
    return this.kill();
  }

  endAfterFailedKill(): void {
    live.delete(this);
    try {
      this.host.kill();
    } catch {}
    rmSync(this.exitStatusPath, { force: true });
    rmSync(this.launchScriptPath, { force: true });
  }

  killPane(): void {
    this.writeControl("K");
  }

  recordedExitStatus(): number | null {
    try {
      const value = Number.parseInt(readFileSync(this.exitStatusPath, "utf8").trim(), 10);
      if (Number.isSafeInteger(value) && value >= 0 && value <= 255) return value;
    } catch {}
    return this.exitStatus;
  }

  run(): never {
    throw new Error("session.run is not used on the Windows ConPTY path");
  }
}

export async function killLiveWindowsPtySessions(): Promise<void> {
  for (const session of [...live]) {
    await session.kill();
  }
}
