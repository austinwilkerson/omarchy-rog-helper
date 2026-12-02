import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower

Scope {
    id: root
    property bool autoRefresh: false
    property bool syncQueued: false
    readonly property string statePath: (Quickshell.env("XDG_STATE_HOME") ||
        Quickshell.env("HOME") + "/.local/state") + "/rog-helper/auto-refresh"

    function schedule() {
        if (!autoRefresh) return
        if (syncProcess.running) syncQueued = true
        else updateDelay.restart()
    }

    onAutoRefreshChanged: {
        if (autoRefresh) schedule()
        else {
            syncQueued = false
            updateDelay.stop()
        }
    }

    FileView {
        path: root.statePath
        printErrors: false
        watchChanges: true
        onLoaded: root.autoRefresh = text().trim() === "on"
        onLoadFailed: root.autoRefresh = false
        onFileChanged: reload()
    }
    Connections {
        target: UPower
        function onOnBatteryChanged() { root.schedule() }
    }
    Connections {
        target: Quickshell
        function onScreensChanged() { root.schedule() }
    }
    Timer {
        // Gentle fallback recheck after resume or compositor mode reset.
        interval: 300000
        running: root.autoRefresh
        repeat: true
        onTriggered: root.schedule()
    }
    Timer {
        id: updateDelay
        interval: 350
        onTriggered: {
            if (!root.autoRefresh) return
            if (syncProcess.running) root.syncQueued = true
            else {
                root.syncQueued = false
                syncProcess.running = true
            }
        }
    }
    Process {
        id: syncProcess
        command: ["timeout", "--kill-after=1s", "10s", "python3", "-B",
                  decodeURIComponent(Qt.resolvedUrl("backend.py").toString().replace(/^file:\/\//, "")),
                  "refresh-sync"]
        stderr: StdioCollector {}
        onExited: {
            if (root.syncQueued && root.autoRefresh) {
                root.syncQueued = false
                updateDelay.restart()
            } else {
                root.syncQueued = false
            }
        }
    }
}
