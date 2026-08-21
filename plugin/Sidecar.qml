import QtQuick
import Quickshell
import Quickshell.Io

// Owns the `atv-remote` child processes and the connection state machine.
// This is a straight port of src-tauri/src/lib.rs + dist/app.js's connectFlow:
// the sidecar's line-based stdin/stdout protocol is unchanged, only the host
// spawning it moved from Rust to Quickshell's Process element.
Item {
  id: root
  visible: false

  property string projectRoot: "~/Projects/pilotv-omarchy"
  readonly property string home: Quickshell.env("HOME") || ""

  // "setup" | "discovering" | "pairing" | "connecting" | "connected" | "reconnecting" | "error"
  property string phase: "setup"
  property string ip: ""
  property string lastIp: ""
  property string errorMessage: ""
  property var discovered: []
  property string pendingPairIp: ""
  property bool keepAlive: false
  property bool tvPowered: false

  function resolvePath(p) {
    if (p && p.indexOf("~") === 0) return root.home + p.substring(1)
    return p
  }

  readonly property string resolvedSidecarPath: resolvePath(root.projectRoot) + "/sidecar/index.js"

  // Mirrors has_cert()'s sanitizing in src-tauri/src/lib.rs so both sides
  // agree on where a given TV's paired cert lives.
  function safeIp(value) {
    return String(value || "").replace(/[^A-Za-z0-9.-]/g, "_")
  }

  readonly property string certsDir: root.home + "/.config/pilotv/certs"

  function certPathFor(value) {
    return root.certsDir + "/" + root.safeIp(value) + ".json"
  }

  FileView {
    id: lastIpFile
    path: root.home + "/.config/pilotv/quickshell-last-ip"
    watchChanges: false
    printErrors: false
    onLoaded: {
      var value = text().trim()
      if (value) {
        root.lastIp = value
        root.ip = value
      }
    }
  }

  function rememberIp(value) {
    root.lastIp = value
    lastIpFile.setText(value + "\n")
  }

  // ---------- Discovery: `atv-remote discover` ----------

  Process {
    id: discoverProc
    running: false
    property var found: []
    command: ["node", root.resolvedSidecarPath, "discover"]

    onRunningChanged: if (running) found = []

    stdout: SplitParser {
      onRead: function(line) {
        if (line.indexOf("FOUND ") === 0) {
          var rest = line.substring(6)
          var sp = rest.indexOf(" ")
          if (sp > 0) {
            discoverProc.found = discoverProc.found.concat([{ ip: rest.substring(0, sp), name: rest.substring(sp + 1) }])
          }
        }
      }
    }

    onExited: {
      root.discovered = discoverProc.found
      if (root.phase === "discovering") root.phase = "setup"
    }
  }

  function discover() {
    if (discoverProc.running) return
    root.phase = "discovering"
    root.discovered = []
    discoverProc.running = true
  }

  // ---------- Cert check: mirrors has_cert() ----------

  Process {
    id: certCheckProc
    running: false
    property string checkedIp: ""

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.onCertChecked(certCheckProc.checkedIp, text.trim() === "yes")
    }
  }

  // Reuse a cached cert if we have one — pairing always re-negotiates and
  // pops a fresh PIN prompt on the TV, so only go through it when needed.
  function connectFlow(targetIp) {
    if (!targetIp) return
    root.ip = targetIp
    root.errorMessage = ""
    certCheckProc.checkedIp = targetIp
    var escaped = root.certPathFor(targetIp).replace(/'/g, "'\\''")
    certCheckProc.command = ["bash", "-c", "test -f '" + escaped + "' && echo yes || echo no"]
    certCheckProc.running = true
  }

  function onCertChecked(targetIp, hasCert) {
    if (hasCert) {
      root.phase = "connecting"
      root.startSession(targetIp)
    } else {
      root.startPairing(targetIp)
    }
  }

  // ---------- Pairing: `atv-remote pair <ip>` ----------

  Process {
    id: pairProc
    stdinEnabled: true
    running: false

    stdout: SplitParser {
      onRead: function(line) {
        if (line === "PIN_REQUESTED") {
          root.phase = "pairing"
        } else if (line === "PAIR_SUCCESS") {
          root.phase = "connecting"
          root.startSession(root.pendingPairIp)
        } else if (line.indexOf("ERROR ") === 0) {
          root.errorMessage = line.substring(6)
          root.phase = "error"
        }
      }
    }

    onExited: function(exitCode) {
      if (exitCode !== 0 && root.phase === "pairing") {
        root.errorMessage = "Pairing failed"
        root.phase = "error"
      }
    }
  }

  function startPairing(targetIp) {
    root.pendingPairIp = targetIp
    root.errorMessage = ""
    pairProc.command = ["node", root.resolvedSidecarPath, "pair", targetIp]
    pairProc.running = true
  }

  function submitPin(pin) {
    if (!pairProc.running || !pin) return
    pairProc.write(pin + "\n")
  }

  function cancelPairing() {
    root.pendingPairIp = ""
    if (pairProc.running) pairProc.running = false
    root.phase = "setup"
  }

  // ---------- Session: `atv-remote session <ip>` ----------
  // Long-lived, respawned on death while keepAlive holds — mirrors
  // supervise_session() in src-tauri/src/lib.rs.

  Process {
    id: sessionProc
    stdinEnabled: true
    running: false

    stdout: SplitParser {
      onRead: function(line) {
        if (line === "SESSION_READY") {
          root.phase = "connected"
          root.rememberIp(root.ip)
        } else if (line.indexOf("POWERED ") === 0) {
          root.tvPowered = line.substring(8) === "true"
        } else if (line.indexOf("ERROR ") === 0) {
          root.errorMessage = line.substring(6)
        }
      }
    }

    onExited: {
      if (root.keepAlive) {
        root.phase = "reconnecting"
        sessionRespawn.restart()
      } else {
        root.phase = "setup"
      }
    }
  }

  Timer {
    id: sessionRespawn
    interval: 2000
    repeat: false
    onTriggered: if (root.keepAlive) root.startSession(root.ip)
  }

  function startSession(targetIp) {
    root.ip = targetIp
    root.keepAlive = true
    if (sessionProc.running) sessionProc.running = false
    sessionProc.command = ["node", root.resolvedSidecarPath, "session", targetIp]
    sessionProc.running = true
  }

  function disconnect() {
    root.keepAlive = false
    sessionRespawn.stop()
    if (sessionProc.running) sessionProc.running = false
    root.phase = "setup"
  }

  function sendKey(key) {
    if (!sessionProc.running || root.phase !== "connected") return
    sessionProc.write("KEY " + key + "\n")
  }

  function launchApp(url) {
    if (!sessionProc.running || root.phase !== "connected") return
    sessionProc.write("APP " + url + "\n")
  }
}
