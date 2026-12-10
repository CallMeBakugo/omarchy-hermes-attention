import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Hermes approval beacon: pulses red while a Hermes agent is waiting for an
// approval decision. The hook script (~/.hermes/agent-hooks/attention.sh)
// owns the state file and is its only writer; this widget only reads.
// Left-click: panel with the flagged command. Right-click: silence.
Panel {
  id: root
  moduleName: "bakugo.hermes-attention"
  ipcTarget: "bakugo.hermes-attention"
  manageIpc: false

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  property var state: null
  readonly property bool pending: !!state && state.pending === true
  readonly property int count: state && state.count > 0 ? state.count : 0
  readonly property int sinceEpoch: state && state.since > 0 ? state.since : 0
  readonly property string sinceIso: {
    if (!sinceEpoch) return ""
    var d = new Date(sinceEpoch * 1000)
    return isNaN(d.getTime()) ? "" : d.toTimeString().substr(0, 8)
  }
  readonly property string waitingFor: {
    if (!state) return ""
    var parts = []
    if (state.description) parts.push(String(state.description))
    if (state.patternKeys) parts.push("[" + String(state.patternKeys) + "]")
    return parts.join(" · ")
  }

  function alpha(c, a) { return Qt.rgba(c.r, c.g, c.b, a) }

  readonly property string helper: decodeURIComponent(Qt.resolvedUrl("attention.sh").toString().slice(7))

  function silence() {
    Quickshell.execDetached([helper, "--clear"])
  }

  onOpenedChanged: if (opened) {
    root.refreshState()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  // Multiple prompts may arrive in the same second. Each has its own generation.
  readonly property string generation: state && state.generation || ""
  readonly property int staleMs: Math.max(1, Number(root.setting("staleMin", 30))) * 60000
  function armStaleTimer() {
    staleTimer.stop()
    if (generation) {
      const age = sinceEpoch ? Math.max(0, Date.now() - sinceEpoch * 1000) : 0
      staleTimer.interval = Math.max(1, staleMs - age)
      staleTimer.observed = generation
      staleTimer.restart()
    }
  }

  onGenerationChanged: Qt.callLater(armStaleTimer)
  onStaleMsChanged: Qt.callLater(armStaleTimer)

  // Self-hiding like the stock agents widget: no state file ever read
  // means nothing has needed attention yet - collapse the slot entirely.
  visible: root.state !== null
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  function refreshState() {
    if (reader.running) reader.write("refresh\n")
    else reader.running = true
  }

  Timer { id: retry; interval: 30000; onTriggered: root.refreshState() }
  Process {
    id: reader
    command: [root.helper, "--watch"]
    stdinEnabled: true
    running: true
    stdout: SplitParser {
      onRead: function(line) {
        try { root.state = line.length <= 16384 ? JSON.parse(line) : null }
        catch (e) { root.state = null }
      }
    }
    onExited: {
      root.state = null
      retry.restart()
    }
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function silence(): void { root.silence() }
    function refresh(): string { root.refreshState(); return "ok" }
  }

  // ---- bar chip -----------------------------------------------------------

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    hasVisualContent: true
    labelVisible: false
    fixedWidth: vertical ? -1 : Math.max(Style.bar.iconSlot, chip.width + 4)
    fixedHeight: vertical ? Style.bar.iconSlot : -1

    BorderSurface {
      id: chip
      anchors.centerIn: parent
      width: Math.max(height, chipLabel.implicitWidth + 10)
      height: Style.bar.iconSize
      radius: height / 2
      scale: button.pressScale
      color: root.pending ? root.alpha(root.urgent, 0.20) : root.alpha(root.foreground, 0.08)
      borderSpec: Border.flat(
        root.pending ? root.urgent : root.alpha(root.foreground, 0.58), 1)

      Text {
        id: chipLabel
        anchors.centerIn: parent
        textFormat: Text.PlainText
        text: root.pending ? (root.count > 1 ? "×" + root.count : "!") : "✓"
        color: root.pending ? root.urgent : root.foreground
        font.family: root.fontFamily
        font.pixelSize: root.pending && root.count > 1 ? 13 : 17
        font.bold: true
        renderType: Text.NativeRendering
      }

      SequentialAnimation on opacity {
        running: root.pending && !Style.reduceMotion
        loops: Animation.Infinite
        NumberAnimation { from: 1.0; to: 0.65; duration: 650; easing.type: Easing.InOutQuad }
        NumberAnimation { from: 0.65; to: 1.0; duration: 650; easing.type: Easing.InOutQuad }
        onStopped: chip.opacity = 1
      }
    }

    tooltipText: root.pending
      ? "Hermes needs your approval" + (root.count > 1 ? " (" + root.count + " waiting)" : "")
        + (root.waitingFor !== "" ? "\n" + root.waitingFor.replace(/</g, "‹").replace(/>/g, "›") : "")
      : "Hermes approvals: all clear"
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) root.silence()
      else root.toggle()
    }
  }

  // ---- stale guard ----------------------------------------------------------
  // If no fresh prompt arrived in staleMin minutes, the session that raised
  // the alert is probably dead (terminal closed mid-prompt). Stop pulsing;
  // the next prompt re-arms everything.
  Timer {
    id: staleTimer
    property string observed: ""
    repeat: false
    onTriggered: if (observed) Quickshell.execDetached([root.helper, "--clear-if", observed])
  }

  // ---- click panel ---------------------------------------------------------

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(480))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent

      onCloseRequested: root.close()
      onTextKey: function(t) {
        if (t === "s" || t === "S") root.silence()
        if (t === "r" || t === "R") root.refreshState()
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          PanelHero {
            width: parent.width
            title: "Hermes Attention"
            meta: root.pending ? "WAITING ON YOU" : "All clear"
            detail: root.pending && root.count > 1 ? root.count + " stacked" : ""
            foreground: root.pending ? root.urgent : root.foreground
            fontFamily: root.fontFamily

            iconComponent: Component {
              Item {
                width: Style.font.display
                height: Style.font.display

                BorderSurface {
                  anchors.fill: parent
                  radius: Math.min(Style.cornerRadius, height / 2)
                  color: root.pending ? root.alpha(root.urgent, 0.22) : root.alpha(root.foreground, 0.06)
                  borderSpec: Border.flat(
                    root.pending ? root.urgent : root.alpha(root.foreground, 0.35), 1)

                  Text {
                    textFormat: Text.PlainText
                    anchors.centerIn: parent
                    text: root.pending ? "!" : "✓"
                    color: root.pending ? root.urgent : root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Math.round(Style.font.display * 0.62)
                  }
                }
              }
            }
          }

          // ---------- Command card ----------
          BorderSurface {
            visible: root.pending
            width: parent.width
            implicitHeight: commandColumn.implicitHeight + Style.space(12) * 2
            color: root.alpha(root.urgent, 0.10)
            borderSpec: Border.flat(root.alpha(root.urgent, 0.45), 1)
            radius: Style.cornerRadius

            Column {
              id: commandColumn
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: Style.space(12)
              anchors.rightMargin: Style.space(12)
              spacing: Style.space(6)

              Text {
                textFormat: Text.PlainText
                visible: root.waitingFor !== ""
                width: parent.width
                text: root.waitingFor
                color: root.urgent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }

              Text {
                id: cmdText
                textFormat: Text.PlainText
                width: parent.width
                text: root.state && root.state.command ? String(root.state.command) : ""
                color: root.foreground
                font.family: "monospace"
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WrapAnywhere
              }

              Text {
                textFormat: Text.PlainText
                visible: root.sinceIso !== ""
                width: parent.width
                text: "waiting since " + root.sinceIso + " · session "
                  + (root.state && root.state.sessionKey ? String(root.state.sessionKey) : "?")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }
          }

          // ---------- All-clear card ----------
          BorderSurface {
            visible: !root.pending
            width: parent.width
            implicitHeight: clearText.implicitHeight + Style.spacing.xl * 2
            color: root.alpha(root.foreground, 0.06)
            borderSpec: Border.flat(root.alpha(root.foreground, 0.35), 1)
            radius: Style.cornerRadius

            Text {
              id: clearText
              textFormat: Text.PlainText
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: Style.space(12)
              anchors.rightMargin: Style.space(12)
              text: "No approval prompts pending.\nWhen Hermes needs permission, the bar chip pulses red and a critical toast pops on screen."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }
          }

          // ---------- Footer ----------
          Text {
            textFormat: Text.PlainText
            width: parent.width
            topPadding: Style.space(2)
            text: "Left-click chip: this panel · Right-click chip: silence · S here: silence · R: refresh\nThe toast stays on screen until you answer it."
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }
      }
    }
  }
}
