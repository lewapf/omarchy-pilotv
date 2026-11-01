#!/usr/bin/env node
// PiloTV sidecar — wraps `androidtv-remote` (Android TV Remote v2 protocol).
// CLI: index.js <pair|session|discover> <ip> [arg]
// Talks to the QML host over stdin/stdout, one command/marker per line.

const fs = require("fs");
const os = require("os");
const path = require("path");
const readline = require("readline");
const net = require("net");
const tls = require("tls");
const protobuf = require("protobufjs");

// Debug log: Quickshell discards the sidecar's stderr, so everything worth
// seeing (library chatter, raw TV messages, text handling) goes to
// ~/.cache/pilotv/sidecar-<mode>.log, truncated each time the sidecar starts.
const LOG_DIR = path.join(process.env.XDG_CACHE_HOME || path.join(os.homedir(), ".cache"), "pilotv");
let logFd = null;
try {
  fs.mkdirSync(LOG_DIR, { recursive: true });
  logFd = fs.openSync(path.join(LOG_DIR, `sidecar-${process.argv[2] || "unknown"}.log`), "w");
} catch {}
function log(...args) {
  const line = `${new Date().toISOString()} ${args.map(String).join(" ")}\n`;
  if (logFd !== null) {
    try {
      fs.writeSync(logFd, line);
    } catch {}
  }
}

// stdout is the line protocol to the QML host. androidtv-remote logs every
// sent/received message with console.*, so route those to the debug log.
for (const level of ["log", "debug", "info", "warn", "error"]) {
  console[level] = (...args) => log(`[lib.${level}]`, ...args);
}

const { AndroidRemote, RemoteKeyCode, RemoteDirection } = require("androidtv-remote");

const REMOTE_PORT = 6466;

// Feature mask we announce in RemoteConfigure / RemoteSetActive. The library
// hardcodes 622 (KEY|IME|VOICE|POWER|VOLUME|APP_LINK, no PING). Announce what
// androidtvremote2 (Home Assistant's client, whose text input works) does:
// PING|KEY|IME|POWER|VOLUME|APP_LINK. Without a matching mask the TV may never
// send IME (text field) events.
const FEATURES = 1 | 2 | 4 | 32 | 64 | 512; // 615
{
  const { remoteMessageManager: rmm } = require("androidtv-remote/dist/remote/RemoteMessageManager.js");
  rmm.createRemoteConfigure = function () {
    return this.create({
      remoteConfigure: {
        code1: FEATURES,
        deviceInfo: {
          model: "PiloTV",
          vendor: "Omarchy",
          unknown1: 1,
          unknown2: "1",
          packageName: "pilotv",
          appVersion: "0.2.0",
        },
      },
    });
  };
  rmm.createRemoteSetActive = function () {
    return this.create({ remoteSetActive: { active: FEATURES } });
  };
}

const CERT_DIR = path.join(os.homedir(), ".config", "pilotv", "certs");

function certPathFor(ip) {
  const safe = ip.replace(/[^a-zA-Z0-9.-]/g, "_");
  return path.join(CERT_DIR, `${safe}.json`);
}

// The cert file holds the client's private key: keep it owner-only.
function lockDownCerts(file) {
  try {
    fs.chmodSync(CERT_DIR, 0o700);
  } catch {}
  if (file) {
    try {
      fs.chmodSync(file, 0o600);
    } catch {}
  }
}

function loadCert(ip) {
  try {
    const file = certPathFor(ip);
    const cert = JSON.parse(fs.readFileSync(file, "utf8"));
    lockDownCerts(file); // tighten certs written by older versions
    return cert;
  } catch {
    return null;
  }
}

function saveCert(ip, cert) {
  fs.mkdirSync(CERT_DIR, { recursive: true, mode: 0o700 });
  const file = certPathFor(ip);
  fs.writeFileSync(file, JSON.stringify(cert), { mode: 0o600 });
  lockDownCerts(file); // writeFileSync's mode only applies on create
}

// The TV no longer accepts this cert (unpaired on the TV side): drop it so
// the next connect goes through pairing instead of failing forever.
function forgetCert(ip) {
  try {
    fs.unlinkSync(certPathFor(ip));
    log("removed stale cert for", ip);
  } catch {}
}

function out(line) {
  log(">", line);
  process.stdout.write(line + "\n");
}

