import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "melonamin.tidalock"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight
  property bool popupOpen: false
  property bool linked: false
  property bool linkRejected: false
  property string mode: ""
  property string phase: "idle"
  property bool failed: false
  readonly property bool live: phase === "live"
  readonly property bool sharing: mode === "watch" || mode === "reverse"
  readonly property bool unpaired: phase === "unpaired" || linkRejected
  readonly property string summary: failed ? strings.t("error") : unpaired ? strings.t("unpaired")
    : live ? strings.t(mode + "Status")
    : mode ? strings.t(phase) : strings.t(linked ? "ready" : "offline")
  readonly property string runtime: Quickshell.env("XDG_RUNTIME_DIR") + "/tidalock."
  function close() { popupOpen = false }
  function open() { popupOpen = true }
  function togglePanel() { popupOpen = !popupOpen }
  function selectMode(next) {
    if (action.running || !["stop","native","virtual","watch","reverse","forget"].includes(next)) return
    failed = false
    action.command = [Quickshell.env("HOME") + "/.local/lib/tidalock/tidalockctl", next]
    action.running = true
  }
  function readState(value) {
    const match = /^(native|virtual|watch|reverse) (live|connecting|retry|waiting|unpaired)$/.exec(value.trim())
    mode = match ? match[1] : ""
    phase = match ? match[2] : "idle"
  }

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }
  FileView {
    path: root.runtime + "state"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.readState(text())
    onLoadFailed: root.readState("")
  }
  FileView {
    path: root.runtime + "link"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      root.linked = text().trim() === "linked"
      root.linkRejected = text().trim() === "unpaired"
    }
    onLoadFailed: {
      root.linked = false
      root.linkRejected = false
    }
  }
  Process {
    id: action
    onExited: function(code) { root.failed = code !== 0 }
  }
  IpcHandler {
    target: "melonamin.tidalock"
    function toggle(): void { root.togglePanel() }
    function status(): string { return root.summary }
  }
  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.sharing ? "󱒃" : "󰍹"
    active: root.live
    activeColor: Commons.Color.accent
    tooltipText: root.summary
    onPressed: root.togglePanel()
  }

  component Label: Text {
    textFormat: Text.PlainText
    font.family: Style.font.family
    font.pixelSize: Style.font.body
    color: Commons.Color.popups.text
    elide: Text.ElideRight
  }
  component Section: Label {
    width: parent.width
    height: Style.space(26)
    verticalAlignment: Text.AlignVCenter
    leftPadding: Style.spacing.controlPaddingX
    font.pixelSize: Style.font.bodySmall
    font.bold: true
    opacity: 0.65
  }
  component Choice: Button {
    required property string verb
    width: parent.width
    height: Style.space(34)
    leftAlign: true
    foreground: Commons.Color.popups.text
    selected: root.mode === verb
    text: strings.t(verb)
    enabled: !action.running && (!selected || root.phase === "retry" || root.phase === "unpaired")
    onClicked: root.selectMode(verb)
    Label {
      anchors.right: parent.right
      anchors.rightMargin: Style.spacing.controlPaddingX
      anchors.verticalCenter: parent.verticalCenter
      visible: parent.selected
      text: root.live ? "✓" : "…"
      color: Commons.Color.accent
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: fittedContentWidth(Style.space(310))
    contentHeight: fittedContentHeight(column.implicitHeight)
    Column {
      id: column
      width: parent.width
      spacing: Style.space(3)
      Item {
        width: parent.width
        height: Style.space(54)
        Rectangle {
          id: badge
          anchors.left: parent.left
          anchors.leftMargin: Style.spacing.controlPaddingX
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(36)
          height: width
          radius: Style.cornerRadius
          color: Qt.alpha(Commons.Color.accent, 0.14)
          Label {
            anchors.centerIn: parent
            font.pixelSize: Style.font.iconLarge
            text: "󱐋"
            color: Commons.Color.accent
          }
        }
        Column {
          anchors.left: badge.right
          anchors.leftMargin: Style.space(10)
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)
          Label { width: parent.width; text: strings.t("title"); font.bold: true; font.pixelSize: Style.font.subtitle }
          Label {
            width: parent.width
            text: root.summary
            font.pixelSize: Style.font.bodySmall
            color: root.live ? Commons.Color.accent : Commons.Color.popups.text
            opacity: root.live ? 1 : 0.75
          }
        }
      }
      PanelSeparator {}
      Section { text: strings.t("mac") }
      Choice { verb: "native"; iconText: "󰌢" }
      Choice { verb: "virtual"; iconText: "󰍹" }
      Section { text: strings.t("linux") }
      Choice { verb: "reverse"; iconText: "󰌌" }
      Choice { verb: "watch"; iconText: "󰈈" }
      PanelSeparator { visible: root.unpaired }
      Button {
        visible: root.unpaired
        width: parent.width
        height: Style.space(34)
        leftAlign: true
        text: strings.t("forget")
        iconText: "󰌊"
        foreground: Commons.Color.popups.text
        enabled: !action.running
        onClicked: root.selectMode("forget")
      }
      PanelSeparator { visible: root.mode !== "" }
      Button {
        visible: root.mode !== ""
        width: parent.width
        height: Style.space(34)
        text: strings.t(root.live ? "stop" : "cancel")
        iconText: "󰙧"
        foreground: Commons.Color.popups.text
        enabled: !action.running
        onClicked: root.selectMode("stop")
      }
    }
  }
}
