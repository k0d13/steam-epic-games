// Mirrored into the backend's plugin.log, which users can attach to an issue, unlike
// Steam's dev tools console

type Level = "INFO" | "WARN" | "ERROR";

const FLUSH_MS = 2000;
const MAX_LINE = 2000;

// Past this the call mostly waited for Millennium, which runs one plugin call at a time,
// so comparing it to the backend's own time shows how long
const SLOW_MS = 1000;

const CONSOLE = { INFO: console.info, WARN: console.warn, ERROR: console.error };

let queue: string[] = [];
let timer: ReturnType<typeof setTimeout> | undefined;

function describe(value: unknown) {
  if (value instanceof Error) return value.stack ?? `${value.name}: ${value.message}`;
  if (typeof value === "string") return value;
  try {
    return JSON.stringify(value) ?? String(value);
  } catch {
    return String(value);
  }
}

function flush() {
  timer = undefined;
  if (queue.length === 0) return;
  const batch = queue.join("\n");
  queue = [];
  // Not through the timed wrapper, or every flush would log itself
  writeLog(batch).catch((reason: unknown) => console.warn("Could not write the log", reason));
}

function write(level: Level, message: string, data: unknown[]) {
  CONSOLE[level](message, ...data);

  const text = [message, ...data.map(describe)].join(" ").replace(/\s*\r?\n\s*/g, " | ");
  queue.push(`${level} ${text.length > MAX_LINE ? `${text.slice(0, MAX_LINE)}...` : text}`);
  timer ??= setTimeout(flush, FLUSH_MS);
}

export function info(message: string, ...data: unknown[]) {
  write("INFO", message, data);
}

export function warn(message: string, ...data: unknown[]) {
  write("WARN", message, data);
}

export function error(message: string, ...data: unknown[]) {
  write("ERROR", message, data);
}

type Method = (...args: unknown[]) => Promise<unknown>;
const methods = backend as unknown as Record<string, Method>;
const writeLog = methods.WriteLog!;

// Every backend call, timed from here so the wait behind other plugins' calls counts too
export function instrument() {
  for (const [name, call] of Object.entries(methods)) {
    if (name === "WriteLog" || typeof call !== "function") continue;

    const timed: Method = async (...args) => {
      const started = Date.now();
      try {
        const result = await call(...args);
        const elapsed = Date.now() - started;
        if (elapsed >= SLOW_MS) warn(`${name} took ${elapsed}ms to answer`);
        return result;
      } catch (reason) {
        error(`${name} failed after ${Date.now() - started}ms`, reason);
        throw reason;
      }
    };

    try {
      methods[name] = timed;
    } catch (reason) {
      warn(`Could not time ${name}, so its slow calls go unlogged`, reason);
    }
  }

  window.addEventListener("beforeunload", flush, { once: true });
}
