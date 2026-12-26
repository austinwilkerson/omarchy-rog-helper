import QtQuick
import QtQuick.Controls as Controls
import Quickshell
import Quickshell.Io
// Qualify theme singletons to avoid QtQuick type-name collisions on newer Qt.
import qs.Commons as Commons
import qs.Ui

Panel {
    id: root
    moduleName: "rog-helper"
    manageIpc: false
    implicitWidth: button.implicitWidth
    implicitHeight: button.implicitHeight
    property var report: ({devices: [], power: {profiles: []}, sensors: [], batteries: [], errors: []})
    property string actionErrorText: ""
    property string actionErrorKey: ""
    readonly property string actionError: actionErrorText || (actionErrorKey ? strings.t(actionErrorKey) : "")
    property string statusErrorText: ""
    property string statusErrorKey: ""
    readonly property string statusError: statusErrorText || (statusErrorKey ? strings.t(statusErrorKey) : "")
    readonly property string error: actionError || statusError
    property string noticeText: ""
    property string noticeKey: ""
    readonly property string notice: noticeText || (noticeKey ? strings.t(noticeKey) : "")
    property int zone: 0
    property string page: "Lights"
    readonly property bool helperUpdateAvailable: report.loginLighting?.unlockHelperStatus === "outdated"
    property string requestPhase: "idle"
    property var pendingAction: null
    readonly property bool busy: pendingAction !== null || requestPhase === "applying" || requestPhase === "confirming"
    readonly property var fnLock: report.fnlock || ({})
    readonly property var refreshRate: report.refresh || ({})
    readonly property var powerLimits: report.powerLimits || ({})
    readonly property var device: report.devices[zone] || null
    readonly property color fg: Commons.Color.popups.text
    readonly property string family: bar ? bar.fontFamily : Commons.Style.font.family
    Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

    function clearNotice() {
        noticeTimer.stop()
        noticeText = ""
        noticeKey = ""
    }
    function setNotice(text, key) {
        noticeText = text || ""
        noticeKey = text ? "" : (key || "")
        if (noticeText || noticeKey) noticeTimer.restart()
        else noticeTimer.stop()
    }
    function translateOrFallback(prefix, value) {
        var key = prefix + value
        var translated = strings.t(key)
        return translated !== key ? translated : String(value)
    }
    function zoneLabel(name) { return translateOrFallback("zone.", name) }
    function modeLabel(label) { return translateOrFallback("mode.", label) }
    function profileLabel(name) { return translateOrFallback("profile.", name) }
    function sensorLabel(raw) { return translateOrFallback("sensor.", raw) }
    function brightnessLabel(level) {
        var key = "brightness." + level
        var translated = strings.t(key)
        return translated !== key ? translated : Commons.I18n.formatNumber(level, 0)
    }

    function request(phase, args) {
        requestPhase = phase
        backend.command = ["timeout", "--kill-after=1s", ["login-sync-unlock", "login-update-helper"].includes(args[0]) ? "250s" : "20s", "python3", "-B", decodeURIComponent(String(Qt.resolvedUrl("backend.py")).replace(/^file:\/\//, ""))].concat(args)
        backend.running = true
    }
    function refresh() {
        if (requestPhase === "idle") request("reading", ["status"])
    }
    function act(args) {
        if (busy) return
        actionErrorText = ""; actionErrorKey = ""
        statusErrorText = ""; statusErrorKey = ""
        clearNotice()
        if (requestPhase === "reading") pendingAction = args
        else request("applying", args)
    }
    function finishRequest(code, output, diagnostics) {
        const timedOut = code === 124 || code === 137
        if (requestPhase === "applying") {
            try {
                var result = JSON.parse(output)
                if (code === 0 && result.ok) {
                    setNotice(result.message || "", "statusApplied")
                } else {
                    actionErrorText = result.error || diagnostics || ""
                    actionErrorKey = actionErrorText ? "" : "errorApplyFailed"
                }
            } catch (e) {
                actionErrorText = diagnostics || ""
                actionErrorKey = actionErrorText ? "" : (timedOut ? "errorTimedOut" : "errorNoResult")
            }
            request("confirming", ["status"])
            return
        }
        try {
            var snapshot = JSON.parse(output)
            if (code !== 0 || !snapshot || !Array.isArray(snapshot.devices) || !Array.isArray(snapshot.batteries)
                || !snapshot.power || !Array.isArray(snapshot.power.profiles)) throw new Error()
            if (pendingAction !== null) {
                var args = pendingAction
                request("applying", args)
                pendingAction = null
                return
            }
            report = snapshot
            if (zone >= report.devices.length) zone = 0
            statusErrorText = ""; statusErrorKey = ""
        } catch (e) {
            statusErrorText = diagnostics || ""
            statusErrorKey = statusErrorText ? "" : (timedOut ? "errorTimedOut" : "errorReadStatus")
            pendingAction = null
        }
        requestPhase = "idle"
    }
    onOpenedChanged: {
        if (opened) refresh()
        else clearNotice()
    }
    onPageChanged: clearNotice()
    Timer {
        id: noticeTimer
        interval: 2500
        onTriggered: root.clearNotice()
    }
    Timer { interval: 5000; running: root.opened; repeat: true; onTriggered: root.refresh() }
    FileView {
        path: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/rog-helper/fnlock/mode"
        watchChanges: true
        printErrors: false
        onFileChanged: {
            reload()
            if (root.opened) root.refresh()
        }
    }
    Process {
        id: backend
        stdout: StdioCollector { id: response }
        stderr: StdioCollector { id: diagnostics }
        onExited: function(code) {
            var output = response.text
            var detail = diagnostics.text.trim()
            Qt.callLater(root.finishRequest, code, output, detail)
        }
    }
    BarIconButton {
        id: button
        anchors.fill: parent
        bar: root.bar
        text: "󰢮"
        tooltipText: strings.t("appTitle")
        onPressed: root.toggle()
    }
    component Label: Text {
        color: root.fg
        font.family: root.family
        font.pixelSize: Commons.Style.font.caption
        textFormat: Text.PlainText
    }
    component Section: PanelSectionHeader {
        foreground: root.fg
        fontFamily: root.family
    }
    component Choices: ButtonGroup {
        foreground: root.fg
        background: Commons.Color.popups.background
        accent: Commons.Color.accent
        fontFamily: root.family
        enabled: !root.busy
    }
    KeyboardPanel {
        id: popup
        anchorItem: button
        bar: root.bar
        owner: root
        open: root.opened
        focusTarget: content
        contentWidth: fittedContentWidth(Commons.Style.space(400))
        contentHeight: fittedContentHeight(body.implicitHeight, Commons.Style.space(660))
        Item {
            id: content
            anchors.fill: parent
            focus: true
            Keys.onEscapePressed: root.close()
            Flickable {
                anchors.fill: parent
                contentHeight: body.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                Controls.ScrollBar.vertical: Controls.ScrollBar {}
                Column {
                    id: body
                    width: parent.width
                    spacing: Commons.Style.space(14)
                    PanelHero {
                        width: parent.width
                        title: strings.t("appTitle")
                        meta: root.report.model || strings.t("detectingHardware")
                        iconComponent: Component {
                            Text {
                                textFormat: Text.PlainText
                                text: "󰢮"
                                color: root.fg
                                font.family: root.family
                                font.pixelSize: Commons.Style.font.display
                            }
                        }
                        foreground: root.fg
                        fontFamily: root.family
                    }
                    Choices {
                        width: parent.width
                        options: {
                            var pages = [
                                {value: "Lights", label: strings.t("tab.lights")},
                                {value: "Power", label: strings.t("tab.power")},
                                {value: "Battery", label: strings.t("tab.battery")}
                            ]
                            if (root.fnLock.supported) pages.push({value: "Keyboard", label: strings.t("tab.keyboard")})
                            pages.push({value: "Login", label: strings.t("tab.login")})
                            return pages
                        }
                        value: root.page
                        onChanged: function(value) { root.page = value }
                    }
                    Column {
                        width: parent.width
                        spacing: Commons.Style.space(12)
                        visible: root.page === "Lights"
                        Label { text: strings.t("lightsSubtitle"); opacity: 0.7 }
                        Item {
                            width: parent.width
                            implicitHeight: Math.max(zoneHeader.implicitHeight, zonePowerRow.implicitHeight)
                            Section {
                                id: zoneHeader
                                anchors.left: parent.left
                                anchors.verticalCenter: parent.verticalCenter
                                text: strings.t("sectionZone")
                            }
                            Row {
                                id: zonePowerRow
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: Commons.Style.space(8)
                                visible: !!root.device
                                Label {
                                    anchors.verticalCenter: parent.verticalCenter
                                    opacity: 0.75
                                    text: root.device ? strings.t("zonePower").arg(root.zoneLabel(root.device.name)) : ""
                                }
                                ToggleSwitch {
                                    width: implicitWidth
                                    height: implicitHeight
                                    trackHeight: Math.max(16, Math.round(Commons.Style.spacing.controlHeight * 0.45))
                                    enabled: !root.busy && !!root.device && root.device.available !== false
                                    foreground: root.fg
                                    checked: root.device ? root.device.brightness > 0 : false
                                    busy: root.busy
                                    onToggled: if (root.device) root.act(["brightness", root.device.path, checked ? "0" : "2"])
                                }
                            }
                        }
                        Choices {
                            width: parent.width
                            options: root.report.devices.map(function(d, i) { return {value: String(i), label: root.zoneLabel(d.name)} })
                            value: String(root.zone)
                            onChanged: function(value) { root.zone = Number(value) }
                        }
                        Label { visible: !root.device; text: strings.t("noAuraDevice"); width: parent.width; wrapMode: Text.WordWrap }
                        Section { text: strings.t("sectionBrightness"); visible: !!root.device }
                        Choices {
                            width: parent.width
                            visible: !!root.device
                            enabled: !root.busy && root.device && root.device.available !== false
                            options: root.device ? root.device.brightnessLevels.map(function(n) { return {value: String(n), label: root.brightnessLabel(n)} }) : []
                            value: root.device ? String(root.device.brightness) : ""
                            onChanged: function(value) { root.act(["brightness", root.device.path, value]) }
                        }
                        Section { text: strings.t("sectionMode"); visible: !!root.device }
                        Choices {
                            width: parent.width
                            visible: !!root.device
                            enabled: !root.busy && root.device && root.device.available !== false
                            options: root.device ? root.device.modes.map(function(m) { return {value: String(m.value), label: root.modeLabel(m.label)} }) : []
                            value: root.device ? String(root.device.mode) : ""
                            onChanged: function(value) { root.act(["mode", root.device.path, value]) }
                        }
                        Section { text: strings.t("sectionColor"); visible: !!root.device }
                        LedColorControl {
                            width: parent.width
                            visible: !!root.device
                            enabled: !root.busy && root.device && root.device.available !== false
                            target: root.device ? root.device.path : ""
                            currentColor: root.device ? root.device.color : "#4488ff"
                            followKeyboardTheme: !!root.device && root.device.name === "Keyboard"
                            followedRole: followKeyboardTheme ? root.report.keyboardThemeRole || "" : ""
                            fontFamily: root.family
                            onApplyColor: function(target, color) { root.act(["color", target, color]) }
                            onApplyThemeRole: function(target, role) { root.act(["keyboard-theme-role", target, role]) }
                        }
                        Label { width: parent.width; wrapMode: Text.WordWrap; opacity: 0.65; text: root.device && root.device.note ? root.device.note : strings.t("lightsFooter") }
                    }
                    Column {
                        id: loginSection
                        width: parent.width
                        spacing: Commons.Style.space(8)
                        visible: root.page === "Login"
                        enabled: !root.busy
                        readonly property var lighting: root.report.loginLighting || ({})
                        readonly property string activeMode: lighting.mode || "desktop"
                        readonly property string activeBrightness: lighting.brightness || "2"
                        readonly property string desktopColor: ((root.report.devices || []).find(d => d.name === "Keyboard")?.color || "#ffffff").toLowerCase()
                        readonly property string selectedColor: activeMode === "logo" ? (lighting.logo || "#a8cd76")
                                                              : activeMode === "custom" ? (lighting.custom || "#ffffff")
                                                              : desktopColor
                        readonly property string targetUnlockColor: activeMode === "logo" ? "logo"
                                                                  : activeMode === "custom" ? (lighting.custom || "#ffffff").toLowerCase()
                                                                  : desktopColor
                        readonly property var unlockApplied: lighting.unlockApplied || null
                        readonly property bool unlockMatches: !!unlockApplied
                            && unlockApplied.brightness === activeBrightness
                            && (activeBrightness === "0" || unlockApplied.color === targetUnlockColor)
                        Section { text: strings.t("sectionLoginLighting") }
                        Controls.Button {
                            id: updateHelperButton
                            visible: root.helperUpdateAvailable
                            text: strings.t("loginUpdateHelper")
                            onClicked: root.act(["login-update-helper"])
                        }
                        Choices {
                            width: parent.width
                            options: [0, 1, 2, 3].map(n => ({value: String(n), label: root.brightnessLabel(n)}))
                            value: loginSection.activeBrightness
                            onChanged: value => root.act(["login-setting", "brightness", value])
                        }
                        Choices {
                            width: parent.width
                            options: [
                                {value: "desktop", label: strings.t("loginModeDesktop")},
                                {value: "logo", label: strings.t("loginModeLogo")},
                                {value: "custom", label: strings.t("loginModeCustom")}
                            ]
                            value: loginSection.activeMode
                            onChanged: value => root.act(["login-setting", "mode", value])
                        }
                        Row {
                            spacing: Commons.Style.space(8)
                            Rectangle {
                                width: Commons.Style.space(22)
                                height: width
                                radius: Commons.Style.space(4)
                                anchors.verticalCenter: parent.verticalCenter
                                color: loginSection.selectedColor
                                border.width: 1
                                border.color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.35)
                            }
                            Controls.Button {
                                text: strings.t("loginPreview")
                                onClicked: root.act(["login-test"])
                            }
                            Controls.Button {
                                text: strings.t("loginApplyUnlock")
                                enabled: !root.busy && loginSection.lighting.unlockHelperInstalled !== false
                                onClicked: root.act(["login-sync-unlock"])
                            }
                        }
                        LedColorControl {
                            width: parent.width
                            visible: loginSection.activeMode === "custom"
                            target: "login"
                            currentColor: loginSection.lighting.custom || "#ffffff"
                            fontFamily: root.family
                            onApplyColor: (target, color) => root.act(["login-setting", "custom", color])
                        }
                        Label {
                            width: parent.width
                            wrapMode: Text.WordWrap
                            opacity: 0.7
                            text: {
                                if (loginSection.lighting.unlockHelperStatus === "outdated")
                                    return strings.t("loginHelperOutdated")
                                if (loginSection.lighting.unlockHelperStatus === "review")
                                    return strings.t("loginHelperReview")
                                if (loginSection.lighting.unlockHelperInstalled === false)
                                    return strings.t("loginUnlockHelperMissing")
                                if (loginSection.unlockApplied) {
                                    var bLabel = root.brightnessLabel(Number(loginSection.unlockApplied.brightness))
                                    var cLabel = loginSection.unlockApplied.color === "logo"
                                        ? strings.t("loginModeLogo")
                                        : loginSection.unlockApplied.color.toUpperCase()
                                    var key = loginSection.unlockMatches ? "loginUnlockUpToDate" : "loginUnlockPending"
                                    return strings.t(key).arg(bLabel).arg(cLabel)
                                }
                                return strings.t("loginFooter")
                            }
                        }
                    }
                    Column {
                        width: parent.width; spacing: Commons.Style.space(12)
                        visible: root.page === "Power"
                        Section { text: strings.t("sectionPerformanceProfile") }
                        Choices {
                            width: parent.width
                            options: root.report.power.profiles.map(function(p) { return {value: p, label: root.profileLabel(p)} })
                            value: root.report.power.profile || ""
                            onChanged: function(value) { root.act(["profile", value]) }
                        }
                        Label { width: parent.width; wrapMode: Text.WordWrap; opacity: 0.65; text: strings.t("profileNote") }
                        Column {
                            width: parent.width
                            spacing: Commons.Style.space(8)
                            visible: root.fnLock.supported === true
                            Section { text: strings.t("displayRefresh") }
                            Choices {
                                width: parent.width
                                enabled: !root.busy && (root.refreshRate.available === true || root.refreshRate.enabled === true)
                                options: [{value: "off", label: strings.t("refreshOff")}, {value: "on", label: strings.t("refreshAuto")}]
                                value: root.refreshRate.enabled ? "on" : "off"
                                onChanged: function(value) { root.act(["auto-refresh", value]) }
                            }
                            Label {
                                width: parent.width
                                wrapMode: Text.WordWrap
                                opacity: 0.65
                                text: root.refreshRate.message || strings.t("refreshSummary").arg(
                                    root.refreshRate.rate != null ? Commons.I18n.formatNumber(root.refreshRate.rate, 0) : "—"
                                )
                            }
                        }
                        Section { visible: Object.keys(root.powerLimits).length > 0; text: strings.t("firmwarePowerLimits") }
                        Repeater {
                            model: ["PL1", "PL2", "PL3"].filter(key => root.powerLimits[key] !== undefined)
                            Label {
                                required property string modelData
                                text: strings.t("powerLimit." + modelData).arg(Commons.I18n.formatNumber(root.powerLimits[modelData], 0))
                            }
                        }
                        Section { text: strings.t("sectionSensors") }
                        Column {
                            width: parent.width
                            spacing: Commons.Style.space(6)
                            Repeater {
                                model: root.report.sensors
                                Row {
                                    required property var modelData
                                    width: parent.width
                                    spacing: Commons.Style.space(8)
                                    Label {
                                        width: Math.max(0, parent.width - sensorValue.implicitWidth - parent.spacing)
                                        elide: Text.ElideRight
                                        opacity: 0.85
                                        text: root.sensorLabel(modelData.label)
                                    }
                                    Label {
                                        id: sensorValue
                                        text: strings.t("sensorReading")
                                            .arg(Commons.I18n.formatNumber(modelData.value, modelData.unit === "°C" ? 1 : 0))
                                            .arg(modelData.unit)
                                    }
                                }
                            }
                        }
                        Label { width: parent.width; wrapMode: Text.WordWrap; text: strings.t("fansNote"); opacity: 0.65 }
                    }
                    Column {
                        width: parent.width; spacing: Commons.Style.space(12)
                        visible: root.page === "Battery"
                        Section { text: strings.t("sectionChargeLimit") }
                        Repeater {
                            model: root.report.batteries.filter(function(b) { return b.name.indexOf("BAT") === 0 })
                            Column {
                                required property var modelData
                                readonly property bool hasLimit: modelData.limit !== null && modelData.limit !== undefined && modelData.limit !== ""
                                readonly property real numericLimit: hasLimit ? Number(modelData.limit) : NaN
                                readonly property bool hasCapacity: modelData.capacity !== null && modelData.capacity !== undefined && modelData.capacity !== ""
                                width: parent.width; spacing: Commons.Style.space(12)
                                Label {
                                    text: hasCapacity
                                        ? strings.t("batterySummary")
                                            .arg(modelData.name)
                                            .arg(Commons.I18n.formatNumber(Number(modelData.capacity), 0))
                                            .arg(modelData.status || strings.t("batteryStatusUnknown"))
                                        : strings.t("batterySummaryNoCapacity")
                                            .arg(modelData.name)
                                            .arg(modelData.status || strings.t("batteryStatusUnknown"))
                                }
                                Choices {
                                    width: parent.width
                                    enabled: !root.busy && hasLimit
                                    options: [
                                        {value: "60", label: strings.t("percentOption").arg(Commons.I18n.formatNumber(60, 0))},
                                        {value: "80", label: strings.t("percentOption").arg(Commons.I18n.formatNumber(80, 0))},
                                        {value: "100", label: strings.t("percentOption").arg(Commons.I18n.formatNumber(100, 0))}
                                    ]
                                    value: hasLimit ? String(modelData.limit) : ""
                                    onChanged: function(value) { root.act(["charge", value]) }
                                }
                                Label {
                                    text: hasLimit
                                        ? strings.t("chargeLimitCurrent").arg(Commons.I18n.formatNumber(numericLimit, 0))
                                        : strings.t("chargeLimitUnsupported")
                                }
                                Button {
                                    visible: root.report.chargeOnce === true && hasLimit
                                    enabled: !root.busy && root.report.onBattery === false && numericLimit >= 20 && numericLimit < 100
                                    text: strings.t("chargeOnce")
                                    foreground: root.fg
                                    fontFamily: root.family
                                    focusable: true
                                    bordered: true
                                    onClicked: root.act(["charge-once"])
                                }
                                Label {
                                    width: parent.width
                                    wrapMode: Text.WordWrap
                                    visible: root.report.chargeOnce === true && hasLimit
                                    opacity: 0.65
                                    text: strings.t(root.report.onBattery === false ? "chargeOnceRestore" : "chargeOncePlugIn")
                                }
                                Label {
                                    visible: modelData.watts != null
                                    text: strings.t("batteryPower").arg(Commons.I18n.formatNumber(modelData.watts, 1))
                                }
                                Label {
                                    width: parent.width
                                    wrapMode: Text.WordWrap
                                    visible: modelData.health != null
                                    text: modelData.fullWh != null
                                        ? strings.t("batteryCapacity")
                                            .arg(Commons.I18n.formatNumber(modelData.fullWh, 1))
                                            .arg(Commons.I18n.formatNumber(modelData.designWh, 1))
                                            .arg(Commons.I18n.formatNumber(modelData.health, 0))
                                        : strings.t("batteryHealth").arg(Commons.I18n.formatNumber(modelData.health, 0))
                                }
                            }
                        }
                        Label { width: parent.width; wrapMode: Text.WordWrap; opacity: 0.65; text: strings.t("batteryNote") }
                    }
                    Column {
                        width: parent.width
                        spacing: Commons.Style.space(12)
                        visible: root.page === "Keyboard"
                        Section { text: strings.t("sectionFnLock") }
                        Choices {
                            width: parent.width
                            enabled: !root.busy && root.fnLock.available === true
                            options: [
                                {value: "function", label: strings.t("fnLockFunction")},
                                {value: "media", label: strings.t("fnLockMedia")}
                            ]
                            value: root.fnLock.mode || ""
                            onChanged: function(value) { root.act(["fnlock", value]) }
                        }
                        Label {
                            width: parent.width
                            wrapMode: Text.WordWrap
                            text: root.fnLock.message || (root.fnLock.configured
                                ? strings.t("fnLockConfiguredHint")
                                : strings.t("fnLockSetupHint"))
                        }
                    }
                    Label {
                        width: parent.width; wrapMode: Text.Wrap
                        visible: text !== ""
                        text: root.error || (root.report.errors || []).join("\n") || (root.busy ? strings.t("statusApplying") : root.notice)
                        color: root.error ? Commons.Color.urgent : root.fg
                    }
                }
            }
        }
    }
}