// TVs sometimes power-cycle their WiFi radio; poll real TCP connects until
// one succeeds (or deadline) so the TLS handshake starts during a live window.
function warmRoute(ip, port, deadline = 30000) {
  const start = Date.now();
  return new Promise((resolve, reject) => {
    function attempt() {
      const sock = net.createConnection({ host: ip, port, timeout: 1500 });
      const cleanup = () => {
        sock.removeAllListeners();
        sock.destroy();
      };
      sock.once("connect", () => {
        cleanup();
        resolve();
      });
      sock.once("error", () => {
        cleanup();
        retry();
      });
      sock.once("timeout", () => {
        cleanup();
        retry();
      });
    }
    function retry() {
      if (Date.now() - start > deadline) {
        reject(new Error(`warmRoute timeout on ${ip}:${port}`));
        return;
      }
      setTimeout(attempt, 500);
    }
    attempt();
  });
}


// ---------- Remote socket instrumentation ----------
//
// androidtv-remote@1.0.10 only parses a buffer when its first byte equals the
// remaining length: a message over 127 bytes (two-byte varint prefix) or two
// messages coalesced into one TCP read leave its buffer stuck for good, and
// the session then dies on ping timeout. IME messages from the TV (current
// app + focused text field) are the likeliest to cross that line.
//
// We wrap tls.connect for the remote port and put a proper length-delimited
// framer in front of the library's 'data' handler: each complete message is
// decoded here (for IME/app state the library ignores), and only non-IME
// messages with a one-byte prefix are forwarded to the library's handler.
//
// The library's bundled proto has an incomplete RemoteImeBatchEdit, so the
// IME messages are described here with the layout the Android TV Remote v2
// service actually uses.
const imeRoot = protobuf.parse(`
syntax = "proto3";
message RemoteAppInfo {
  string label = 10;
  string app_package = 12;
}
message RemoteTextFieldStatus {
  int32 counter_field = 1;
  string value = 2;
  int32 start = 3;
  int32 end = 4;
  int32 int5 = 5;
  string label = 6;
}
message RemoteImeKeyInject {
  RemoteAppInfo app_info = 1;
  RemoteTextFieldStatus text_field_status = 2;
}
message RemoteImeObject {
  int32 start = 1;
  int32 end = 2;
  string value = 3;
}
message RemoteEditInfo {
  int32 insert = 1;
  RemoteImeObject text_field_status = 2;
}
message RemoteImeBatchEdit {
  int32 ime_counter = 1;
  int32 field_counter = 2;
  repeated RemoteEditInfo edit_info = 3;
}
message RemoteImeShowRequest {
  RemoteTextFieldStatus remote_text_field_status = 2;
}
message RemoteMessage {
  RemoteImeKeyInject remote_ime_key_inject = 20;
  RemoteImeBatchEdit remote_ime_batch_edit = 21;
  RemoteImeShowRequest remote_ime_show_request = 22;
}
`).root;
const ImeMessage = imeRoot.lookupType("RemoteMessage");

const ime = {
  socket: null, // current TLS socket to the remote port
  imeCounter: null, // last counters seen from the TV; null = never seen
  fieldCounter: null,
  currentApp: "",
};

function readVarint(buf, offset) {
  let value = 0;
  let shift = 0;
  for (let i = offset; i < buf.length && i < offset + 5; i++) {
    value |= (buf[i] & 0x7f) << shift;
    if ((buf[i] & 0x80) === 0) return { value: value >>> 0, size: i - offset + 1 };
    shift += 7;
  }
  return null; // incomplete
}

// Returns true when the message was an IME message, which the library must
// not see: its proto describes RemoteEditInfo wrongly, so decoding a real
// batch edit throws mid-handler and leaves its buffer stuck.
function topLevelFields(body) {
  const fields = [];
  try {
    const r = protobuf.Reader.create(body);
    while (r.pos < r.len) {
      const tag = r.uint32();
      fields.push(tag >>> 3);
      r.skipType(tag & 7);
    }
  } catch {}
  return fields;
}

