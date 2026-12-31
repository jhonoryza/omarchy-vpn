import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// WireGuard VPN bar widget + panel for wg-quick configs in ~/vpn.
//
// The bar shows a green shield + "Connected" while any WireGuard interface is
// up, and a dimmed shield-off + "Disconnected" otherwise. State comes from a
// short poll of `wg show interfaces` plus the config folder, so changes made
// in a terminal show up on their own.
//
// Connect/disconnect runs bin/vpn-ctl through pkexec, so the Omarchy polkit
// agent asks for the password. Connecting a different config while one is
// already up is one pkexec call that brings the old interface down first and
// then brings the new one up.
Panel {
  id: root
  moduleName: "vm.vpn"
  ipcTarget: "vm.vpn"
  manageIpc: false

  readonly property string homeDir: Quickshell.env("HOME") || ""
  readonly property string rawConfigDir: String(setting("configDir", "~/vpn") || "~/vpn")
  readonly property string configDir: resolveDir(rawConfigDir)
  readonly property int refreshSeconds: clampInt(setting("refreshSeconds", 2), 1, 10)
  readonly property bool showLabel: {
    var v = setting("showLabel", true)
    return v === true || String(v) === "true"
  }
  readonly property bool verticalBar: bar ? bar.vertical === true : false
  readonly property string fontFamily: bar && bar.fontFamily ? bar.fontFamily : Style.font.family

  readonly property string statusScript: localPath("bin/vpn-status")
  readonly property string helperScript: localPath("bin/vpn-ctl")

  // ---- live state ---------------------------------------------------------
  property var configs: [] // [{ name, active, valid }]
  property var interfaces: [] // active wg interfaces
  property var extraInterfaces: []
  property bool statusLoaded: false
  property bool statusExists: true
  property string statusError: ""

  // ---- action state -------------------------------------------------------
  property bool busy: false
  property string busyAction: "" // "up" | "down" | "switch"
  property string busyTarget: ""
  property var busyOld: []
  property string errorText: ""
  property string noticeText: ""
  property string noticeKind: "info"
  property var pendingArgv: []
  property string pendingProgramLine: ""
  property bool pkexecStarted: false
  property string _statusOut: ""
  property string _statusErr: ""
  property string _actionOut: ""
  property string _actionErr: ""
  property bool statusAgain: false

  // ---- keyboard cursor ----------------------------------------------------
  property bool cursorActive: true
  property int selectedIndex: 0

  readonly property bool connected: interfaces.length > 0
  readonly property string activeNames: interfaces.join(", ")

  // Same green/off pair in the bar and in the panel list.
  readonly property color green: "#4ade80"
  readonly property color barTextColor: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color barOffColor: Util.alpha(barTextColor, 0.55)
  readonly property color popupForeground: Commons.Color.foreground
  readonly property color popupDim: Util.alpha(popupForeground, 0.6)
  readonly property color offColor: Util.alpha(popupForeground, 0.45)
  readonly property color dangerColor: Util.mix(Commons.Color.urgent, popupForeground, 0.25)
  readonly property color busyColor: Util.mix(Commons.Color.accent, popupForeground, 0.35)

  readonly property string heroMeta: {
    if (busy) {
      if (busyAction === "down") return "DISCONNECTING · " + busyTarget.toUpperCase() + "…"
      if (busyAction === "switch") return "SWITCHING TO " + busyTarget.toUpperCase() + "…"
      return "CONNECTING · " + busyTarget.toUpperCase() + "…"
    }
    if (connected) return "CONNECTED · " + activeNames.toUpperCase()
    return "DISCONNECTED"
  }

  readonly property string barTooltip: connected
    ? "WireGuard VPN: Connected · " + activeNames + " — click to manage"
    : "WireGuard VPN: Disconnected — click to manage"

  readonly property real barPadding: Style.space(12)
  implicitWidth: root.verticalBar ? button.implicitWidth : (button.implicitWidth + barPadding)
  implicitHeight: button.implicitHeight

  // ---- helpers ------------------------------------------------------------
  function clampInt(value, min, max) {
    var n = parseInt(String(value), 10)
    if (!isFinite(n)) n = min
    return Math.max(min, Math.min(max, n))
  }

  function localPath(rel) {
    return decodeURIComponent(Qt.resolvedUrl(rel).toString().replace(/^file:\/\//, ""))
  }

  function resolveDir(dir) {
    var d = String(dir || "").trim()
    if (d === "") d = "~/vpn"
    if (d === "~") d = homeDir
    else if (d.indexOf("~/") === 0) d = homeDir + "/" + d.slice(2)
    d = d.replace(/\/+$/, "")
    return d === "" ? "/" : d
  }

  function cleanOutput(raw) {
    var lines = String(raw || "").split("\n")
    var kept = []
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].replace(/^\s+|\s+$/g, "")
      if (line !== "") kept.push(line)
    }
    var filtered = []
    for (var j = 0; j < kept.length; j++) {
      if (kept[j].indexOf("[#] ") !== 0) filtered.push(kept[j])
    }
    var picked = filtered.length > 0 ? filtered : kept
    if (picked.length > 6) picked = picked.slice(picked.length - 6)
    return picked.join("\n")
  }

  function configEntry(name) {
    for (var i = 0; i < configs.length; i++) {
      if (String(configs[i].name) === String(name)) return configs[i]
    }
    return null
  }

  function otherActiveFor(name) {
    var out = []
    for (var i = 0; i < interfaces.length; i++) {
      if (String(interfaces[i]) !== String(name)) out.push(String(interfaces[i]))
    }
    return out
  }

  function refresh(force) {
    if (statusProc.running) {
      if (force) statusAgain = true
      return
    }
    statusProc.command = [statusScript, configDir]
    statusProc.running = true
  }

  function parseStatus(raw) {
    var data = null
    try {
      data = JSON.parse(String(raw || "").trim())
    } catch (e) {
      data = null
    }
    if (!data || typeof data !== "object") {
      statusError = "Could not parse the VPN status output."
      return
    }
    statusError = ""
    statusLoaded = true
    statusExists = data.exists !== false
    configs = Array.isArray(data.configs) ? data.configs : []
    interfaces = Array.isArray(data.interfaces) ? data.interfaces : []
    extraInterfaces = Array.isArray(data.extraInterfaces) ? data.extraInterfaces : []
    if (selectedIndex >= configs.length) selectedIndex = Math.max(0, configs.length - 1)
    if (selectedIndex < 0) selectedIndex = 0
  }

  function startAction(kind, target, olds, argv, label) {
    busy = true
    busyAction = kind
    busyTarget = target
    busyOld = olds.slice()
    errorText = ""
    noticeText = ""
    noticeKind = "info"
    pendingArgv = argv
    pendingProgramLine = argv.join(" ")
    pkexecStarted = false
    expectProc.command = ["omarchy-shell", "omarchy.polkit", "expect", pendingProgramLine, label]
    expectProc.running = true
    expectFallback.restart()
  }

  function launchPkexec() {
    if (pkexecStarted) return
    pkexecStarted = true
    expectFallback.stop()
    _actionOut = ""
    _actionErr = ""
    actionProc.command = ["pkexec"].concat(pendingArgv)
    actionProc.running = true
  }

  function connectConfig(name) {
    name = String(name || "")
    if (busy) return "busy"
    if (name === "") return "missing"
    var cfg = configEntry(name)
    if (!cfg) {
      errorText = "Config not found: " + name + ".conf"
      noticeText = ""
      return "missing"
    }
    if (cfg.valid === false) {
      errorText = "Cannot connect " + name + ": wg-quick interface names must be 1-15 characters (letters, digits, _ = + . -)."
      noticeText = ""
      return "invalid"
    }
    if (interfaces.indexOf(name) !== -1) {
      refresh(true)
      return "already-connected"
    }
    var active = interfaces.slice()
    if (active.length === 0) {
      startAction("up", name, [], [helperScript, "up", configDir, name], "Connect VPN · " + name)
    } else {
      var argv = [helperScript, "switch", configDir, name].concat(active)
      startAction("switch", name, active, argv, "Switch VPN to " + name)
    }
    return "started"
  }

  function disconnectConfig(name) {
    name = String(name || "")
    if (busy) return "busy"
    if (name === "") return "missing"
    if (interfaces.indexOf(name) === -1) {
      refresh(true)
      return "not-connected"
    }
    startAction("down", name, [name], [helperScript, "down", configDir, name], "Disconnect VPN · " + name)
    return "started"
  }

  function finishAction(exitCode) {
    var kind = busyAction
    var target = busyTarget
    var olds = busyOld.slice()
    var out = cleanOutput(String(actionStdout.text || _actionOut || "") + "\n" + String(actionStderr.text || _actionErr || ""))
    busy = false
    busyAction = ""
    busyTarget = ""
    busyOld = []
    if (exitCode === 0) {
      errorText = ""
      if (kind === "up") noticeText = "Connected to " + target + "."
      else if (kind === "down") noticeText = "Disconnected " + target + "."
      else noticeText = "Connected to " + target + (olds.length > 0 ? " (disconnected " + olds.join(", ") + ")" : "") + "."
      noticeKind = "ok"
    } else if (exitCode === 126) {
      errorText = "Authentication cancelled — nothing was changed."
      noticeText = ""
    } else if (exitCode === 127) {
      if (/no authentication agent/i.test(out))
        errorText = "No polkit authentication agent is running — cannot authorize wg-quick."
      else
        errorText = "Authorization failed (polkit refused the request)." + (out !== "" ? "\n" + out : "")
      noticeText = ""
    } else {
      errorText = out !== "" ? out : "Command failed (exit " + exitCode + ")."
      noticeText = ""
    }
    refresh(true)
    settleRefresh.restart()
  }

  function statusJson() {
    return JSON.stringify({
      connected: connected,
      interfaces: interfaces,
      configDir: configDir,
      configs: configs,
      busy: busy,
      error: errorText,
      notice: noticeText
    })
  }

  function moveCursor(dy) {
    var n = configs.length
    if (n === 0) return
    if (selectedIndex < 0 || selectedIndex >= n) selectedIndex = 0
    else selectedIndex = Math.max(0, Math.min(n - 1, selectedIndex + dy))
  }

  function activateCursor() {
    var cfg = configs[selectedIndex]
    if (!cfg) return
    if (cfg.active === true) disconnectConfig(cfg.name)
    else connectConfig(cfg.name)
  }

  function focusInitialRow() {
    var idx = 0
    for (var i = 0; i < configs.length; i++) {
      if (configs[i].active === true) {
        idx = i
        break
      }
    }
    selectedIndex = idx
    cursorActive = true
  }

  onOpenedChanged: {
    if (opened) {
      refresh(true)
      focusInitialRow()
    }
  }

  Component.onCompleted: refresh(true)

  // ---- status poll --------------------------------------------------------
  Process {
    id: statusProc
    stdout: StdioCollector {
      id: statusStdout
      waitForEnd: true
      onStreamFinished: root._statusOut = text
    }
    stderr: StdioCollector {
      id: statusStderr
      waitForEnd: true
      onStreamFinished: root._statusErr = text
    }
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.parseStatus(String(statusStdout.text || root._statusOut || ""))
      } else if (!root.statusLoaded) {
        root.statusError = "Could not read VPN status: " + root.cleanOutput(String(statusStderr.text || root._statusErr || ""))
      }
      if (root.statusAgain) {
        root.statusAgain = false
        root.refresh(false)
      }
    }
  }

  Timer {
    interval: root.refreshSeconds * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh(false)
  }

  Timer {
    id: settleRefresh
    interval: 900
    repeat: false
    onTriggered: root.refresh(true)
  }

  // ---- privileged action --------------------------------------------------
  // Give the polkit prompt a readable heading ("Connect VPN · work") when the
  // shell's agent is available; pkexec runs either way if this never answers.
  Process {
    id: expectProc
    onExited: function(exitCode) {
      root.launchPkexec()
    }
  }

  Timer {
    id: expectFallback
    interval: 700
    repeat: false
    onTriggered: root.launchPkexec()
  }

  Process {
    id: actionProc
    stdout: StdioCollector {
      id: actionStdout
      waitForEnd: true
      onStreamFinished: root._actionOut = text
    }
    stderr: StdioCollector {
      id: actionStderr
      waitForEnd: true
      onStreamFinished: root._actionErr = text
    }
    onExited: function(exitCode) {
      root.finishAction(exitCode)
    }
  }

  ShellIpc {
    target: "vm.vpn"
    function open(): void {
      root.open()
    }
    function close(): void {
      root.close()
    }
    function show(): void {
      root.open()
    }
    function hide(): void {
      root.close()
    }
    function toggle(): void {
      root.toggle()
    }
    function refresh(): string {
      root.refresh(true)
      return "ok"
    }
    function status(): string {
      return root.statusJson()
    }
    function up(name: string): string {
      return root.connectConfig(name)
    }
    function down(name: string): string {
      return root.disconnectConfig(name)
    }
  }

  // ---- bar button ---------------------------------------------------------
  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.connected ? "󰕥" : "󰦞"
    labelText: root.showLabel && !root.verticalBar ? (root.connected ? "Connected" : "Disconnected") : ""
    active: root.connected
    activeColor: root.green
    foreground: root.barOffColor
    tooltipText: root.barTooltip
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) root.refresh(true)
      else root.toggle()
    }
  }

  // ---- popup panel --------------------------------------------------------
  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(keyCatcher.implicitHeight, Style.space(560))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      implicitHeight: flick.contentHeight
      onCloseRequested: root.close()
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) {
          root.cursorActive = true
          return
        }
        if (dy !== 0) root.moveCursor(dy)
      }
      onActivateRequested: function(modifiers) {
        if (!root.cursorActive) {
          root.cursorActive = true
          return
        }
        root.activateCursor()
      }
      onTextKey: function(t, modifiers) {
        if (t === "r" || t === "R") root.refresh(true)
      }

      Flickable {
        id: flick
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
          width: flick.width
          spacing: Style.space(12)

          // ---- hero -----------------------------------------------------
          Item {
            width: parent.width
            implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, heroButtons.implicitHeight)

            Text {
              id: heroIcon
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: root.connected ? "󰕥" : "󰦞"
              color: root.busy ? root.busyColor : (root.connected ? root.green : root.offColor)
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
            }

            Column {
              id: heroLabels
              anchors.left: heroIcon.right
              anchors.leftMargin: Style.space(12)
              anchors.right: heroButtons.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                width: parent.width
                text: "WireGuard VPN"
                color: root.popupForeground
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
                elide: Text.ElideRight
              }

              Text {
                width: parent.width
                text: root.heroMeta
                color: root.busy ? root.busyColor : (root.connected ? root.green : root.popupDim)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                font.letterSpacing: 1.2
                elide: Text.ElideRight
              }
            }

            Row {
              id: heroButtons
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(4)

              PanelActionButton {
                iconText: "󰑐"
                tooltipText: "Refresh"
                foreground: root.popupForeground
                onClicked: root.refresh(true)
              }

              PanelActionButton {
                iconText: "󰅖"
                tooltipText: "Close"
                foreground: root.popupForeground
                onClicked: root.close()
              }
            }
          }

          // ---- error box ------------------------------------------------
          Rectangle {
            visible: root.errorText !== ""
            width: parent.width
            height: errorRow.implicitHeight + Style.space(16)
            radius: Style.cornerRadius
            color: Util.alpha(Commons.Color.urgent, 0.16)
            border.width: 1
            border.color: Util.alpha(Commons.Color.urgent, 0.45)

            Row {
              id: errorRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.leftMargin: Style.space(10)
              anchors.rightMargin: Style.space(10)
              anchors.topMargin: Style.space(8)
              spacing: Style.space(8)

              Text {
                id: errorIcon
                text: "󰀨"
                color: root.dangerColor
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
              }

              Text {
                width: parent.width - errorIcon.width - parent.spacing
                text: root.errorText
                color: root.dangerColor
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WordWrap
              }
            }
          }

          // ---- busy hint / action notice --------------------------------
          Text {
            visible: root.busy
            width: parent.width
            text: "Authenticate in the polkit password prompt to continue."
            color: root.busyColor
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Text {
            visible: !root.busy && root.noticeText !== ""
            width: parent.width
            text: root.noticeText
            color: root.noticeKind === "ok" ? root.green : root.popupDim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          PanelSeparator {
            foreground: root.popupForeground
            visible: root.configs.length > 0 || root.statusLoaded || root.statusError !== ""
          }

          // ---- config list ----------------------------------------------
          Column {
            id: configList
            visible: root.configs.length > 0
            width: parent.width
            spacing: Style.space(6)

            Row {
              width: parent.width
              spacing: Style.space(8)

              PanelSectionHeader {
                id: configHeader
                text: "CONFIGS"
                foreground: root.popupForeground
                fontFamily: root.fontFamily
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                width: Math.max(0, parent.width - configHeader.implicitWidth - parent.spacing)
                text: root.configDir
                color: root.popupDim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideMiddle
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Repeater {
              model: root.configs

              ConfigRow {
                required property var modelData
                required property int index
                width: configList.width
                cfg: modelData
                rowIndex: index
              }
            }
          }

          // ---- empty state ----------------------------------------------
          Column {
            visible: root.statusLoaded && root.configs.length === 0
            width: parent.width
            spacing: Style.space(4)

            Text {
              width: parent.width
              text: root.statusExists
                ? "No WireGuard configs found in " + root.configDir + "."
                : "Config folder not found: " + root.configDir
              color: root.popupForeground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.WordWrap
            }

            Text {
              width: parent.width
              text: "Add a wg-quick .conf file (for example work.conf) to that folder, then press r to refresh."
              color: root.popupDim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }
          }

          // ---- interfaces not backed by a config in configDir ------------
          Text {
            visible: root.extraInterfaces.length > 0
            width: parent.width
            text: "Also up outside " + root.configDir + ": " + root.extraInterfaces.join(", ")
            color: root.popupDim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          PanelSeparator {
            foreground: root.popupForeground
          }

          Text {
            width: parent.width
            text: "Connect/disconnect runs wg-quick through pkexec — polkit asks for your password.  r refresh · esc close"
            color: root.popupDim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }
      }
    }
  }

  component ConfigRow: CursorSurface {
    id: rowItem
    required property var cfg
    required property int rowIndex

    readonly property string name: String(cfg && cfg.name !== undefined ? cfg.name : "")
    readonly property bool active: !!(cfg && cfg.active === true)
    readonly property bool valid: !(cfg && cfg.valid === false)
    readonly property bool isTarget: root.busy && root.busyTarget === name
    readonly property bool isOld: root.busy && root.busyOld.indexOf(name) !== -1
    readonly property bool leaving: active && ((isTarget && root.busyAction === "down") || (isOld && root.busyAction === "switch"))
    readonly property bool arriving: !active && isTarget
    readonly property bool working: leaving || arriving
    readonly property var others: root.otherActiveFor(name)

    readonly property string stateText: {
      if (leaving) return "Disconnecting…"
      if (arriving) return root.busyAction === "switch" ? "Switching…" : "Connecting…"
      if (active) return "Connected"
      if (!valid) return "Invalid name (max 15 chars)"
      if (others.length > 0) return "Disconnected · replaces " + others.join(", ")
      return "Disconnected"
    }

    readonly property color stateColor: {
      if (working) return root.busyColor
      if (active) return root.green
      if (!valid) return root.dangerColor
      return root.popupDim
    }

    readonly property string actionLabel: working ? "Working…" : (active ? "Disconnect" : "Connect")
    readonly property bool actionEnabled: !root.busy && (active || valid)

    hasCursor: root.cursorActive && root.selectedIndex === rowIndex
    foreground: root.popupForeground
    fill: Style.hoverFillFor(root.popupForeground, Commons.Color.accent)
    implicitHeight: rowContent.implicitHeight + Style.space(14)

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
      onEntered: {
        root.cursorActive = true
        root.selectedIndex = rowItem.rowIndex
      }
    }

    Row {
      id: rowContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(10)

      Rectangle {
        width: 9
        height: 9
        radius: 4.5
        anchors.verticalCenter: parent.verticalCenter
        color: rowItem.working ? root.busyColor : (rowItem.active ? root.green : root.offColor)
      }

      Column {
        id: rowLabels
        width: Math.max(0, rowContent.width - 9 - actionButton.width - rowContent.spacing * 2)
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)

        Text {
          width: parent.width
          text: rowItem.name
          color: root.popupForeground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: true
          elide: Text.ElideRight
        }

        Text {
          width: parent.width
          text: rowItem.stateText
          color: rowItem.stateColor
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Button {
        id: actionButton
        anchors.verticalCenter: parent.verticalCenter
        text: rowItem.actionLabel
        bordered: true
        enabled: rowItem.actionEnabled
        opacity: enabled ? 1 : 0.55
        foreground: rowItem.active ? root.dangerColor : root.green
        accent: foreground
        fontFamily: root.fontFamily
        fontSize: Style.font.bodySmall
        horizontalPadding: Style.space(10)
        verticalPadding: Style.space(5)
        onClicked: {
          if (rowItem.active) root.disconnectConfig(rowItem.name)
          else root.connectConfig(rowItem.name)
        }
      }
    }
  }
}
