// Minimaler Maus-Simulator für CI-Tests: echte Klicks und Ziehen über CoreGraphics.
// Aufruf: mouse click X Y | mouse drag X1 Y1 X2 Y2   (Koordinaten: oben-links, global)
import CoreGraphics
import Foundation

let args = CommandLine.arguments
func post(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(80_000)
}
func point(_ i: Int) -> CGPoint { CGPoint(x: Double(args[i])!, y: Double(args[i + 1])!) }

switch args.count > 1 ? args[1] : "" {
case "click":
    let p = point(2)
    post(.mouseMoved, p); post(.leftMouseDown, p); post(.leftMouseUp, p)
case "drag":
    let a = point(2), b = point(4)
    post(.mouseMoved, a); post(.leftMouseDown, a)
    for i in 1...15 {
        let t = Double(i) / 15
        post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
    }
    post(.leftMouseUp, b)
default:
    print("mouse click X Y | mouse drag X1 Y1 X2 Y2")
}