function observeMessage(body) {
  const fields = topLevelFields(body);
  const isPing = fields.length === 1 && fields[0] === 8;
  if (!isPing) log("< fields", fields.join(","), "hex", Buffer.from(body).toString("hex"));

  let msg;
  try {
    msg = ImeMessage.decode(body);
  } catch (err) {
    log("< ime decode failed:", err.message);
    return fields.some((f) => f >= 20 && f <= 22);
  }
  if (msg.remoteImeKeyInject || msg.remoteImeBatchEdit || msg.remoteImeShowRequest) {
    log("< ime", JSON.stringify(msg.toJSON()));
  }

  const inject = msg.remoteImeKeyInject;
  if (inject && inject.appInfo && inject.appInfo.appPackage && inject.appInfo.appPackage !== ime.currentApp) {
    ime.currentApp = inject.appInfo.appPackage;
    text.pending = "";
    out(`CURRENT_APP ${ime.currentApp}`);
  }

  const edit = msg.remoteImeBatchEdit;
  if (edit && (edit.imeCounter || edit.fieldCounter)) {
    const newField = edit.fieldCounter !== ime.fieldCounter;
    ime.imeCounter = edit.imeCounter;
    ime.fieldCounter = edit.fieldCounter;
    if (newField) {
      text.last = "";
      out("IME_FIELD");
    }
  }

  if (msg.remoteImeShowRequest) out("IME_SHOW");
  return Boolean(inject || edit || msg.remoteImeShowRequest);
}

function instrumentRemoteSocket(sock) {
  ime.socket = sock;
  ime.imeCounter = null;
  ime.fieldCounter = null;

  const originalOn = sock.on;
  sock.on = sock.addListener = function (event, listener) {
    if (event !== "data") return originalOn.call(this, event, listener);

    let pending = Buffer.alloc(0);
    return originalOn.call(this, "data", (chunk) => {
      pending = Buffer.concat([pending, chunk]);
      for (;;) {
        const len = readVarint(pending, 0);
        if (!len || pending.length < len.size + len.value) break;
        const whole = pending.subarray(0, len.size + len.value);
        pending = pending.subarray(len.size + len.value);

        const wasIme = observeMessage(whole.subarray(len.size));
        if (len.size === 1 && !wasIme) {
          try {
            listener(Buffer.from(whole));
          } catch (err) {
            process.stderr.write(`library handler threw: ${err && err.message}\n`);
          }
        }
      }
    });
  };
}

const originalTlsConnect = tls.connect;
tls.connect = function (...args) {
  const sock = originalTlsConnect.apply(this, args);
  const opts = args.find((a) => a && typeof a === "object");
  if (opts && Number(opts.port) === REMOTE_PORT) instrumentRemoteSocket(sock);
  return sock;
};

// ---------- Text input ----------
//
// The host sends the full desired value of the text box (`TEXT <value>`).
// When the TV has told us about a focused text field (IME counters seen) we
// set the field's value in one IME batch edit, which handles any Unicode.
// Otherwise we fall back to per-character key presses: diff against what we
// last typed, KEYCODE_DEL for removed characters, a keycode per added one
// (ASCII only, and no capitals: key events carry no shift state).

const text = { last: "", pending: "" };

// YouTube's search screen draws its own keyboard: it sends no IME events and
// ignores letter key presses. A search deep link does work, so in YouTube the
// box collects the query and SUBMIT opens the results page.
//
// Both YouTube and SmartTube claim https://youtube.com links (the TV shows a
// chooser unless a default is set), and the remote protocol rejects intent:
// URIs, so each app gets a link only it resolves: https for YouTube (set as
// the youtube.com default on the TV), youtube:// for SmartTube.
const SEARCH_LINKS = {
  "com.google.android.youtube.tv": "https://www.youtube.com/results?search_query=",
  "org.smarttube.stable": "youtube://www.youtube.com/results?search_query=",
  "org.smarttube.beta": "youtube://www.youtube.com/results?search_query=",
};

function youtubeMode() {
  return Boolean(SEARCH_LINKS[ime.currentApp]) && ime.imeCounter === null;
}

function handleSubmit(remote) {
  const query = text.pending.trim();
  if (youtubeMode() && query) {
    const link = SEARCH_LINKS[ime.currentApp] + encodeURIComponent(query);
    log("youtube search", link);
    remote.sendAppLink(link);
    out("TEXT_SENT youtube");
  } else {
    remote.sendKey(RemoteKeyCode.KEYCODE_ENTER, RemoteDirection.SHORT);
    out("KEY_SENT");
  }
  text.pending = "";
  text.last = "";
}

