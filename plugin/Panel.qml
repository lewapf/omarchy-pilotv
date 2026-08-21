import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// Bar icon + popup, following the same shape as the other first-party
// bar-widget panels (see panels/power/Panel.qml). All TV protocol logic
// lives in the sibling Sidecar item; this file is presentation only.
Panel {
  id: root
  moduleName: "pilotv"
  ipcTarget: "pilotv"

  property var settings: ({})
  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  Sidecar {
    id: remote
    projectRoot: root.setting("projectRoot", "~/Projects/pilotv-omarchy")
  }

  readonly property bool isConnected: remote.phase === "connected"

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

  // Maps the same physical keys dist/app.js's KEY_MAP used, so a keyboard
  // still works as a remote once this panel is open and connected.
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

  function submitIp() {
    var value = ipField.text.trim()
    if (value !== "") remote.connectFlow(value)
  }

  function submitPin() {
    remote.submitPin(pinField.text.trim())
    pinField.text = ""
  }

  // Button.qml's text has no elide/wrap of its own (see Ui/Button.qml) — a
  // long mDNS-advertised TV name would render past the button's fixed
  // width instead of stopping at it, so truncate before it ever gets there.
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

      Keys.priority: Keys.BeforeItem
      Keys.onPressed: function(event) {
        if (root.isConnected && !ipField.activeFocus && !pinField.activeFocus) {
          if (root.sendMappedKey(event)) {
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
          visible: !root.isConnected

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

        PanelSeparator { foreground: root.bar.foreground; visible: !root.isConnected }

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
          visible: root.isConnected

          readonly property real btnSize: Style.space(30)
          readonly property real colWidth: (width - Style.space(4) * 2) / 3
          readonly property real colWidth4: (width - Style.space(4) * 3) / 4

          // Two 4-column strips (power/volume above, media below) sandwich
          // the 3-column d-pad; the d-pad's corner cells carry home,
          // settings, back, info — text-label buttons, same treatment as
          // the Marantz panel's setup-menu d-pad.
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

          Row {
            width: parent.width
            spacing: Style.space(4)
            AppChip { width: (parent.width - parent.spacing * 3) / 4; text: "YOUTUBE"; onClicked: remote.launchApp("https://www.youtube.com/") }
            AppChip { width: (parent.width - parent.spacing * 3) / 4; text: "NETFLIX"; onClicked: remote.launchApp("https://www.netflix.com/title") }
            AppChip { width: (parent.width - parent.spacing * 3) / 4; text: "PRIME"; onClicked: remote.launchApp("https://www.primevideo.com") }
            AppChip { width: (parent.width - parent.spacing * 3) / 4; text: "SPOTIFY"; onClicked: remote.launchApp("https://open.spotify.com") }
          }

          PanelSeparator { foreground: root.bar.foreground }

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

  // Small flat icon/text button shared by the D-pad and control rows —
  // no permanent border, just hover/press feedback, to stay thin like the
  // weather panel's typography-driven look instead of a heavy button grid.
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
