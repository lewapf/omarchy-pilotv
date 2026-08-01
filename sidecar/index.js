#!/usr/bin/env node
// PiloTV sidecar — wraps `androidtv-remote` (Android TV Remote v2 protocol).
// CLI: index.js <pair|session|discover> <ip> [arg]
// Talks to the Rust host over stdin/stdout, one command/marker per line.

const fs = require("fs");
const os = require("os");
const path = require("path");
const readline = require("readline");
const net = require("net");
const { AndroidRemote, RemoteKeyCode, RemoteDirection } = require("androidtv-remote");

const CERT_DIR = path.join(os.homedir(), ".config", "pilotv", "certs");

function certPathFor(ip) {
  const safe = ip.replace(/[^a-zA-Z0-9.-]/g, "_");
  return path.join(CERT_DIR, `${safe}.json`);
}

function loadCert(ip) {
  try {
    return JSON.parse(fs.readFileSync(certPathFor(ip), "utf8"));
  } catch {
    return null;
  }
}

function saveCert(ip, cert) {
  fs.mkdirSync(CERT_DIR, { recursive: true });
  fs.writeFileSync(certPathFor(ip), JSON.stringify(cert));
}

function out(line) {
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
  // so poll remoteManager readiness instead (mirrors upstream project's approach).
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
  remote.on("error", (err) => out(`ERROR ${String(err && err.message ? err.message : err).replace(/\s+/g, " ")}`));
  remote.on("unpaired", () => {
    out("ERROR unpaired");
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
    }
    // No TEXT command: androidtv-remote@1.0.10 doesn't expose a sendText API
    // (only sendKey/sendAppLink) — text input is out of scope until we find
    // a working approach (likely per-character KEYCODE_* sends).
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

main();
