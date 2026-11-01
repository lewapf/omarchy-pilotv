import QtQuick
import Quickshell
import Quickshell.Io

// Owns the sidecar child processes (sidecar/index.js) and the connection
// state machine. Talks to it over a line-based stdin/stdout protocol.
Item {
  id: root
  visible: false

  readonly property string home: Quickshell.env("HOME") || ""
  readonly property string resolvedSidecarPath: String(Qt.resolvedUrl("sidecar/index.js")).replace(/^file:\/\//, "")

  // "setup" | "discovering" | "pairing" | "connecting" | "connected" | "reconnecting" | "error"
  property string phase: "setup"
  property string ip: ""
  property string lastIp: ""
  property string errorMessage: ""
  property var discovered: []
  property string pendingPairIp: ""
  property bool keepAlive: false
  property bool tvPowered: false
  property int volumeLevel: -1
  property int volumeMax: 0
  property bool volumeMuted: false
  property string currentApp: ""
  // The TV reported a focused text field (IME counters seen this session).
  property bool imeActive: false

  // Emitted when the TV opens its keyboard or focuses a new text field.
  signal textFieldFocused()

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

  // ---------- Discovery: `sidecar/index.js discover` ----------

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

  // ---------- Cert check ----------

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
    root.respawnAttempts = 0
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

  // ---------- Pairing: `sidecar/index.js pair <ip>` ----------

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

  // ---------- Session: `sidecar/index.js session <ip>` ----------
  // Long-lived, respawned on death while keepAlive holds.

  Process {
    id: sessionProc
    stdinEnabled: true
    running: false

    stdout: SplitParser {
      onRead: function(line) {
        if (line === "SESSION_READY") {
          root.phase = "connected"
          root.respawnAttempts = 0
          root.errorMessage = ""
          root.rememberIp(root.ip)
        } else if (line === "UNPAIRED") {
          // The sidecar already deleted the stale cert; re-pair once it exits.
          root.keepAlive = false
          root.repairOnExit = true
        } else if (line.indexOf("POWERED ") === 0) {
          root.tvPowered = line.substring(8) === "true"
        } else if (line.indexOf("VOLUME ") === 0) {
          var parts = line.substring(7).split(" ")
          // Some TVs (TCL with external audio) report no level/max at all.
          root.volumeMax = parseInt(parts[1], 10)
          root.volumeLevel = root.volumeMax > 0 ? parseInt(parts[0], 10) : -1
          root.volumeMuted = parts[2] === "true"
        } else if (line.indexOf("CURRENT_APP ") === 0) {
          root.currentApp = line.substring(12)
        } else if (line === "IME_FIELD" || line === "IME_SHOW") {
          root.imeActive = true
          root.textFieldFocused()
        } else if (line.indexOf("ERROR ") === 0) {
          root.showSessionError(line.substring(6))
        }
      }
    }

    onExited: {
      root.imeActive = false
      if (root.repairOnExit) {
        root.repairOnExit = false
        root.respawnAttempts = 0
        root.phase = "setup"
        root.startPairing(root.ip)
      } else if (root.keepAlive && root.respawnAttempts < root.maxRespawnAttempts) {
        // Exponential backoff: 2s, 4s, 8s … capped at 60s.
        sessionRespawn.interval = Math.min(2000 * Math.pow(2, root.respawnAttempts), 60000)
        root.respawnAttempts++
        root.phase = "reconnecting"
        sessionRespawn.restart()
      } else if (root.keepAlive) {
        root.keepAlive = false
        root.respawnAttempts = 0
        root.errorMessage = "TV unreachable, stopped reconnecting"
        root.phase = "error"
      } else {
        root.phase = "setup"
      }
    }
  }

  // Reconnect bookkeeping: attempts since the last live session, and a flag
  // set when the TV reports this client unpaired.
  property int respawnAttempts: 0
  readonly property int maxRespawnAttempts: 8
  property bool repairOnExit: false

  Timer {
    id: sessionRespawn
    interval: 2000
    repeat: false
    onTriggered: if (root.keepAlive) root.startSession(root.ip)
  }

  // Errors reported while a session is live are shown briefly under the
  // remote; the "error" phase keeps its message until the next action.
  function showSessionError(message) {
    root.errorMessage = message
    sessionErrorClear.restart()
  }

  Timer {
    id: sessionErrorClear
    interval: 5000
    repeat: false
    onTriggered: if (root.phase !== "error") root.errorMessage = ""
  }

  function startSession(targetIp) {
    if (targetIp !== root.ip) root.respawnAttempts = 0
    root.ip = targetIp
    root.keepAlive = true
    if (sessionProc.running) sessionProc.running = false
    sessionProc.command = ["node", root.resolvedSidecarPath, "session", targetIp]
    sessionProc.running = true
  }

  function disconnect() {
    root.keepAlive = false
    root.respawnAttempts = 0
    sessionRespawn.stop()
    if (sessionProc.running) sessionProc.running = false
    root.phase = "setup"
  }

  function sendKey(key) {
    if (!sessionProc.running || root.phase !== "connected") return
    sessionProc.write("KEY " + key + "\n")
  }

  // Full desired value of the TV's focused text field; the sidecar works out
  // whether to set it via IME or replay the difference as key presses.
  function sendText(value) {
    if (!sessionProc.running || root.phase !== "connected") return
    sessionProc.write("TEXT " + String(value).replace(/[\r\n]/g, "") + "\n")
  }

  // Enter in the type box: KEYCODE_ENTER normally, a search deep link in
  // YouTube (whose own keyboard ignores typed text).
  function submitText() {
    if (!sessionProc.running || root.phase !== "connected") return
    sessionProc.write("SUBMIT\n")
  }

  readonly property bool youtubeSearchMode: !root.imeActive && (root.currentApp === "com.google.android.youtube.tv"
    || root.currentApp === "org.smarttube.stable" || root.currentApp === "org.smarttube.beta")

  function launchApp(url) {
    if (!sessionProc.running || root.phase !== "connected") return
    sessionProc.write("APP " + url + "\n")
  }
}
