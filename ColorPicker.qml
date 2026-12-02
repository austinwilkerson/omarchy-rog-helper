import QtQuick
import QtQuick.Controls as Controls
import qs.Commons as Commons

// Embedded HSV picker avoids losing the settings popup to a separate dialog.
Column {
    id: root
    property color value: "#4488ff"
    property real hue: value.hsvHue < 0 ? 0 : value.hsvHue
    property real saturation: value.hsvSaturation
    property real brightness: value.hsvValue
    readonly property color selectedColor: Qt.hsva(hue, saturation, brightness, 1)
    onValueChanged: {
        if (value.hsvHue >= 0) hue = value.hsvHue
        saturation = value.hsvSaturation
        brightness = value.hsvValue
    }
    readonly property bool interacting: squareMouse.pressed || hueSlider.pressed
    signal editingStarted()
    signal picked(string color)
    function sync(color) {
        if (color.hsvHue >= 0) hue = color.hsvHue
        saturation = color.hsvSaturation
        brightness = color.hsvValue
    }
    spacing: Commons.Style.space(10)
    function commit() { picked(String(selectedColor)) }
    function select(x, y) {
        saturation = Math.max(0, Math.min(1, x / square.width))
        brightness = 1 - Math.max(0, Math.min(1, y / square.height))
    }
    Rectangle {
        id: square
        width: parent.width
        height: Commons.Style.space(130)
        clip: true
        color: Qt.hsva(root.hue, 1, 1, 1)
        activeFocusOnTab: true
        Keys.onPressed: event => {
            var step = (event.modifiers & Qt.ShiftModifier) ? 0.01 : 0.05
            var key = Commons.Util.readingKey(event)
            if (key === Qt.Key_Left) {
                root.editingStarted()
                root.saturation = Math.max(0, root.saturation - step)
                root.commit()
                event.accepted = true
            } else if (key === Qt.Key_Right) {
                root.editingStarted()
                root.saturation = Math.min(1, root.saturation + step)
                root.commit()
                event.accepted = true
            } else if (event.key === Qt.Key_Up) {
                root.editingStarted()
                root.brightness = Math.min(1, root.brightness + step)
                root.commit()
                event.accepted = true
            } else if (event.key === Qt.Key_Down) {
                root.editingStarted()
                root.brightness = Math.max(0, root.brightness - step)
                root.commit()
                event.accepted = true
            }
        }
        Rectangle {
            anchors.fill: parent
            rotation: 0
            gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0; color: "white" }
                GradientStop { position: 1; color: "transparent" }
            }
        }
        Rectangle {
            anchors.fill: parent
            gradient: Gradient {
                GradientStop { position: 0; color: "transparent" }
                GradientStop { position: 1; color: "black" }
            }
        }
        Rectangle {
            x: root.saturation * square.width - width / 2
            y: (1 - root.brightness) * square.height - height / 2
            width: Commons.Style.space(14)
            height: width
            radius: width / 2
            color: "transparent"
            border.color: "#000000"
            border.width: 2
            Rectangle {
                anchors.fill: parent
                anchors.margins: 2
                radius: width / 2
                color: "transparent"
                border.color: "#ffffff"
                border.width: 2
            }
        }
        Rectangle {
            anchors.fill: parent
            visible: square.activeFocus
            color: "transparent"
            border.color: Commons.Color.accent
            border.width: 2
        }
        MouseArea {
            id: squareMouse
            anchors.fill: parent
            onPressed: mouse => { root.editingStarted(); root.select(mouse.x, mouse.y) }
            onPositionChanged: mouse => { if (pressed) root.select(mouse.x, mouse.y) }
            onReleased: root.commit()
        }
    }
    Rectangle {
        width: parent.width
        height: Commons.Style.space(24)
        gradient: Gradient {
            orientation: Gradient.Horizontal
            GradientStop { position: 0; color: "#ff0000" }
            GradientStop { position: 0.16667; color: "#ffff00" }
            GradientStop { position: 0.33333; color: "#00ff00" }
            GradientStop { position: 0.5; color: "#00ffff" }
            GradientStop { position: 0.66667; color: "#0000ff" }
            GradientStop { position: 0.83333; color: "#ff00ff" }
            GradientStop { position: 1; color: "#ff0000" }
        }
        Controls.Slider {
            id: hueSlider
            anchors.fill: parent
            from: 0; to: 1; value: root.hue
            background: Item {}
            onMoved: {
                root.hue = value
                if (!pressed) { root.editingStarted(); root.commit() }
            }
            onPressedChanged: {
                if (pressed) root.editingStarted()
                else root.commit()
            }
        }
    }
}
