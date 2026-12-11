import QtQuick
import Quickshell.Io
import Quickshell.Networking
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Bar badge for third-party plugins that need upstream grafting (incoming
// upstream commits on a fork/carrier, uncommitted changes, or a paused
// rebase). Hidden when everything is in sync; left-click opens the graft flow
// in a presentation terminal, right/middle-click rescans.
BarWidget {
  id: root
  moduleName: "io.github.tmartinppc.plugin-graft"

  property int diverged: 0
  property bool refreshPending: false

  function localPathFromUrl(url) {
    var raw = String(url || "")
    if (raw.indexOf("file://") !== 0) return ""
    try {
      return decodeURIComponent(raw.slice(7)).replace(/\/+$/, "")
    } catch (e) {
      return raw.slice(7).replace(/\/+$/, "")
    }
  }

  readonly property string binDir: localPathFromUrl(Qt.resolvedUrl("bin"))
  readonly property string divergedBin: binDir ? (binDir + "/omarchy-plugin-diverged") : "omarchy-plugin-diverged"
  readonly property string graftBin: binDir ? (binDir + "/omarchy-plugin-graft") : "omarchy-plugin-graft"
  readonly property bool scanRunning: scanProc.running

  function refresh() {
    if (scanProc.running) {
      refreshPending = true
      return
    }
    scanProc.running = true
  }

  function runGraft() {
    // Launch in the Omarchy presentation terminal so rebase conflict
    // instructions remain visible until dismissed. Graft refreshes this widget
    // over ShellIpc (or reloads plugins) when it finishes.
    if (!root.bar) return
    root.bar.run("omarchy-launch-floating-terminal-with-presentation " + Util.shellQuote(root.graftBin))
  }

  visible: diverged > 0
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  ShellIpc {
    target: "io.github.tmartinppc.plugin-graft"

    function refresh(): void {
      root.broadcast("refresh")
    }
  }

  Process {
    id: scanProc
    // --fetch refreshes each graft-relevant plugin's upstream tip using the
    // same ref bookkeeping as graft. Offline fetches keep the last known tip.
    command: [root.divergedBin, "--fetch", "--json"]
    stdout: StdioCollector {
      id: scanOut
      waitForEnd: true
    }
    onExited: function(exitCode) {
      var parsed = []
      try {
        parsed = JSON.parse(scanOut.text || "[]")
      } catch (e) {
        console.warn("plugin-graft: diverged scan output was not JSON:", e)
      }
      root.diverged = Array.isArray(parsed) ? parsed.length : 0
      if (exitCode !== 0 && exitCode !== 1)
        console.warn("plugin-graft: omarchy-plugin-diverged exited", exitCode)
      if (root.refreshPending) {
        root.refreshPending = false
        Qt.callLater(root.refresh)
      }
    }
  }

  // Recheck once full internet connectivity comes up so an offline boot
  // does not hide pending upstream syncs until restart.
  readonly property bool online: Networking.connectivity === NetworkConnectivity.Full
  onOnlineChanged: if (online) root.refresh()

  Component.onCompleted: refresh()

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "\uf126"
    labelText: !root.vertical ? Commons.I18n.formatNumber(root.diverged) : ""
    slotSize: Style.bar.statusSlot
    tooltipText: strings.tn("tooltip.needsSync", root.diverged).arg(Commons.I18n.formatNumber(root.diverged))
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton || mouseButton === Qt.MiddleButton) root.refresh()
      else root.runGraft()
    }
  }
}