const CHAR_KEYS = {
  " ": "KEYCODE_SPACE",
  ".": "KEYCODE_PERIOD",
  ",": "KEYCODE_COMMA",
  "-": "KEYCODE_MINUS",
  "=": "KEYCODE_EQUALS",
  "/": "KEYCODE_SLASH",
  "@": "KEYCODE_AT",
  "+": "KEYCODE_PLUS",
  ";": "KEYCODE_SEMICOLON",
  "'": "KEYCODE_APOSTROPHE",
  "[": "KEYCODE_LEFT_BRACKET",
  "]": "KEYCODE_RIGHT_BRACKET",
  "\\": "KEYCODE_BACKSLASH",
  "`": "KEYCODE_GRAVE",
  "*": "KEYCODE_STAR",
  "#": "KEYCODE_POUND",
};

function keycodeForChar(ch) {
  const lower = ch.toLowerCase();
  if (lower >= "a" && lower <= "z") return RemoteKeyCode[`KEYCODE_${lower.toUpperCase()}`];
  if (ch >= "0" && ch <= "9") return RemoteKeyCode[`KEYCODE_${ch}`];
  const name = CHAR_KEYS[ch];
  return name ? RemoteKeyCode[name] : undefined;
}

function sendImeValue(value) {
  const cursor = Math.max(value.length - 1, 0);
  log("ime send counters", ime.imeCounter, ime.fieldCounter, JSON.stringify(value));
  const payload = {
    remoteImeBatchEdit: {
      imeCounter: ime.imeCounter,
      fieldCounter: ime.fieldCounter,
      editInfo: [{ insert: 1, textFieldStatus: { start: cursor, end: cursor, value } }],
    },
  };
  ime.socket.write(ImeMessage.encodeDelimited(ImeMessage.create(payload)).finish());
}

// Returns what actually reached the TV: characters with no keycode are
// dropped, so the next diff compares against the TV's real field content.
function sendTextByKeys(remote, value) {
  const all = Array.from(value);
  const next = all.filter((ch) => keycodeForChar(ch) !== undefined);
  const skipped = all.filter((ch) => keycodeForChar(ch) === undefined);
  const prev = Array.from(text.last);
  let common = 0;
  while (common < prev.length && common < next.length && prev[common] === next[common]) common++;

  for (let i = common; i < prev.length; i++) remote.sendKey(RemoteKeyCode.KEYCODE_DEL, RemoteDirection.SHORT);
  for (const ch of next.slice(common)) remote.sendKey(keycodeForChar(ch), RemoteDirection.SHORT);

  if (skipped.length) out(`TEXT_SKIPPED ${[...new Set(skipped)].join("")}`);
  return next.join("");
}

function handleText(remote, value) {
  value = value.replace(/[\r\n]/g, "");
  log("TEXT from host", JSON.stringify(value), "last", JSON.stringify(text.last));
  if (youtubeMode()) {
    text.pending = value;
    out("TEXT_PENDING youtube");
    return;
  }
  if (value === text.last) return;

  const imeReady = ime.socket && !ime.socket.destroyed && ime.imeCounter !== null && ime.fieldCounter !== null;
  if (imeReady && value !== "") {
    sendImeValue(value);
    text.last = value;
    out("TEXT_SENT ime");
  } else {
    // Clearing goes through DEL presses even with IME: an empty batch edit
    // isn't a reliable "clear" across TV builds.
    text.last = sendTextByKeys(remote, value);
    out("TEXT_SENT keys");
  }
}

