/** Minimal VT grid for Windows ConPTY captures. Unix tests still read tmux. */

export type Cell = { ch: string; sgr: string };

export class VtGrid {
  cols: number;
  rows: number;
  cursorRow = 0;
  cursorCol = 0;
  title = "";
  background: string | undefined;
  private grid: Cell[][];
  private scrollback: Cell[][] = [];
  private historyLimit: number;
  private savedRow = 0;
  private savedCol = 0;
  private sgr = "";
  private alt: Cell[][] | null = null;
  private pending = "";
  private wrapPending = false;
  onReply: (bytes: string) => void = () => {};

  constructor(cols: number, rows: number, historyLimit = 10_000) {
    this.cols = cols;
    this.rows = rows;
    this.historyLimit = historyLimit;
    this.grid = this.blankGrid();
  }

  resize(cols: number, rows: number): void {
    const next = Array.from({ length: rows }, (_, r) =>
      Array.from({ length: cols }, (_, c) => this.grid[r]?.[c] ?? { ch: " ", sgr: "" }),
    );
    this.cols = cols;
    this.rows = rows;
    this.grid = next;
    this.cursorRow = Math.min(this.cursorRow, rows - 1);
    this.cursorCol = Math.min(this.cursorCol, cols - 1);
  }

  feed(chunk: string): void {
    this.pending += chunk;
    this.consume();
  }

  paneText(): string {
    return this.grid.map((row) => row.map((cell) => cell.ch).join("").replace(/\s+$/u, "")).join("\n");
  }

  paneEscapes(): string {
    return this.grid.map((row) => this.rowEscapes(row)).join("\n");
  }

  scrollbackText(): string {
    const lines = [...this.scrollback, ...this.grid].map((row) =>
      row.map((cell) => cell.ch).join("").replace(/\s+$/u, ""),
    );
    return lines.join("\n");
  }

  scrollbackEscapes(): string {
    return [...this.scrollback, ...this.grid].map((row) => this.rowEscapes(row)).join("\n");
  }

  historySize(): number {
    return this.historyLimit;
  }

  private rowEscapes(row: Cell[]): string {
    let out = "";
    let current = "";
    for (const cell of row) {
      if (cell.sgr !== current) {
        out += cell.sgr ? `\x1b[${cell.sgr}m` : "\x1b[0m";
        current = cell.sgr;
      }
      out += cell.ch;
    }
    if (current) out += "\x1b[0m";
    return out.replace(/\s+$/u, "");
  }

  private blankGrid(): Cell[][] {
    return Array.from({ length: this.rows }, () => this.blankRow());
  }

  private blankRow(): Cell[] {
    return Array.from({ length: this.cols }, () => ({ ch: " ", sgr: "" }));
  }

  private consume(): void {
    while (this.pending.length > 0) {
      const ch = this.pending[0];
      if (ch === "\x1b") {
        const taken = this.consumeEscape();
        if (taken === 0) return;
        this.pending = this.pending.slice(taken);
        continue;
      }
      this.pending = this.pending.slice(1);
      this.putChar(ch);
    }
  }

  private consumeEscape(): number {
    if (this.pending.length < 2) return 0;
    const next = this.pending[1];
    if (next === "[") return this.consumeCsi();
    if (next === "]") return this.consumeOsc();
    if (next === "P" || next === "^" || next === "_") return this.consumeUntilSt();
    if (next === "7") {
      this.savedRow = this.cursorRow;
      this.savedCol = this.cursorCol;
      return 2;
    }
    if (next === "8") {
      this.cursorRow = this.savedRow;
      this.cursorCol = this.savedCol;
      return 2;
    }
    if (next === "c") {
      this.grid = this.blankGrid();
      this.cursorRow = 0;
      this.cursorCol = 0;
      return 2;
    }
    return 2;
  }

