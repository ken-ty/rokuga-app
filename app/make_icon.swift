// アプリのアイコン（1024px の PNG）を描く。build.sh が iconutil で .icns にする。
import AppKit

let size = 1024.0
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(white: 0.22, alpha: 1), ending: NSColor(white: 0.08, alpha: 1))!.draw(in: bg, angle: -90)
NSColor(white: 1, alpha: 0.92).setStroke()
let ring = NSBezierPath(ovalIn: NSRect(x: 262, y: 262, width: 500, height: 500))
ring.lineWidth = 34
ring.stroke()
NSColor(red: 0.95, green: 0.18, blue: 0.16, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: 342, y: 342, width: 340, height: 340)).fill()
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