async function cmdPair(ip) {
  await warmRoute(ip, 6467).catch(() => {}); // best-effort warm-up, proceed regardless

  const remote = new AndroidRemote(ip, {
    pairing_port: 6467,
    remote_port: 6466,
    service_name: "pilotv",
  });

  remote.on("secret", () => {
    out("PIN_REQUESTED");
    const rl = readline.createInterface({ input: process.stdin });
    rl.once("line", async (pin) => {
      rl.close();
      remote.sendCode(pin.trim());
    });
  });

  remote.on("error", (err) => {
    out(`ERROR ${String(err && err.message ? err.message : err).replace(/\s+/g, " ")}`);
  });

  // The lib's own `.start()` promise isn't reliably resolved on pairing success,
  // so poll remoteManager readiness instead.
  const pollForSuccess = () =>
    new Promise((resolve, reject) => {
      const timer = setInterval(() => {
        if (remote.remoteManager) {
          clearInterval(timer);
          resolve();
        }
      }, 200);
      setTimeout(() => {
        clearInterval(timer);
        reject(new Error("pairing timed out"));
      }, 30000);
    });

  try {
    remote.start().catch(() => {}); // errors surface via 'error' event / poll timeout
    await pollForSuccess();
    saveCert(ip, remote.getCertificate());
    out("PAIR_SUCCESS");
    process.exit(0);
  } catch (err) {
    out(`ERROR ${err.message}`);
    process.exit(1);
  }
}

async function cmdSession(ip) {
  const cert = loadCert(ip);
  if (!cert) {
    out("ERROR not paired");
    process.exit(1);
  }

  await warmRoute(ip, 6466).catch(() => {});

  const remote = new AndroidRemote(ip, {
    pairing_port: 6467,
    remote_port: 6466,
    service_name: "pilotv",
    cert,
  });

  remote.on("powered", (powered) => out(`POWERED ${powered ? "true" : "false"}`));
  remote.on("volume", (v) => out(`VOLUME ${v.level | 0} ${v.maximum | 0} ${v.muted ? "true" : "false"}`));
  remote.on("error", (err) => out(`ERROR ${String(err && err.message ? err.message : err).replace(/\s+/g, " ")}`));
  remote.on("unpaired", () => {
    forgetCert(ip);
    out("UNPAIRED");
    process.exit(1);
  });

  const ready = new Promise((resolve, reject) => {
    remote.on("ready", () => {
      // Small settle delay: TV needs a beat after 'ready' before it reliably
      // accepts key/app commands.
      setTimeout(resolve, 2000);
    });
    setTimeout(() => reject(new Error("session ready timed out")), 10000);
  });

  try {
    remote.start().catch(() => {});
    await ready;
    out("SESSION_READY");
  } catch (err) {
    out(`ERROR ${err.message}`);
    process.exit(1);
  }

  const rl = readline.createInterface({ input: process.stdin });
  rl.on("line", (line) => {
    const spaceIdx = line.indexOf(" ");
    const type = spaceIdx === -1 ? line : line.slice(0, spaceIdx);
    const payload = spaceIdx === -1 ? "" : line.slice(spaceIdx + 1);

    if (type === "KEY") {
      const code = RemoteKeyCode[payload];
      if (code === undefined) {
        out(`ERROR unknown keycode ${payload}`);
        return;
      }
      remote.sendKey(code, RemoteDirection.SHORT);
      out("KEY_SENT");
    } else if (type === "APP") {
      remote.sendAppLink(payload);
      out("APP_SENT");
    } else if (type === "TEXT") {
      handleText(remote, payload);
    } else if (type === "SUBMIT") {
      handleSubmit(remote);
    } else if (type === "TEXT_RESET") {
      // Host cleared its box without wanting the TV field cleared (e.g. after Enter).
      text.last = "";
    }
  });
  rl.on("close", () => process.exit(0));
}

async function cmdDiscover() {
  const { Bonjour } = require("bonjour-service");
  const bonjour = new Bonjour();
  const seen = new Set();

  const browser = bonjour.find({ type: "androidtvremote2" }, (service) => {
    const addr = (service.addresses || []).find((a) => net.isIPv4(a));
    if (!addr || seen.has(addr)) return;
    seen.add(addr);
    out(`FOUND ${addr} ${service.name || addr}`);
  });

  setTimeout(() => {
    browser.stop();
    bonjour.destroy();
    out("DISCOVER_DONE");
    process.exit(0);
  }, 4000);
}

async function main() {
  const [, , mode, ip] = process.argv;
  if (mode === "pair" && ip) return cmdPair(ip);
  if (mode === "session" && ip) return cmdSession(ip);
  if (mode === "discover") return cmdDiscover();
  process.stderr.write("usage: index.js <pair|session|discover> <ip>\n");
  process.exit(2);
}

if (require.main === module) main();

module.exports = { readVarint, instrumentRemoteSocket, keycodeForChar, handleText, handleSubmit, ime, text, ImeMessage };