  private consumeCsi(): number {
    const match = this.pending.match(/^\x1b\[([0-9;?]*)([@-~])/);
    if (!match) {
      if (this.pending.length > 64) return 1;
      return 0;
    }
    const raw = match[1];
    const cmd = match[2];
    const priv = raw.startsWith("?");
    const params = (priv ? raw.slice(1) : raw)
      .split(";")
      .filter((part) => part.length > 0)
      .map((part) => Number.parseInt(part, 10));
    const n = (index: number, fallback: number) =>
      Number.isFinite(params[index]) ? params[index] : fallback;
    if (priv) {
      this.handlePrivate(params, cmd);
      return match[0].length;
    }
    switch (cmd) {
      case "A":
        this.cursorRow = Math.max(0, this.cursorRow - n(0, 1));
        break;
      case "B":
        this.cursorRow = Math.min(this.rows - 1, this.cursorRow + n(0, 1));
        break;
      case "C":
        this.cursorCol = Math.min(this.cols - 1, this.cursorCol + n(0, 1));
        break;
      case "D":
        this.cursorCol = Math.max(0, this.cursorCol - n(0, 1));
        break;
      case "H":
      case "f":
        this.cursorRow = Math.min(this.rows - 1, Math.max(0, n(0, 1) - 1));
        this.cursorCol = Math.min(this.cols - 1, Math.max(0, n(1, 1) - 1));
        break;
      case "G":
        this.cursorCol = Math.min(this.cols - 1, Math.max(0, n(0, 1) - 1));
        break;
      case "d":
        this.cursorRow = Math.min(this.rows - 1, Math.max(0, n(0, 1) - 1));
        break;
      case "J":
        this.eraseDisplay(n(0, 0));
        break;
      case "K":
        this.eraseLine(n(0, 0));
        break;
      case "m":
        this.applySgr(params.length === 0 ? [0] : params);
        break;
      case "n":
        if (n(0, 0) === 6) this.onReply(`\x1b[${this.cursorRow + 1};${this.cursorCol + 1}R`);
        if (n(0, 0) === 5) this.onReply("\x1b[0n");
        break;
      case "c":
        this.onReply("\x1b[?1;2c");
        break;
      case "s":
        this.savedRow = this.cursorRow;
        this.savedCol = this.cursorCol;
        break;
      case "u":
        this.cursorRow = this.savedRow;
        this.cursorCol = this.savedCol;
        break;
      case "r":
        break;
      default:
        break;
    }
    this.wrapPending = false;
    return match[0].length;
  }

  private handlePrivate(params: number[], cmd: string): void {
    const mode = params[0] ?? 0;
    if (cmd === "h" && (mode === 1049 || mode === 47 || mode === 1047)) {
      if (!this.alt) {
        this.alt = this.grid;
        this.grid = this.blankGrid();
        this.cursorRow = 0;
        this.cursorCol = 0;
      }
    }
    if (cmd === "l" && (mode === 1049 || mode === 47 || mode === 1047)) {
      if (this.alt) {
        this.grid = this.alt;
        this.alt = null;
      }
    }
    if (cmd === "n" && mode === 6) {
      this.onReply(`\x1b[${this.cursorRow + 1};${this.cursorCol + 1}R`);
    }
  }

  private consumeOsc(): number {
    const bel = this.pending.indexOf("\x07");
    const st = this.pending.indexOf("\x1b\\");
    let end = -1;
    let skip = 0;
    if (bel >= 0 && (st < 0 || bel < st)) {
      end = bel;
      skip = 1;
    } else if (st >= 0) {
      end = st;
      skip = 2;
    } else {
      if (this.pending.length > 4096) return 1;
      return 0;
    }
    const body = this.pending.slice(2, end);
    const sep = body.indexOf(";");
    const code = sep >= 0 ? body.slice(0, sep) : body;
    const value = sep >= 0 ? body.slice(sep + 1) : "";
    if (code === "0" || code === "2") this.title = value;
    if ((code === "10" || code === "11") && value === "?") {
      const color = code === "11" ? (this.background ?? "#000000") : "#ffffff";
      this.onReply(`\x1b]${code};rgb:${hexToRgb(color)}\x1b\\`);
    }
    return end + skip;
  }

  private consumeUntilSt(): number {
    const st = this.pending.indexOf("\x1b\\");
    if (st < 0) {
      if (this.pending.length > 4096) return 1;
      return 0;
    }
    return st + 2;
  }

  private putChar(ch: string): void {
    if (ch === "\r") {
      this.cursorCol = 0;
      this.wrapPending = false;
      return;
    }
    if (ch === "\n" || ch === "\v" || ch === "\f") {
      this.lineFeed();
      return;
    }
    if (ch === "\b") {
      this.cursorCol = Math.max(0, this.cursorCol - 1);
      this.wrapPending = false;
      return;
    }
    if (ch === "\t") {
      this.cursorCol = Math.min(this.cols - 1, (Math.floor(this.cursorCol / 8) + 1) * 8);
      return;
    }
    if (ch === "\x07") return;
    if (ch < " ") return;
    if (this.wrapPending) {
      this.cursorCol = 0;
      this.lineFeed();
      this.wrapPending = false;
    }
    this.grid[this.cursorRow][this.cursorCol] = { ch, sgr: this.sgr };
    if (this.cursorCol === this.cols - 1) this.wrapPending = true;
    else this.cursorCol += 1;
  }

  private lineFeed(): void {
    if (this.cursorRow === this.rows - 1) {
      this.scrollback.push(this.grid[0]);
      if (this.scrollback.length > this.historyLimit) this.scrollback.shift();
      this.grid.shift();
      this.grid.push(this.blankRow());
    } else {
      this.cursorRow += 1;
    }
    this.wrapPending = false;
  }

  private eraseDisplay(mode: number): void {
    if (mode === 2 || mode === 3) {
      if (mode === 3) this.scrollback = [];
      this.grid = this.blankGrid();
      return;
    }
    if (mode === 0) {
      this.eraseLine(0);
      for (let r = this.cursorRow + 1; r < this.rows; r += 1) this.grid[r] = this.blankRow();
      return;
    }
    if (mode === 1) {
      this.eraseLine(1);
      for (let r = 0; r < this.cursorRow; r += 1) this.grid[r] = this.blankRow();
    }
  }

  private eraseLine(mode: number): void {
    const row = this.grid[this.cursorRow];
    if (mode === 2) {
      this.grid[this.cursorRow] = this.blankRow();
      return;
    }
    if (mode === 0) {
      for (let c = this.cursorCol; c < this.cols; c += 1) row[c] = { ch: " ", sgr: "" };
      return;
    }
    if (mode === 1) {
      for (let c = 0; c <= this.cursorCol; c += 1) row[c] = { ch: " ", sgr: "" };
    }
  }

  private applySgr(params: number[]): void {
    if (params.includes(0) || params.length === 0) this.sgr = "";
    const kept = params.filter((value) => value !== 0);
    this.sgr = kept.join(";");
  }
}

function hexToRgb(color: string): string {
  const hex = color.replace("#", "");
  const full = hex.length === 3 ? hex.split("").map((c) => c + c).join("") : hex.padEnd(6, "0");
  const r = full.slice(0, 2);
  const g = full.slice(2, 4);
  const b = full.slice(4, 6);
  return `${r}${r}/${g}${g}/${b}${b}`;
}
