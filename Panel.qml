import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// Bar icon + popup. All TV protocol logic lives in the sibling Sidecar
// item; this file is presentation only.
Panel {
  id: root
  moduleName: "pilotv"
  ipcTarget: "pilotv"

  Sidecar {
    id: remote
  }

  readonly property bool isConnected: remote.phase === "connected"
  // Remote layout renders as soon as a session is being established, not just
  // once it's live — sendKey/launchApp on Sidecar already no-op until
  // "connected", so showing the buttons early is inert, just less jarring.
  readonly property bool showRemote: root.isConnected || remote.phase === "connecting" || remote.phase === "reconnecting"

  function statusText() {
    switch (remote.phase) {
      case "connected": return remote.ip
      case "connecting": return "Connecting · " + remote.ip
      case "reconnecting": return "Reconnecting · " + remote.ip
      case "discovering": return "Scanning…"
      case "pairing": return "Pairing · " + remote.pendingPairIp
      case "error": return remote.errorMessage || "Error"
      default: return remote.lastIp ? "Not connected" : "No TV paired yet"
    }
  }

  // Lets a physical keyboard act as a remote once this panel is open and connected.
  function sendMappedKey(event) {
    var map = {}
    map[Qt.Key_Up] = "KEYCODE_DPAD_UP"
    map[Qt.Key_Down] = "KEYCODE_DPAD_DOWN"
    map[Qt.Key_Left] = "KEYCODE_DPAD_LEFT"
    map[Qt.Key_Right] = "KEYCODE_DPAD_RIGHT"
    map[Qt.Key_Return] = "KEYCODE_DPAD_CENTER"
    map[Qt.Key_Enter] = "KEYCODE_DPAD_CENTER"
    map[Qt.Key_Backspace] = "KEYCODE_BACK"
    map[Qt.Key_Space] = "KEYCODE_MEDIA_PLAY_PAUSE"
    map[Qt.Key_Plus] = "KEYCODE_VOLUME_UP"
    map[Qt.Key_Equal] = "KEYCODE_VOLUME_UP"
    map[Qt.Key_Minus] = "KEYCODE_VOLUME_DOWN"
    map[Qt.Key_M] = "KEYCODE_MUTE"
    map[Qt.Key_H] = "KEYCODE_HOME"
    map[Qt.Key_P] = "KEYCODE_POWER"
    map[Qt.Key_I] = "KEYCODE_INFO"

    var code = map[event.key]
    if (!code) return false
    remote.sendKey(code)
    return true
  }

  // Friendly names for the packages the TV reports as foreground app.
  function appLabel(pkg) {
    var known = {
      "com.google.android.youtube.tv": "YouTube",
      "com.google.android.youtube.tvkids": "YouTube Kids",
      "org.smarttube.stable": "SmartTube",
      "org.smarttube.beta": "SmartTube",
      "com.netflix.ninja": "Netflix",
      "com.amazon.amazonvideo.livingroom": "Prime Video",
      "com.spotify.tv.android": "Spotify",
      "com.disney.disneyplus": "Disney+",
      "com.google.android.apps.tv.launcherx": "Home",
      "com.google.android.tvlauncher": "Home",
      "com.android.vending": "Play Store",
      "com.plexapp.android": "Plex",
      "org.xbmc.kodi": "Kodi"
    }
    if (!pkg) return ""
    if (known[pkg]) return known[pkg]
    var tail = pkg.split(".").pop()
    return tail.charAt(0).toUpperCase() + tail.slice(1)
  }

  function nowPlayingText() {
    var bits = []
    var app = root.appLabel(remote.currentApp)
    if (app) bits.push(app)
    if (remote.volumeMuted) bits.push("Muted")
    else if (remote.volumeLevel >= 0) bits.push("Vol " + remote.volumeLevel + (remote.volumeMax > 0 && remote.volumeMax !== 100 ? "/" + remote.volumeMax : ""))
    return bits.join("  ·  ")
  }

  // The key that jumped into the box (/ or t) still gets delivered to it;
  // swallow that one character.
  property string typeSwallow: ""

  function focusTyping(viaKey) {
    if (!root.isConnected) return
    root.typeSwallow = viaKey || ""
    typeField.forceActiveFocus()
    Qt.callLater(function() { root.typeSwallow = "" })
  }

  // Programmatic clears of typeField must not be mirrored to the TV.
  property bool typeSilent: false

  function clearTypeField() {
    root.typeSilent = true
    typeField.text = ""
    root.typeSilent = false
    typeDebounce.stop()
  }

  function flushTyping() {
    if (typeDebounce.running) {
      typeDebounce.stop()
      remote.sendText(typeField.text)
    }
  }

  Timer {
    id: typeDebounce
    interval: 180
    repeat: false
    onTriggered: remote.sendText(typeField.text)
  }

  Connections {
    target: remote
    function onTextFieldFocused() {
      root.clearTypeField()
      if (root.opened) root.focusTyping()
    }
  }

  function submitIp() {
    var value = ipField.text.trim()
    if (value !== "") remote.connectFlow(value)
  }

  function submitPin() {
    remote.submitPin(pinField.text.trim())
    pinField.text = ""
  }

  // Button text has no elide/wrap of its own, so truncate a long
  // mDNS-advertised TV name before it overflows the button.
  function discoveredLabel(name, ip) {
    var n = String(name || ip || "")
    var max = 20
    if (n.length > max) n = n.substring(0, max - 1) + "…"
    return n
  }

  onOpenedChanged: {
    if (opened) {
      cursorActive = false
      if (remote.phase === "setup") {
        if (remote.lastIp) remote.connectFlow(remote.lastIp)
        else remote.discover()
      }
    }
  }

  property bool cursorActive: false

  visible: true
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰻅"
    tooltipText: "PiloTV — " + root.statusText()
    onPressed: function(b) { root.toggle() }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(260))
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      // Without this the catcher's own handler eats h/j/k/l/x, Space and
      // Enter before a focused text field sees them.
      blocked: ipField.activeFocus || pinField.activeFocus || typeField.activeFocus

      Keys.priority: Keys.BeforeItem
      Keys.onPressed: function(event) {
        if (root.isConnected && !keyCatcher.blocked) {
          if (event.text === "/" || event.key === Qt.Key_T) {
            root.focusTyping(event.text)
            event.accepted = true
          } else if (root.sendMappedKey(event)) {
            event.accepted = true
          }
        }
      }

      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(10)

        // ---------- Hero ----------
        // Hidden once connected: the IP already shows inline with Disconnect
        // at the bottom of the remote controls, so this would just double it.
        Item {
          width: parent.width
          implicitHeight: heroIcon.implicitHeight
          visible: !root.showRemote

          Text {
            id: heroIcon
            text: "󰻅"
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.title
            color: root.bar.foreground
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            text: root.statusText()
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            horizontalAlignment: Text.AlignHCenter
            anchors.left: heroIcon.right
            anchors.leftMargin: Style.space(8)
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
          }
        }

        PanelSeparator { foreground: root.bar.foreground; visible: !root.showRemote }

        // ---------- Setup: IP entry + discovery ----------
        Column {
          width: parent.width
          spacing: Style.space(10)
          visible: remote.phase === "setup" || remote.phase === "discovering" || remote.phase === "error"

          Row {
            width: parent.width
            spacing: Style.space(6)

            TextField {
              id: ipField
              width: parent.width - connectBtn.width - parent.spacing
              placeholderText: "TV IP address"
              foreground: root.bar.foreground
              onAccepted: root.submitIp()
              Component.onCompleted: text = remote.lastIp
            }

            Button {
              id: connectBtn
              text: "Connect"
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
              bordered: true
              onClicked: root.submitIp()
            }
          }

          Button {
            width: parent.width
            text: remote.phase === "discovering" ? "Scanning…" : "Scan for TVs"
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
            bordered: true
            onClicked: remote.discover()
          }

          Text {
            visible: remote.phase === "error"
            width: parent.width
            text: remote.errorMessage
            color: "#e06c75"
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
            horizontalAlignment: Text.AlignHCenter
          }

          Column {
            width: parent.width
            spacing: Style.space(4)
            visible: remote.discovered.length > 0

            PanelSectionHeader {
              text: "DISCOVERED"
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
            }

            Repeater {
              model: remote.discovered
              Button {
                required property var modelData
                width: parent.width
                text: root.discoveredLabel(modelData.name, modelData.ip)
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                bordered: true
                onClicked: remote.connectFlow(modelData.ip)
              }
            }
          }
        }

        // ---------- Pairing ----------
        Column {
          width: parent.width
          spacing: Style.space(10)
          visible: remote.phase === "pairing"

          Text {
            width: parent.width
            text: "Enter the pairing code shown on the TV"
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
            horizontalAlignment: Text.AlignHCenter
          }

          TextField {
            id: pinField
            width: parent.width
            placeholderText: "000000"
            maximumLength: 6
            foreground: root.bar.foreground
            onAccepted: root.submitPin()
          }

          Row {
            width: parent.width
            spacing: Style.space(6)

            Button {
              width: (parent.width - parent.spacing) / 2
              text: "Cancel"
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
              bordered: true
              onClicked: remote.cancelPairing()
            }

            Button {
              width: (parent.width - parent.spacing) / 2
              text: "Submit"
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
              bordered: true
              onClicked: root.submitPin()
            }
          }
        }

        // ---------- Connecting / reconnecting ----------
        Text {
          width: parent.width
          visible: remote.phase === "connecting" || remote.phase === "reconnecting"
          text: remote.phase === "connecting" ? "Connecting…" : "Reconnecting…"
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
          horizontalAlignment: Text.AlignHCenter
        }

        // ---------- Remote controls ----------
        Column {
          id: remoteControls
          width: parent.width
          spacing: Style.space(8)
          visible: root.showRemote

          readonly property real btnSize: Style.space(30)
          readonly property real colWidth: (width - Style.space(4) * 2) / 3
          readonly property real colWidth4: (width - Style.space(4) * 3) / 4

          // Two 4-column strips (power/volume, media) sandwich the 3-column
          // d-pad; the d-pad's corners carry home/settings/back/info.
          Grid {
            width: parent.width
            columns: 4
            rowSpacing: Style.space(4)
            columnSpacing: Style.space(4)

            RemoteButton { width: remoteControls.colWidth4; text: "PWR"; foreground: "#e06c75"; onClicked: remote.sendKey("KEYCODE_POWER") }
            RemoteButton { width: remoteControls.colWidth4; text: "VOL-"; onClicked: remote.sendKey("KEYCODE_VOLUME_DOWN") }
            RemoteButton { width: remoteControls.colWidth4; text: "MUTE"; onClicked: remote.sendKey("KEYCODE_MUTE") }
            RemoteButton { width: remoteControls.colWidth4; text: "VOL+"; onClicked: remote.sendKey("KEYCODE_VOLUME_UP") }
          }

          Grid {
            width: parent.width
            columns: 3
            rowSpacing: Style.space(4)
            columnSpacing: Style.space(4)

            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "HOME"; onClicked: remote.sendKey("KEYCODE_HOME") }
            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "UP"; onClicked: remote.sendKey("KEYCODE_DPAD_UP") }
            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "SET"; onClicked: remote.sendKey("KEYCODE_SETTINGS") }

            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "LEFT"; onClicked: remote.sendKey("KEYCODE_DPAD_LEFT") }
            RemoteButton {
              width: remoteControls.colWidth; height: remoteControls.btnSize
              text: "OK"; selected: true
              onClicked: remote.sendKey("KEYCODE_DPAD_CENTER")
            }
            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "RIGHT"; onClicked: remote.sendKey("KEYCODE_DPAD_RIGHT") }

            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "BACK"; onClicked: remote.sendKey("KEYCODE_BACK") }
            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "DOWN"; onClicked: remote.sendKey("KEYCODE_DPAD_DOWN") }
            RemoteButton { width: remoteControls.colWidth; height: remoteControls.btnSize; text: "INFO"; onClicked: remote.sendKey("KEYCODE_INFO") }
          }

          // ---------- Keyboard ----------
          // Mirrors its content into the TV's focused text field as you type.
          // Enter submits on the TV, Backspace on an empty box deletes on the
          // TV, Esc hands the keyboard back to remote-control shortcuts.
          TextField {
            id: typeField
            width: parent.width
            foreground: root.bar.foreground
            placeholderText: remote.youtubeSearchMode ? "Search " + root.appLabel(remote.currentApp) + " — Enter to run   ( / )"
              : remote.imeActive ? "TV keyboard open — type here" : "Type on TV…   ( / )"
            onTextChanged: {
              if (root.typeSwallow !== "" && text === root.typeSwallow) {
                root.typeSwallow = ""
                root.clearTypeField()
                return
              }
              if (!root.typeSilent) typeDebounce.restart()
            }

            Keys.onPressed: function(event) {
              if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                root.flushTyping()
                remote.submitText()
                root.clearTypeField()
                event.accepted = true
              } else if (event.key === Qt.Key_Escape || event.key === Qt.Key_Up || event.key === Qt.Key_Down) {
                root.flushTyping()
                keyCatcher.forceActiveFocus()
                event.accepted = true
              } else if (event.key === Qt.Key_Backspace && typeField.text === "") {
                remote.sendKey("KEYCODE_DEL")
                event.accepted = true
              }
            }
          }

          Grid {
            width: parent.width
            columns: 4
            rowSpacing: Style.space(4)
            columnSpacing: Style.space(4)

            RemoteButton { width: remoteControls.colWidth4; text: "RW"; onClicked: remote.sendKey("KEYCODE_MEDIA_REWIND") }
            RemoteButton { width: remoteControls.colWidth4; text: "PLAY"; onClicked: remote.sendKey("KEYCODE_MEDIA_PLAY_PAUSE") }
            RemoteButton { width: remoteControls.colWidth4; text: "FF"; onClicked: remote.sendKey("KEYCODE_MEDIA_FAST_FORWARD") }
            RemoteButton { width: remoteControls.colWidth4; text: "CC"; onClicked: remote.sendKey("KEYCODE_CAPTIONS") }
          }

          Row {
            width: parent.width
            spacing: Style.space(4)
            RemoteButton { width: (parent.width - parent.spacing) / 2; text: "CH-"; onClicked: remote.sendKey("KEYCODE_CHANNEL_DOWN") }
            RemoteButton { width: (parent.width - parent.spacing) / 2; text: "CH+"; onClicked: remote.sendKey("KEYCODE_CHANNEL_UP") }
          }

          Grid {
            width: parent.width
            columns: 4
            rowSpacing: Style.space(4)
            columnSpacing: Style.space(4)

            RemoteButton { width: remoteControls.colWidth4; text: "RED"; foreground: "#e06c75"; onClicked: remote.sendKey("KEYCODE_PROG_RED") }
            RemoteButton { width: remoteControls.colWidth4; text: "GREEN"; foreground: "#98c379"; onClicked: remote.sendKey("KEYCODE_PROG_GREEN") }
            RemoteButton { width: remoteControls.colWidth4; text: "YELLOW"; foreground: "#e5c07b"; onClicked: remote.sendKey("KEYCODE_PROG_YELLOW") }
            RemoteButton { width: remoteControls.colWidth4; text: "BLUE"; foreground: "#61afef"; onClicked: remote.sendKey("KEYCODE_PROG_BLUE") }
          }

          // youtube:// is claimed only by SmartTube; https youtube.com links go
          // to the official app (set as the TV's default for youtube.com).
          Grid {
            width: parent.width
            columns: 3
            rowSpacing: Style.space(4)
            columnSpacing: Style.space(4)
            AppChip { width: remoteControls.colWidth; text: "YOUTUBE"; onClicked: remote.launchApp("https://www.youtube.com/") }
            AppChip { width: remoteControls.colWidth; text: "SMARTTUBE"; onClicked: remote.launchApp("youtube://www.youtube.com/") }
            AppChip { width: remoteControls.colWidth; text: "NETFLIX"; onClicked: remote.launchApp("https://www.netflix.com/title") }
            AppChip { width: remoteControls.colWidth; text: "PRIME"; onClicked: remote.launchApp("https://www.primevideo.com") }
            AppChip { width: remoteControls.colWidth; text: "SPOTIFY"; onClicked: remote.launchApp("https://open.spotify.com") }
          }

          PanelSeparator { foreground: root.bar.foreground }

          // Errors the TV/sidecar reports mid-session (cleared after a few seconds).
          Text {
            width: parent.width
            visible: text !== ""
            text: remote.errorMessage
            color: "#e06c75"
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
            horizontalAlignment: Text.AlignHCenter
          }

          Text {
            width: parent.width
            visible: text !== ""
            text: root.nowPlayingText()
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            horizontalAlignment: Text.AlignHCenter
          }

          Text {
            text: remote.ip + "  ·  Disconnect"
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            anchors.horizontalCenter: parent.horizontalCenter

            MouseArea {
              anchors.fill: parent
              anchors.margins: Style.space(-4)
              cursorShape: Qt.PointingHandCursor
              onClicked: remote.disconnect()
            }
          }
        }
      }
    }
  }

  // Flat icon/text button shared by the D-pad and control rows: no
  // permanent border, just hover/press feedback.
  component RemoteButton: Button {
    fontSize: Style.font.caption
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    bordered: false
  }

  component AppChip: Button {
    fontSize: Style.font.caption
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    bordered: false
    horizontalPadding: Style.space(4)
  }
}
