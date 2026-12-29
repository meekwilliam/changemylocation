import SwiftUI
import MapKit
import Sparkle

// MARK: - engine

/// changemylocation's engine from core/, bundled next to the app's executable as `changemylocation-cli`, talks to the iphone
/// directly over apple's device service and developer tunnel, so the app needs neither xcode nor admin rights
enum Engine {
    static var url: URL {
        Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("changemylocation-cli")
    }

    static var installed: Bool { FileManager.default.isExecutableFile(atPath: url.path) }

    /// runs the engine, returns whether it worked, its output and its messages, errors and progress
    static func run(_ arguments: [String]) async -> (ok: Bool, output: String, messages: String) {
        await withCheckedContinuation { cont in
            // read both pipes while it runs, a pipe holds about 64 kb and a full one stalls the engine for good
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = url
                p.arguments = arguments
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do { try p.run() } catch { return cont.resume(returning: (false, "", error.localizedDescription)) }
                var messages = Data()
                let reading = DispatchGroup()
                reading.enter()
                DispatchQueue.global().async {
                    messages = err.fileHandleForReading.readDataToEndOfFile()
                    reading.leave()
                }
                let output = out.fileHandleForReading.readDataToEndOfFile()
                reading.wait()
                p.waitUntilExit()
                let text = { (data: Data) in String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
                cont.resume(returning: (p.terminationStatus == 0, text(output), text(messages)))
            }
        }
    }
}

func lastLine(_ output: String) -> String {
    output.components(separatedBy: "\n").last(where: { !$0.isEmpty }) ?? "Unknown error"
}

extension CLLocationCoordinate2D {
    func text(_ decimals: Int) -> String {
        String(format: "%.\(decimals)f, %.\(decimals)f", latitude, longitude)
    }
}

extension MKMultiPoint {
    var coordinateList: [CLLocationCoordinate2D] {
        var list = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&list, range: NSRange(location: 0, length: pointCount))
        return list
    }
}

enum Mode: Hashable { case spot, route, draw, wander }

/// a route or wander the phone is playing, kept so the map can show where the phone is along it
struct Trip: Codable {
    var points: [[Double]]
    var speed: Double
    var start: Date

    init(_ coordinates: [CLLocationCoordinate2D], speed: Double) {
        points = coordinates.map { [$0.latitude, $0.longitude] }
        self.speed = speed
        start = Date()
    }

    /// where the phone should be by now, it moves at a steady speed and stops at the last point
    func position(at date: Date) -> CLLocationCoordinate2D? {
        remaining(at: date).first
    }

    /// the rest of the way from where the phone should be by now, empty once it's there
    func remaining(at date: Date) -> [CLLocationCoordinate2D] {
        guard let first = points.first else { return [] }
        var left = max(0, date.timeIntervalSince(start)) * speed
        var here = CLLocation(latitude: first[0], longitude: first[1])
        for (i, p) in points.enumerated().dropFirst() {
            let next = CLLocation(latitude: p[0], longitude: p[1])
            let step = here.distance(from: next)
            if left < step, step > 0 {
                let f = left / step
                let at = CLLocationCoordinate2D(latitude: here.coordinate.latitude + (next.coordinate.latitude - here.coordinate.latitude) * f,
                                                longitude: here.coordinate.longitude + (next.coordinate.longitude - here.coordinate.longitude) * f)
                return [at] + points[i...].map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }
            }
            left -= step
            here = next
        }
        return [here.coordinate]
    }

    func moving(at date: Date) -> Bool { remaining(at: date).count > 1 }
}

/// a route or wander stopped part way, the rest of it and where the phone rests once it's done
struct Paused: Codable {
    var points: [[Double]]
    var speed: Double
    var anchor: [Double]
}

enum Travel: Hashable {
    case walk, drive

    var icon: String { self == .walk ? "figure.walk" : "car.fill" }
    var verb: String { self == .walk ? "walking" : "driving" }
    var transport: MKDirectionsTransportType { self == .walk ? .walking : .automobile }
    /// used when apple's directions don't give a travel time, metres a second
    var usualSpeed: Double { self == .walk ? 1.4 : 13 }
}

/// the most stops a route can have, the start and destination included, apple allows only so many lookups a minute
let maxStops = 8

// MARK: - manager

/// the iphones the engine can reach, plus any phone still holding a location this app set
@MainActor @Observable
final class Manager {
    var phones: [Phone] = []
    var selectedID: String?

    var selectedPhone: Phone? { phones.first { $0.id == selectedID } }

    var statusText: String {
        if !Engine.installed { return "changemylocation is damaged; download it again" }
        guard let phone = selectedPhone else { return "No iPhone found" }
        if !phone.connected { return "Not reachable" }
        if phone.away { return "Connected over Tailscale" }
        return phone.overCable ? "Connected by cable" : "Connected on Wi-Fi"
    }

    /// the engine's lines for phones answering over tailscale, looked up less often than the ones here
    private var awayLines: [Substring] = []

    /// asks the set-up phones for a sign of life, apart from refresh since one that's off takes seconds to give up on
    func refreshAway() async {
        awayLines = await Engine.run(["away"]).output.split(separator: "\n")
    }

    func refresh() async {
        let r = await Engine.run(["list"])
        // without apple's device service a phone can still answer over tailscale
        guard r.ok || !awayLines.isEmpty else { return }
        let here = r.output.split(separator: "\n")
        let away = awayLines.filter { line in !here.contains { $0.prefix { $0 != "\t" } == line.prefix { $0 != "\t" } } }
        var seen: [String] = []
        // one phone per line, udid, name, usb|wifi|away, then developer mode as on, off or unknown
        for line in here + away {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            seen.append(fields[0])
            let phone = phones.first { $0.id == fields[0] } ?? {
                let new = Phone(id: fields[0], name: fields[1])
                phones.append(new)
                return new
            }()
            phone.name = fields[1]
            phone.connected = true
            phone.overCable = fields[2] == "usb"
            phone.away = fields[2] == "away"
            phone.developerMode = fields.count > 3 ? ["on": true, "off": false][fields[3]] : nil
            if phone.developerMode == false && !phone.revealedDeveloperMode && !phone.revealing {
                // ios hides the developer mode switch until a developer tool connects, keep trying until the phone takes it, a locked phone refuses
                phone.revealing = true
                Task {
                    let r = await Engine.run(["reveal-developer-mode", phone.id])
                    phone.revealing = false
                    if r.ok {
                        phone.revealedDeveloperMode = true
                        phone.note("showed the developer mode switch")
                    }
                }
            }
        }
        // a sleeping phone drops out of view for a while, keep its tab while it holds a location from this app
        for phone in phones where !seen.contains(phone.id) { phone.connected = false }
        phones.removeAll { !$0.connected && !$0.holding }
        if selectedPhone == nil { selectedID = phones.first?.id }
    }
}

// MARK: - here

/// where this mac is, the app can't read an iphone's real gps, but one plugged in or on the same wi-fi is nearby, so
/// its dot goes here when it isn't using a simulated location
@MainActor @Observable
final class Here: NSObject, CLLocationManagerDelegate {
    var coordinate: CLLocationCoordinate2D?
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate else { return }
        Task { @MainActor in self.coordinate = c }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        manager.startUpdatingLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - phone

/// one iphone, set location hands the spot to the phone through the engine, the phone's own dtlocationd then runs
/// the simulation with nothing connected, the mac can sleep or be closed, until reset or a restart
@MainActor @Observable
final class Phone: Identifiable {
    let id: String
    var name: String
    var connected = true
    var overCable = false
    /// reached over tailscale, so it could be anywhere and this mac's own location says nothing about it
    var away = false
    /// the tailscale address it's set up at, the engine keeps its own copy with the key
    var awayAddress: String? {
        didSet { UserDefaults.standard.set(awayAddress, forKey: awayKey) }
    }
    /// whether developer mode is on, when the phone says
    var developerMode: Bool?
    var revealedDeveloperMode = false
    var revealing = false
    /// the spot picked on the map for this phone, not necessarily set yet
    var selected: Place?
    /// the spot last handed to this phone, remembered across launches since the phone keeps it after the app quits
    var held: CLLocationCoordinate2D? {
        didSet {
            if let held { UserDefaults.standard.set([held.latitude, held.longitude], forKey: heldKey) }
            else { UserDefaults.standard.removeObject(forKey: heldKey) }
        }
    }
    /// the route or wander the phone is playing, if any, remembered across launches like held
    var trip: Trip? {
        didSet {
            if let trip, let data = try? JSONEncoder().encode(trip) { UserDefaults.standard.set(data, forKey: tripKey) }
            else { UserDefaults.standard.removeObject(forKey: tripKey) }
        }
    }
    /// a route or wander on hold, the phone stays where it was paused until resumed
    var paused: Paused? {
        didSet {
            if let paused, let data = try? JSONEncoder().encode(paused) { UserDefaults.standard.set(data, forKey: pausedKey) }
            else { UserDefaults.standard.removeObject(forKey: pausedKey) }
        }
    }
    var busy = false
    var message = ""
    var messageIsError = false
    private var messageID = UUID()

    var holding: Bool { held != nil }
    private var heldKey: String { "held.\(id)" }
    private var tripKey: String { "trip.\(id)" }
    private var pausedKey: String { "paused.\(id)" }
    private var awayKey: String { "away.\(id)" }

    /// whether the phone is set to this spot or wandering around it, its dot shows the spot then
    func isResting(at c: CLLocationCoordinate2D) -> Bool {
        held?.latitude == c.latitude && held?.longitude == c.longitude
    }

    /// where the phone is pretending to be right now
    func position(at date: Date) -> CLLocationCoordinate2D? {
        guard held != nil else { return nil }
        return trip?.position(at: date) ?? held
    }

    init(id: String, name: String) {
        self.id = id
        self.name = name
        awayAddress = UserDefaults.standard.string(forKey: awayKey)
        if let saved = UserDefaults.standard.array(forKey: heldKey) as? [Double], saved.count == 2 {
            let c = CLLocationCoordinate2D(latitude: saved[0], longitude: saved[1])
            held = c
            // a restart clears the phone's simulation, so keep the last spot ready to set again in one click
            selected = Place(name: "Last location set", subtitle: "", coordinate: c)
            if let data = UserDefaults.standard.data(forKey: tripKey) { trip = try? JSONDecoder().decode(Trip.self, from: data) }
            if let data = UserDefaults.standard.data(forKey: pausedKey) { paused = try? JSONDecoder().decode(Paused.self, from: data) }
        }
    }

    @discardableResult
    func set(_ c: CLLocationCoordinate2D) async -> Bool {
        busy = true
        defer { busy = false }
        note("Set Location pressed (\(c.text(5)))")
        let r = await Engine.run(["set", id, "\(c.latitude)", "\(c.longitude)"])
        if r.ok {
            held = c
            trip = nil
            paused = nil
            if !r.messages.isEmpty { note(r.messages) }
            note("location handed to the phone; it holds it with nothing connected")
            show("Location set to \(c.text(5))", error: false)
        } else {
            note("couldn't set it: \(r.messages)")
            show("Couldn't set \(name)'s location: \(lastLine(r.messages))", error: true)
        }
        return r.ok
    }

    /// hands the phone a route, it travels it on its own and stays at the end, like a set location
    @discardableResult
    func travel(_ points: [CLLocationCoordinate2D], speed: Double, seconds: TimeInterval, to end: CLLocationCoordinate2D) async -> Bool {
        busy = true
        defer { busy = false }
        note("Start Route pressed (\(points.count) points, \(String(format: "%.1f", speed)) m/s, to \(end.text(5)))")
        let r = await Engine.run(["route", id, "\(speed)"] + points.map { "\($0.latitude),\($0.longitude)" })
        if r.ok {
            held = end
            trip = Trip(points, speed: speed)
            paused = nil
            let arrival = Date().addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened)
            note("route handed to the phone; it moves on its own")
            show("On the way, arriving around \(arrival)", error: false)
        } else {
            note("couldn't start the route: \(r.messages)")
            show("Couldn't start \(name)'s route: \(lastLine(r.messages))", error: true)
        }
        return r.ok
    }

    /// apple's route has no pause, so hold the phone where it should be by now and keep the rest for later
    func pause() async {
        guard let trip, let held else { return }
        let rest = trip.remaining(at: Date())
        guard rest.count > 1 else { return }
        busy = true
        defer { busy = false }
        note("Pause pressed (\(rest[0].text(5)))")
        let r = await Engine.run(["set", id, "\(rest[0].latitude)", "\(rest[0].longitude)"])
        if r.ok {
            self.held = rest[0]
            self.trip = nil
            paused = Paused(points: rest.map { [$0.latitude, $0.longitude] }, speed: trip.speed, anchor: [held.latitude, held.longitude])
            show("Paused", error: false)
        } else {
            note("couldn't pause it: \(r.messages)")
            show("Couldn't pause \(name): \(lastLine(r.messages))", error: true)
        }
    }

    func resume() async {
        guard let paused else { return }
        busy = true
        defer { busy = false }
        note("Resume pressed (\(paused.points.count) points left)")
        let r = await Engine.run(["route", id, "\(paused.speed)"] + paused.points.map { "\($0[0]),\($0[1])" })
        if r.ok {
            let points = paused.points.map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }
            held = CLLocationCoordinate2D(latitude: paused.anchor[0], longitude: paused.anchor[1])
            trip = Trip(points, speed: paused.speed)
            self.paused = nil
            show("On the move again", error: false)
        } else {
            note("couldn't resume it: \(r.messages)")
            show("Couldn't resume \(name): \(lastLine(r.messages))", error: true)
        }
    }

    /// the phone walks slowly around the spot on its own for hours, the engine makes up the path
    @discardableResult
    func wander(around c: CLLocationCoordinate2D, radius: CLLocationDistance) async -> Bool {
        busy = true
        defer { busy = false }
        note("Wander pressed (\(c.text(5)), \(Int(radius.rounded())) m)")
        let r = await Engine.run(["wander", id, "\(c.latitude)", "\(c.longitude)", "\(radius)"])
        // the engine prints its speed, then the path it handed the phone
        let lines = r.output.split(separator: "\n")
        if r.ok, let speed = lines.first.flatMap({ Double($0) }) {
            let points = lines.dropFirst().compactMap { line -> CLLocationCoordinate2D? in
                let parts = line.split(separator: ",").compactMap { Double($0) }
                return parts.count == 2 ? CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1]) : nil
            }
            held = c
            trip = Trip(points, speed: speed)
            paused = nil
            note("wander handed to the phone; it moves on its own")
            show("Wandering around \(c.text(5))", error: false)
        } else {
            note("couldn't start wandering: \(r.messages)")
            show("Couldn't start \(name) wandering: \(lastLine(r.messages))", error: true)
            return false
        }
        return true
    }

    func clear() async {
        busy = true
        defer { busy = false }
        note("Reset pressed")
        let r = await Engine.run(["clear", id])
        if r.ok {
            held = nil
            trip = nil
            paused = nil
            show("Back to the real location", error: false)
        } else {
            note("couldn't reset it: \(r.messages)")
            show("Couldn't reset \(name): \(lastLine(r.messages))", error: true)
        }
    }

    /// pairs for reaching the phone at its tailscale address, returns what went wrong
    func setUpAway(at address: String) async -> String? {
        busy = true
        defer { busy = false }
        let r = await Engine.run(["set-up-away", id, address])
        guard r.ok else {
            note("couldn't set up tailscale: \(r.messages)")
            return lastLine(r.messages)
        }
        awayAddress = address
        note("set up over tailscale")
        return nil
    }

    func forgetAway() async {
        if await Engine.run(["forget-away", id]).ok { awayAddress = nil }
    }

    private static let timestamp: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format
    }()

    /// records each set and reset in ~/Library/Logs/changemylocation.log
    func note(_ text: String) {
        let text = text.replacingOccurrences(of: "\n", with: " / ")
        let line = "\(Self.timestamp.string(from: Date())) [\(id.suffix(4))] app: \(text)\n"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/changemylocation.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// a notice that fades away by itself, errors stay up a little longer
    private func show(_ text: String, error: Bool) {
        let id = UUID()
        messageID = id
        message = text
        messageIsError = error
        Task {
            try? await Task.sleep(for: .seconds(error ? 8 : 4))
            if messageID == id { message = "" }
        }
    }
}

// MARK: - search

struct Place: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D

    static func == (a: Place, b: Place) -> Bool { a.id == b.id }
}

func parseCoordinate(_ text: String) -> CLLocationCoordinate2D? {
    let parts = text.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0) }
    guard parts.count == 2, abs(parts[0]) <= 90, abs(parts[1]) <= 180 else { return nil }
    return CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1])
}

extension MKPolyline {
    var mapPoints: [MKMapPoint] { Array(UnsafeBufferPointer(start: points(), count: pointCount)) }
}

func describe(_ item: MKMapItem) -> String {
    item.address?.fullAddress.replacingOccurrences(of: "\n", with: ", ") ?? ""
}

/// a place offered under a search box, apple only gives a suggestion's coordinate once it's picked
struct Found: Identifiable {
    let title: String
    let subtitle: String
    var place: Place?
    var suggestion: MKLocalSearchCompletion?
    /// the same place keeps its row while more is typed
    var id: String { "\(title)\n\(subtitle)" }
}

/// what one search box offers, apple's suggestions while typing, or full results after return
@MainActor @Observable
final class Finder: NSObject, MKLocalSearchCompleterDelegate {
    private(set) var found: [Found] = []
    private(set) var looking = false
    @ObservationIgnored private let completer = MKLocalSearchCompleter()
    @ObservationIgnored private let limit: Int
    /// suggestions can arrive after the box was cleared or return was pressed, those are ignored
    @ObservationIgnored private var typing = false
    @ObservationIgnored private var turn = 0

    init(limit: Int) {
        self.limit = limit
        super.init()
        completer.resultTypes = [.address, .pointOfInterest]
        completer.delegate = self
    }

    /// places near what the map shows come first
    func prefer(_ region: MKCoordinateRegion) { completer.region = region }

    func type(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return clear() }
        turn += 1
        looking = false
        if let c = parseCoordinate(text) {
            typing = false
            completer.cancel()
            let place = Place(name: "Dropped Pin", subtitle: "", coordinate: c)
            found = [Found(title: String(format: "%.6f, %.6f", c.latitude, c.longitude), subtitle: "Coordinates", place: place)]
            return
        }
        typing = true
        completer.queryFragment = text
    }

    func clear() {
        turn += 1
        typing = false
        looking = false
        completer.cancel()
        found = []
    }

    /// everything apple finds for the text, none if something else was typed meanwhile
    func search(_ text: String) async -> [Place]? {
        clear()
        let mine = turn
        looking = true
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        let items = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
        guard turn == mine else { return nil }
        looking = false
        let places = items.prefix(limit).map {
            Place(name: $0.name ?? text, subtitle: describe($0), coordinate: $0.location.coordinate)
        }
        offer(places.map { Found(title: $0.name, subtitle: $0.subtitle, place: $0) })
        return places
    }

    /// where an offered place is, none if apple can't say or something else was typed meanwhile
    func locate(_ pick: Found) async -> Place? {
        if let place = pick.place { return place }
        guard let suggestion = pick.suggestion else { return nil }
        turn += 1
        typing = false
        let mine = turn
        looking = true
        let item = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: suggestion)).start().mapItems.first
        guard turn == mine else { return nil }
        looking = false
        return item.map { Place(name: $0.name ?? pick.title, subtitle: describe($0), coordinate: $0.location.coordinate) }
    }

    private func offer(_ all: [Found]) {
        var seen = Set<String>()
        found = Array(all.filter { seen.insert($0.id).inserted }.prefix(limit))
    }

    // mapkit calls these on the main thread
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated {
            guard typing else { return }
            offer(self.completer.results.map { Found(title: $0.title, subtitle: $0.subtitle, suggestion: $0) })
        }
    }

    /// typing fast can fail one lookup, the next letter tries again, so keep what's shown
    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {}
}

// MARK: - views

extension ShapeStyle where Self == Color {
    /// the blue of the mac's own buttons and highlights, #007AFF, swiftui's .blue is a different one
    static var macBlue: Color { Color(red: 0, green: 122 / 255, blue: 1) }

    /// for small text and icons, that blue is too dark to read on dark glass, apple maps uses cyan there too
    static var macBlueText: Color {
        Color(nsColor: NSColor(name: nil) { look in
            look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .systemCyan : NSColor(Color.macBlue)
        })
    }
}

/// the stroke under the pointer while drawing, in screen points
@Observable final class Sketch {
    var points: [CGPoint] = []

    func add(from start: CGPoint, to point: CGPoint) {
        if points.isEmpty { points = [start] }
        // a point every couple of pixels is smooth enough, the engine thins it to 5 m steps anyway
        if let last = points.last, hypot(point.x - last.x, point.y - last.y) >= 2 { points.append(point) }
    }
}

/// draws the stroke straight onto the screen as it goes, only this view redraws while dragging
struct SketchLine: View {
    let sketch: Sketch

    var body: some View {
        Path { $0.addLines(sketch.points) }
            .stroke(.macBlue, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            .allowsHitTesting(false)
    }
}

/// catches clicks and drags for drawing and lets everything else through, so two fingers still move, zoom and turn the
/// map, a swiftui drag gesture needs the map's own panning off, which stops the trackpad too
struct DrawPad: NSViewRepresentable {
    var moved: (_ from: CGPoint, _ to: CGPoint) -> Void
    var ended: (_ at: CGPoint) -> Void

    final class Pad: NSView {
        var moved: (CGPoint, CGPoint) -> Void = { _, _ in }
        var ended: (CGPoint) -> Void = { _ in }
        private var start = CGPoint.zero

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            // control-click is a right-click, for the map's menu
            guard let event = NSApp.currentEvent, !event.modifierFlags.contains(.control),
                  [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) else { return nil }
            return super.hitTest(point)
        }

        private func spot(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

        override func mouseDown(with event: NSEvent) { start = spot(event) }

        override func mouseDragged(with event: NSEvent) {
            let point = spot(event)
            // a shaky click isn't a drag
            if hypot(point.x - start.x, point.y - start.y) >= 3 { moved(start, point) }
        }

        override func mouseUp(with event: NSEvent) { ended(spot(event)) }
    }

    func makeNSView(context: Context) -> Pad { Pad() }

    func updateNSView(_ pad: Pad, context: Context) {
        pad.moved = moved
        pad.ended = ended
    }
}

/// a row of icons with one picked, like the car, walk and transit switch in apple maps
struct IconSwitch<T: Hashable>: View {
    @Binding var selection: T
    let items: [(value: T, name: String, icon: String)]
    @Namespace private var space

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.value) { item in
                let on = selection == item.value
                Button {
                    withAnimation(.snappy(duration: 0.25)) { selection = item.value }
                } label: {
                    Image(systemName: item.icon)
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background {
                            if on {
                                // white in light mode, light gray in dark
                                Capsule().fill(Color(nsColor: .controlColor)).matchedGeometryEffect(id: "picked", in: space)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(item.name)
                .accessibilityLabel(item.name)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(.quaternary))
    }
}

/// a white icon or number on a solid circle, glass washes out .red and the other named colors, so these are fixed
struct Badge: View {
    let icon: String
    let color: Color
    var size: CGFloat = 20

    static let green = Color(red: 0.204, green: 0.78, blue: 0.349)
    static let red = Color(red: 1, green: 0.22, blue: 0.235)
    static let orange = Color(red: 1, green: 0.553, blue: 0.157)

    var body: some View {
        Group {
            if Int(icon) == nil { Image(systemName: icon).contentTransition(.symbolEffect(.replace)) } else { Text(icon) }
        }
        .font(.system(size: size * 0.5, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(Circle().fill(color))
    }
}

/// the phone on the map, like maps' own blue dot
struct PhoneDot: View {
    var active: Bool
    @State private var pulse = false

    var body: some View {
        let color: Color = active ? .macBlue : .gray
        ZStack {
            Circle()
                .fill(color.opacity(0.3))
                .frame(width: 44, height: 44)
                .scaleEffect(pulse ? 1 : 0.4)
                .opacity(pulse ? 0 : 1)
            Circle()
                .fill(.white)
                .frame(width: 22, height: 22)
                .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
            Circle()
                .fill(color)
                .frame(width: 15, height: 15)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) { pulse = true }
        }
    }
}

struct ContentView: View {
    @State private var manager = Manager()
    @State private var camera: MapCameraPosition = .region(MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.3349, longitude: -122.0090),
        span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
    @State private var query = ""
    @State private var finder = Finder(limit: 6)
    /// the picked spot when no phone is connected yet
    @State private var draft: Place?
    /// last pointer position over the map, used as the right-click spot
    @State private var pointer: CGPoint?
    @FocusState private var searchFocused: Bool
    @State private var mode: Mode = .spot
    /// the start, any stops along the way, then the destination
    @State private var stops: [Place?] = [nil, nil]
    /// which of the stops the next map click or search fills in
    @State private var editing = 0
    @State private var travel: Travel = .walk
    /// one apple route between each pair of stops
    @State private var legs: [MKRoute] = []
    @State private var routing = false
    @State private var routeProblem: String?
    /// metres a second picked on the slider, nil goes at the route's own pace
    @State private var customSpeed: Double?
    @State private var now = Date()
    @State private var routeRequest = 0
    @State private var mac = Here()
    /// what's typed into the stop being edited, and the places it found
    @State private var stopQuery = ""
    @State private var stopFinder = Finder(limit: 4)
    @FocusState private var stopFocused: Bool
    @AppStorage("askedForStar") private var askedForStar = false
    /// a path drawn by hand, one list per drag or click, each carrying on from the last
    @State private var strokes: [[CLLocationCoordinate2D]] = []
    /// how far wander strays from its spot, in metres
    @State private var wanderRadius: CLLocationDistance = 40
    /// the stroke being drawn right now, on screen, kept apart so the map isn't redrawn on every move
    @State private var sketch = Sketch()
    @State private var askingForStar = false
    @Namespace private var mapScope
    private let panelWidth: CGFloat = 320
    @State private var settingUpAway = false

    private var phone: Phone? { manager.selectedPhone }
    private var current: Place? { phone?.selected ?? draft }
    private var start: Place? { stops.first ?? nil }
    private var destination: Place? { stops.last ?? nil }
    private var distance: CLLocationDistance { legs.reduce(0) { $0 + $1.distance } }
    /// how fast the phone will travel, the slider's pick or the pace apple expects
    private var speed: Double {
        if let customSpeed { return customSpeed }
        if mode == .draw { return travel.usualSpeed }
        let time = legs.reduce(0) { $0 + $1.expectedTravelTime }
        return time > 0 && distance > 0 ? distance / time : travel.usualSpeed
    }

    var body: some View {
        ZStack {
            MapReader { proxy in
                Map(position: $camera, scope: mapScope) {
                    if mode == .route {
                        ForEach(legs.indices, id: \.self) { i in
                            // apple's own route line turns the whole map into a plainer one, the same points as a
                            // plain line don't
                            MapPolyline(points: legs[i].polyline.mapPoints).stroke(.macBlue, lineWidth: 6)
                        }
                        ForEach(stops.indices, id: \.self) { i in
                            if let stop = stops[i] {
                                if i == 0 {
                                    Marker("Start", systemImage: travel.icon, coordinate: stop.coordinate).tint(.green)
                                } else if i == stops.count - 1 {
                                    Marker("Destination", systemImage: "flag.fill", coordinate: stop.coordinate).tint(.red)
                                } else {
                                    Marker("Stop \(i)", monogram: Text("\(i)"), coordinate: stop.coordinate).tint(.orange)
                                }
                            }
                        }
                    } else if mode == .draw {
                        if path.count > 1 {
                            MapPolyline(coordinates: path).stroke(.macBlue, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                        }
                        if let first = path.first {
                            Marker("Start", systemImage: travel.icon, coordinate: first).tint(.green)
                        }
                        if path.count > 1, let last = path.last {
                            Marker("End", systemImage: "flag.fill", coordinate: last).tint(.red)
                        }
                    } else {
                        ForEach(manager.phones) { p in
                            if let place = p.selected, !p.isResting(at: place.coordinate) {
                                // named after the place, only the phone's own dot carries its name
                                Marker(place.name, systemImage: "mappin", coordinate: place.coordinate)
                                    .tint(p.id == manager.selectedID ? .macBlue : .gray)
                            }
                        }
                        if phone == nil, let draft {
                            Marker(draft.name, systemImage: "mappin", coordinate: draft.coordinate).tint(.macBlue)
                        }
                        if mode == .wander, let c = current?.coordinate {
                            MapCircle(center: c, radius: wanderRadius)
                                .foregroundStyle(.macBlue.opacity(0.12))
                                .stroke(.macBlue.opacity(0.5), lineWidth: 1.5)
                        }
                    }
                    ForEach(manager.phones) { p in
                        if let here = p.position(at: now) ?? (p.connected && !p.away ? mac.coordinate : nil) {
                            Annotation(p.name, coordinate: here, anchor: .center) {
                                PhoneDot(active: p.id == manager.selectedID)
                            }
                        }
                    }
                }
                .mapStyle(.standard(elevation: .realistic))
                .mapControls { MapScaleView() }
                // centers places in the part of the map the panel doesn't cover
                .safeAreaPadding(.leading, panelWidth + 16)
                // the padding above shifts the map's own local space, so points are all in the window's
                .onTapGesture(coordinateSpace: .global) { point in
                    guard mode != .draw, let c = proxy.convert(point, from: .global) else { return }
                    pick(c)
                }
                .overlay { SketchLine(sketch: sketch).ignoresSafeArea() }
                .overlay {
                    if mode == .draw {
                        DrawPad { from, to in
                            sketch.add(from: from, to: to)
                        } ended: { point in
                            searchFocused = false
                            // onto the map once the drag is done, rounding off the shaky bits, a plain click adds a
                            // straight bit
                            let stroke = sketch.points.compactMap { proxy.convert($0, from: .global) }
                            sketch.points = []
                            if stroke.count > 1 {
                                strokes.append(smoothed(stroke))
                            } else if let c = proxy.convert(point, from: .global) {
                                strokes.append([c])
                            }
                        }
                        .ignoresSafeArea()
                    }
                }
                // swiftui's context menu doesn't report where it was opened, so track the pointer instead
                .onContinuousHover(coordinateSpace: .global) { phase in
                    if case .active(let point) = phase { pointer = point }
                }
                .contextMenu {
                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        mode = .spot
                        pick(c)
                        setLocation(c)
                    } label: {
                        Label("Set Location Here", systemImage: "location.fill")
                    }
                    .disabled(!canAct)

                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        mode = .wander
                        pick(c)
                        wanderAround(c)
                    } label: {
                        Label("Wander Here", systemImage: "figure.walk.motion")
                    }
                    .disabled(!canAct)

                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        mode = .spot
                        pick(c)
                    } label: {
                        Label("Drop Pin Here", systemImage: "mappin")
                    }

                    Divider()

                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        mode = .route
                        editing = 0
                        pick(c)
                    } label: {
                        Label("Route From Here", systemImage: "circle.circle")
                    }

                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        mode = .route
                        addStop()
                        pick(c)
                    } label: {
                        Label("Add Stop Here", systemImage: "mappin.and.ellipse")
                    }
                    .disabled(destination == nil || stops.count >= maxStops)

                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        mode = .route
                        editing = stops.count - 1
                        pick(c)
                    } label: {
                        Label("Route To Here", systemImage: "flag")
                    }

                    Divider()

                    Button {
                        guard let c = pointerCoordinate(proxy) else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(c.text(6), forType: .string)
                    } label: {
                        Label("Copy Coordinates", systemImage: "doc.on.doc")
                    }

                    Divider()

                    Button(action: reset) {
                        Label("Reset to Real GPS", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!canAct)
                }
            }
            .onMapCameraChange(frequency: .onEnd) { map in
                finder.prefer(map.region)
                stopFinder.prefer(map.region)
            }
            .ignoresSafeArea()

            floating
        }
        .mapScope(mapScope)
        .animation(.spring(duration: 0.4), value: phone?.message)
        .task {
            await manager.refresh()
            // keep the connection status current while the app is open
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                await manager.refresh()
            }
        }
        .task {
            while !Task.isCancelled {
                await manager.refreshAway()
                try? await Task.sleep(for: .seconds(20))
            }
        }
        // moves the phones' dots along their routes
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                now = Date()
            }
        }
        .onChange(of: editing) {
            stopQuery = ""
            stopFinder.clear()
        }
        .onChange(of: query) { finder.type(query) }
        .onChange(of: stopQuery) { stopFinder.type(stopQuery) }
        .onChange(of: manager.selectedID) {
            finder.clear()
            if mode != .route, let place = current { fly(to: place.coordinate) }
        }
        .onChange(of: mode) {
            query = ""
            // start the route from wherever the phone is set to, so the next click picks the destination
            if mode == .route && start == nil, let current {
                stops[0] = current
                editing = stops.count - 1
                Task { await planRoute() }
            }
        }
        .onChange(of: travel) {
            // a walking pace makes no sense for a drive, or the other way round
            customSpeed = nil
            Task { await planRoute() }
        }
        .alert("Enjoying changemylocation?", isPresented: $askingForStar) {
            Button("Star on GitHub") { NSWorkspace.shared.open(URL(string: "https://github.com/meekwilliam/changemylocation")!) }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("It's free and open source. A star on GitHub helps it grow, which keeps the updates and new features coming.")
        }
        // opened from the menu under the app's name, few people need it
        .focusedSceneValue(\.settingUpAway, $settingUpAway)
        .sheet(isPresented: $settingUpAway) {
            AwaySetup(phone: phone) { await manager.refreshAway() }
        }
        // with nothing picked, open on where the mac is rather than the default spot
        .onChange(of: mac.coordinate == nil) {
            if current == nil, let c = mac.coordinate { fly(to: c) }
        }
    }

    // MARK: panel

    /// one sheet of glass with plain fills inside, like apple maps, apple's advice is to never stack glass on glass
    private var panel: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 12) {
                    header
                    IconSwitch(selection: $mode, items: [(.spot, "Spot", "mappin"),
                                                         (.route, "Route", "point.topleft.down.to.point.bottomright.curvepath"),
                                                         (.draw, "Draw", "scribble"),
                                                         (.wander, "Wander", "figure.walk.motion")])
                    // sized by the route layout, the tallest, so the panel keeps its size when switching
                    routeBody
                        .opacity(mode == .route ? 1 : 0)
                        .allowsHitTesting(mode == .route)
                        .accessibilityHidden(mode != .route)
                        .overlay {
                            if mode == .draw { drawBody } else if mode != .route { spotBody }
                        }
                }
                .padding(14)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))

                if phone?.developerMode == false {
                    warning("Turn on Developer Mode on the iPhone: Settings › Privacy & Security › Developer Mode. Not there? Unlock the iPhone, then close Settings and open it again.",
                            icon: "wrench.and.screwdriver.fill")
                }
                if !Engine.installed {
                    warning("The app is missing its engine. Download changemylocation again.", icon: "exclamationmark.triangle.fill")
                }
            }
        }
        .frame(width: panelWidth)
        .animation(.spring(duration: 0.35), value: phone?.holding)
    }

    private var header: some View {
        VStack(spacing: 2) {
            Text(phone?.name ?? "No iPhone").font(.system(size: 13, weight: .semibold))
            HStack(spacing: 4) {
                if phone?.holding == true {
                    Image(systemName: "location.fill")
                        .foregroundStyle(.macBlueText)
                        .help("Holding a location")
                        .accessibilityLabel("Holding a location")
                }
                Text(phone == nil && Engine.installed ? "Plug it in, or unlock it on this Wi-Fi" : manager.statusText)
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11, weight: .medium))
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity)
    }

    /// everything on top of the map, apart from body, which the compiler gives up on when it gets longer
    @ViewBuilder private var floating: some View {
        panel
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

        VStack(spacing: 8) {
            MapZoomStepper(scope: mapScope)
            MapPitchToggle(scope: mapScope)
                .frame(width: 36, height: 36)
                .glassEffect(.regular.interactive(), in: .circle)
            MapCompass(scope: mapScope)
        }
        .mapControlVisibility(.visible)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

        ZStack {
            if manager.phones.count > 1 { tabBar.transition(.opacity) }
        }
        .padding(.top, 20)
        .padding(.leading, 20)
        .padding(.trailing, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.spring(duration: 0.4), value: manager.phones.count)

        VStack(spacing: 12) {
            searchArea
            if let phone, !phone.message.isEmpty { notice(phone) }
        }
        .padding(.top, 66)
        .padding(.horizontal, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: tabs

    /// only there with more than one iphone, the panel names the picked one either way
    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(manager.phones) { p in
                        tab(for: p)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tab(for p: Phone) -> some View {
        let isSelected = p.id == manager.selectedID
        return Button {
            withAnimation(.spring(duration: 0.3)) { manager.selectedID = p.id }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "iphone")
                Text(p.name).lineLimit(1)
                if p.holding {
                    Image(systemName: "location.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(isSelected ? Color.white : Color.macBlueText)
                }
            }
            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .opacity(p.connected ? 1 : 0.55)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .glassEffect(isSelected ? .regular.tint(.macBlue).interactive() : .regular.interactive(), in: .capsule)
    }

    // MARK: search

    private var searchArea: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search an address, place, or \"lat, lon\"", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($searchFocused)
                .onSubmit { Task { await search() } }
                .onExitCommand { query = "" }
            if finder.looking {
                ProgressView().controlSize(.small)
            } else if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(.regular.interactive(), in: .capsule)
        // floats over the map, a list in the column would push the notice down
        .overlay(alignment: .top) { searchResults.offset(y: 56) }
        .frame(maxWidth: 520)
        .animation(.spring(duration: 0.3), value: finder.found.map(\.id))
        .zIndex(1)
    }

    @ViewBuilder private var searchResults: some View {
        if !finder.found.isEmpty {
            placeRows(finder.found, pick: choose)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                .transition(.opacity)
        }
    }

    private func placeList(_ places: [Found], pick: @escaping (Found) -> Void) -> some View {
        placeRows(places, pick: pick).background(.quaternary, in: .rect(cornerRadius: 14))
    }

    private func placeRows(_ places: [Found], pick: @escaping (Found) -> Void) -> some View {
        VStack(spacing: 0) {
            ForEach(places) { place in
                Button { pick(place) } label: {
                    HStack(spacing: 10) {
                        Badge(icon: "mappin", color: Badge.red, size: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(place.title).font(.system(size: 13, weight: .medium))
                            if !place.subtitle.isEmpty {
                                Text(place.subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if place.id != places.last?.id { Divider().padding(.leading, 42) }
            }
        }
    }

    // MARK: spot and wander

    private var spotBody: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Badge(icon: mode == .wander ? "figure.walk.motion" : phone?.holding == true ? "location.fill" : "mappin",
                      color: .macBlue, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(current?.name ?? "No Location Selected")
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    if let current {
                        if !current.subtitle.isEmpty {
                            Text(current.subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text(current.coordinate.text(6))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        Text("Click the map or search above.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(.quaternary, in: .rect(cornerRadius: 14))

            if mode == .wander {
                radiusRow
            }
            Spacer(minLength: 0)
            if mode == .wander {
                actions("Start Wandering", icon: "figure.walk.motion", ready: current != nil) {
                    if let c = current?.coordinate { wanderAround(c) }
                }
            } else {
                actions("Set Location", icon: "location.fill", ready: current != nil) {
                    if let c = current?.coordinate { setLocation(c) }
                }
            }
        }
    }

    /// spread out like the speed slider, so small circles are easy to pick
    private var radiusRow: some View {
        let us = Self.speedUnit.name == "mph"
        let feet = 3.28084, low = us ? 30.0 : 10, high = us ? 1500.0 : 500
        let shown = us ? wanderRadius * feet : wanderRadius
        let value = Binding<Double>(
            get: { log(shown / low) / log(high / low) },
            set: {
                let picked = low * pow(high / low, $0), step = picked < 100 ? 5.0 : 10
                wanderRadius = (picked / step).rounded() * step / (us ? feet : 1)
            })
        return VStack(alignment: .leading, spacing: 8) {
            Text("Wanders within the radius.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Slider(value: value, in: 0...1) { dragging in
                    guard !dragging, let c = current?.coordinate else { return }
                    // the whole circle, with some map around it
                    let across = wanderRadius * 3
                    withAnimation(.easeInOut(duration: 0.5)) {
                        camera = .region(MKCoordinateRegion(center: c, latitudinalMeters: across, longitudinalMeters: across))
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("Radius")
                Text("\(Int(us ? (shown / 5).rounded() * 5 : shown.rounded())) \(us ? "ft" : "m")")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .frame(minWidth: 54, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
    }

    /// the mode's main button, the only blue one, then pause and reset
    private func actions(_ title: String, icon: String, ready: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: action) {
                HStack(spacing: 6) {
                    if phone?.busy == true {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: icon)
                    }
                    Text(title)
                }
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.macBlue)
            .disabled(!ready || !canAct)

            // shows while the phone is on a route or wandering, or paused part way
            if let phone, phone.paused != nil || phone.trip?.moving(at: now) == true {
                let paused = phone.paused != nil
                round(paused ? "play.fill" : "pause.fill", paused ? "Keep going from where it stopped" : "Stop moving here for now") {
                    Task { if paused { await phone.resume() } else { await phone.pause() } }
                }
                .disabled(!canAct)
            }

            round("arrow.counterclockwise", "Reset to real GPS", action: reset)
                .disabled(!canAct)
        }
        .controlSize(.extraLarge)
    }

    private func round(_ icon: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .help(name)
        .accessibilityLabel(name)
    }

    // MARK: route and draw

    private var routeBody: some View {
        VStack(spacing: 12) {
            // scrolls once there are too many stops to fit
            if stops.count > 4 {
                ScrollView { stopList }
                    .frame(height: 210)
                    .clipShape(.rect(cornerRadius: 14))
            } else {
                stopList
            }
            travelRow
            tripCard
            actions("Start Route", icon: "play.fill", ready: !legs.isEmpty && !routing, action: startRoute)
        }
    }

    private var stopList: some View {
        VStack(spacing: 0) {
            ForEach(stops.indices, id: \.self) { i in
                stopRow(i)
                if i == editing && !stopFinder.found.isEmpty {
                    placeList(stopFinder.found, pick: chooseStop).padding([.horizontal, .bottom], 8)
                }
                Divider().padding(.leading, 40)
            }
            let full = stops.count >= maxStops || destination == nil
            Button(action: addStop) {
                HStack(spacing: 10) {
                    Badge(icon: "plus", color: .macBlue)
                    Text("Add Stop").foregroundStyle(.macBlueText)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(full)
            .opacity(full ? 0.4 : 1)
        }
        .background(.quaternary, in: .rect(cornerRadius: 14))
    }

    private func stopRow(_ i: Int) -> some View {
        let place = stops[i]
        let active = editing == i
        let first = i == 0, last = i == stops.count - 1
        let name = first ? "Start" : last ? "Destination" : "Stop \(i)"
        return HStack(spacing: 10) {
            Badge(icon: first ? "figure.walk" : last ? "flag.fill" : "\(i)", color: first ? Badge.green : last ? Badge.red : Badge.orange)
            Group {
                if active {
                    // type a place right here, or click the map
                    TextField(place?.name ?? name, text: $stopQuery)
                        .textFieldStyle(.plain)
                        .focused($stopFocused)
                        .onSubmit { Task { await searchStop() } }
                        .accessibilityLabel(name)
                } else {
                    Text(place?.name ?? name)
                        .foregroundStyle(place == nil ? .secondary : .primary)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 0)
            if active && stopFinder.looking {
                ProgressView().controlSize(.mini)
            }
            if !first && !last {
                Button { removeStop(i) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove this stop")
                .accessibilityLabel("Remove this stop")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        // the stop the next click fills in
        .background { if active { RoundedRectangle(cornerRadius: 10).fill(.quaternary).padding(3) } }
        .contentShape(Rectangle())
        .onTapGesture {
            editing = i
            stopFocused = true
        }
        .help(name)
    }

    private var drawBody: some View {
        VStack(spacing: 12) {
            travelRow
            tripCard
            Spacer(minLength: 0)
            actions("Start Path", icon: "play.fill", ready: path.count > 1, action: startPath)
        }
        .background {
            // command or control z takes back the last bit, unless it's typing in the search box that should go back
            ForEach([EventModifiers.command, .control], id: \.rawValue) { key in
                Button("") { strokes.removeLast() }
                    .keyboardShortcut("z", modifiers: key)
            }
            .disabled(strokes.isEmpty || searchFocused && !query.isEmpty)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    /// walk or drive, then a slider from a slow walk to a fast drive, spread out so the walking end isn't cramped
    private var travelRow: some View {
        let unit = Self.speedUnit
        let top = unit.top
        let value = Binding<Double>(
            get: { log(max(1, speed * unit.factor)) / log(top) },
            set: { customSpeed = max(1, pow(top, $0).rounded()) / unit.factor })
        return VStack(spacing: 10) {
            IconSwitch(selection: $travel, items: [(.walk, "Walk", Travel.walk.icon), (.drive, "Drive", Travel.drive.icon)])
            HStack(spacing: 8) {
                Slider(value: value, in: 0...1)
                    .controlSize(.small)
                    .accessibilityLabel("Speed")
                Text("\(Int((speed * unit.factor).rounded())) \(unit.name)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .frame(minWidth: 54, alignment: .trailing)
                if customSpeed != nil {
                    Button("Auto") { customSpeed = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.macBlueText)
                        .help("Go at the usual \(travel.verb) pace")
                }
            }
            .padding(.horizontal, 4)
        }
    }

    /// mph where the roads use it, km/h elsewhere, the top of the slider in that unit
    private static let speedUnit: (name: String, factor: Double, top: Double) =
        Locale.current.measurementSystem == .us ? ("mph", 2.23694, 200) : ("km/h", 3.6, 300)

    /// how long and how far, outlined once it's ready to start, like the picked route in apple maps
    private var tripCard: some View {
        let ready = mode == .draw ? path.count > 1 : !legs.isEmpty && !routing && routeProblem == nil
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                if ready {
                    let metres = mode == .draw ? pathLength : distance
                    Text(Duration.seconds(max(60, metres / speed)).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                        .font(.system(size: 17, weight: .semibold))
                    Text("\(Measurement(value: metres, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))) · \(travel.verb)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else if mode == .draw {
                    hint("Draw a path")
                } else if routing {
                    hint("Finding a route…")
                } else if let routeProblem {
                    hint(routeProblem)
                } else {
                    hint("Click the map or type a place for each stop.")
                }
            }
            Spacer(minLength: 0)
            if mode == .draw && !strokes.isEmpty {
                Group {
                    round("arrow.uturn.backward", "Undo the last bit you drew") { strokes.removeLast() }
                    round("trash", "Clear the path and start again") { strokes = [] }
                }
                .controlSize(.large)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
        .background(.quaternary, in: .rect(cornerRadius: 14))
        .overlay { if ready { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.macBlue, lineWidth: 2) } }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
    }

    private func warning(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.orange)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .transition(.blurReplace)
    }

    private var canAct: Bool {
        Engine.installed && phone?.connected == true && phone?.busy != true
    }

    // MARK: actions

    private func setLocation(_ c: CLLocationCoordinate2D) {
        if let phone { Task { if await phone.set(c) { askForStarOnce() } } }
    }

    private func wanderAround(_ c: CLLocationCoordinate2D) {
        if let phone { Task { if await phone.wander(around: c, radius: wanderRadius) { askForStarOnce() } } }
    }

    /// once ever, a moment after the first location change that worked
    private func askForStarOnce() {
        guard !askedForStar else { return }
        askedForStar = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            askingForStar = true
        }
    }

    private func notice(_ phone: Phone) -> some View {
        Label {
            Text(phone.message).foregroundStyle(.primary)
        } icon: {
            Image(systemName: phone.messageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(phone.messageIsError ? .orange : .green)
        }
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(5)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func reset() {
        guard let phone else { return }
        Task {
            await phone.clear()
            if !phone.holding, !phone.away, let c = mac.coordinate { fly(to: c) }
        }
    }

    private func pointerCoordinate(_ proxy: MapProxy) -> CLLocationCoordinate2D? {
        pointer.flatMap { proxy.convert($0, from: .global) }
    }

    private func setCurrent(_ place: Place) {
        if let phone { phone.selected = place } else { draft = place }
    }

    /// a picked or searched place goes to the spot, or to the stop being edited
    private func put(_ place: Place) {
        finder.clear()
        // searching while drawing only moves the map there, the path is drawn by hand
        if mode == .draw { return }
        guard mode == .route else { return setCurrent(place) }
        let i = min(editing, stops.count - 1)
        stops[i] = place
        stopQuery = ""
        stopFinder.clear()
        // move on to the next empty stop, the last one stays picked so clicks keep moving the destination
        if let next = stops.indices.first(where: { stops[$0] == nil }) { editing = next } else { editing = i }
        Task { await planRoute() }
    }

    /// a new empty stop just before the destination, picked next
    private func addStop() {
        guard stops.count < maxStops else { return }
        stops.insert(nil, at: stops.count - 1)
        editing = stops.count - 2
        legs = []
    }

    private func removeStop(_ i: Int) {
        guard i > 0, i < stops.count - 1 else { return }
        stops.remove(at: i)
        if editing >= stops.count { editing = stops.count - 1 } else if editing > i { editing -= 1 }
        Task { await planRoute() }
    }

    /// swaps in a place's looked-up name wherever it's still in use
    private func rename(_ old: Place, to new: Place) {
        // the same place can be the spot and a stop on the route at once
        for i in stops.indices where stops[i] == old { stops[i] = new }
        if current == old { setCurrent(new) }
    }

    /// apple routes one leg at a time, so ask for each pair of stops in turn and join them up
    private func planRoute() async {
        legs = []
        routeProblem = nil
        let picked = stops.compactMap { $0 }
        guard picked.count == stops.count, picked.count > 1 else { return }
        let wanted = (picked.map(\.coordinate), travel)
        routeRequest += 1
        let ticket = routeRequest
        routing = true
        // only the latest request clears it, an older one can finish while a newer one is still working
        defer { if routeRequest == ticket { routing = false } }
        var found: [MKRoute] = []
        for (a, b) in zip(picked, picked.dropFirst()) {
            let request = MKDirections.Request()
            request.source = MKMapItem(location: CLLocation(latitude: a.coordinate.latitude, longitude: a.coordinate.longitude), address: nil)
            request.destination = MKMapItem(location: CLLocation(latitude: b.coordinate.latitude, longitude: b.coordinate.longitude), address: nil)
            request.transportType = travel.transport
            guard let leg = try? await MKDirections(request: request).calculate().routes.first else { found = []; break }
            found.append(leg)
        }
        // the stops or the travel mode changed while apple was working it out
        // compare spots, not places, a looked-up street name swaps in a renamed place at the same spot
        let latest = stops.compactMap { $0?.coordinate }
        guard routeRequest == ticket, latest.count == wanted.0.count, zip(latest, wanted.0).allSatisfy({ same($0, $1) }), travel == wanted.1 else { return }
        guard !found.isEmpty else {
            routeProblem = "Couldn't find a \(travel.verb) route between those places."
            return
        }
        legs = found
        guard mode == .route else { return }
        let box = found.dropFirst().reduce(found[0].polyline.boundingMapRect) { $0.union($1.polyline.boundingMapRect) }
        withAnimation(.easeInOut(duration: 0.8)) {
            camera = .rect(box.insetBy(dx: -box.width * 0.25 - 400, dy: -box.height * 0.25 - 400))
        }
    }

    private func same(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D) -> Bool {
        a?.latitude == b.latitude && a?.longitude == b.longitude
    }

    private func startRoute() {
        guard let phone, !legs.isEmpty, let destination else { return }
        // each leg starts where the last one ended, drop the repeat
        var points: [CLLocationCoordinate2D] = []
        for leg in legs {
            let list = leg.polyline.coordinateList
            points += points.isEmpty ? list : Array(list.dropFirst())
        }
        let speed = speed
        Task {
            if await phone.travel(points, speed: speed, seconds: distance / speed, to: destination.coordinate) {
                phone.selected = destination
                askForStarOnce()
            }
        }
    }

    /// the drawn path in one piece, each stroke carries on from where the last one ended
    private var path: [CLLocationCoordinate2D] { strokes.flatMap { $0 } }

    private var pathLength: CLLocationDistance {
        zip(path, path.dropFirst()).reduce(0) {
            $0 + CLLocation(latitude: $1.0.latitude, longitude: $1.0.longitude)
                .distance(from: CLLocation(latitude: $1.1.latitude, longitude: $1.1.longitude))
        }
    }

    /// rounds off the corners of a hand-drawn stroke so the phone glides along it, the ends stay put
    private func smoothed(_ points: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard points.count > 2 else { return points }
        var line = points
        // chaikin's corner cutting, two passes is smooth without drifting far from what was drawn
        for _ in 0..<2 {
            var next = [line[0]]
            for (a, b) in zip(line, line.dropFirst()) {
                next.append(CLLocationCoordinate2D(latitude: a.latitude * 0.75 + b.latitude * 0.25, longitude: a.longitude * 0.75 + b.longitude * 0.25))
                next.append(CLLocationCoordinate2D(latitude: a.latitude * 0.25 + b.latitude * 0.75, longitude: a.longitude * 0.25 + b.longitude * 0.75))
            }
            next.append(line[line.count - 1])
            line = next
        }
        return line
    }

    private func startPath() {
        guard let phone, path.count > 1, let end = path.last else { return }
        let points = path, speed = speed, seconds = pathLength / speed
        Task {
            if await phone.travel(points, speed: speed, seconds: seconds, to: end) {
                phone.selected = Place(name: "End of Path", subtitle: "", coordinate: end)
                askForStarOnce()
            }
        }
    }

    private func fly(to c: CLLocationCoordinate2D) {
        withAnimation(.easeInOut(duration: 0.8)) {
            camera = .region(MKCoordinateRegion(center: c, span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)))
        }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if let c = parseCoordinate(text) {
            pick(c)
            fly(to: c)
            return
        }
        _ = await finder.search(text)
    }

    /// what was typed into a stop, a "lat, lon" goes straight in, anything else is looked up
    private func searchStop() async {
        let text = stopQuery.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if let c = parseCoordinate(text) {
            pick(c)
            fly(to: c)
            return
        }
        let typed = editing
        // moved on to another stop while apple was looking
        guard let found = await stopFinder.search(text), editing == typed else { return }
        // one clear answer goes straight in
        if found.count == 1 {
            put(found[0])
            fly(to: found[0].coordinate)
        } else if found.isEmpty {
            routeProblem = "Couldn't find \"\(text)\"."
        }
    }

    private func choose(_ found: Found) {
        searchFocused = false
        Task {
            guard let place = await finder.locate(found) else { return }
            finder.clear()
            // typed coordinates get their address looked up like a click on the map
            if found.suggestion == nil, place.subtitle.isEmpty { pick(place.coordinate) } else { put(place) }
            fly(to: place.coordinate)
        }
    }

    private func chooseStop(_ found: Found) {
        let chosen = editing
        Task {
            guard let place = await stopFinder.locate(found), editing == chosen else { return }
            if found.suggestion == nil, place.subtitle.isEmpty { pick(place.coordinate) } else { put(place) }
            fly(to: place.coordinate)
        }
    }

    /// selects a raw coordinate and fills in its address in the background
    private func pick(_ c: CLLocationCoordinate2D) {
        let place = Place(name: "Dropped Pin", subtitle: "", coordinate: c)
        put(place)
        Task {
            guard let request = MKReverseGeocodingRequest(location: CLLocation(latitude: c.latitude, longitude: c.longitude)),
                  let item = try? await request.mapItems.first else { return }
            rename(place, to: Place(name: item.name ?? "Dropped Pin", subtitle: describe(item), coordinate: c))
        }
    }
}

// MARK: - away

/// sets a phone up to be reached over tailscale, once, while it's here
struct AwaySetup: View {
    let phone: Phone?
    let changed: () async -> Void
    @State private var address = ""
    @State private var working = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Use Away From Home").font(.system(size: 15, weight: .bold))
            if let phone { setup(phone) } else {
                Text("Plug in the iPhone first, or put it on this Wi-Fi. Then open this again.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 380, alignment: .leading)
    }

    @ViewBuilder private func setup(_ phone: Phone) -> some View {
        if let saved = phone.awayAddress {
            Label("\(phone.name) is set up at \(saved)", systemImage: "checkmark.circle.fill")
                .symbolRenderingMode(.multicolor)
            Text("Keep this Mac on and awake. The iPhone needs Tailscale connected and Wi-Fi, mobile data alone doesn't work.")
                .foregroundStyle(.secondary)
            Button("Remove", role: .destructive) {
                Task {
                    await phone.forgetAway()
                    await changed()
                }
            }
        } else {
            Text("With Tailscale, this Mac can change \(phone.name)'s location while it's on Wi-Fi somewhere else. Mobile data alone doesn't work.")
                .foregroundStyle(.secondary)
            Text("1. Get [Tailscale](https://tailscale.com/download) on this Mac and the iPhone, with the same account.\n2. Connect it on both.\n3. Enter the iPhone's address from the Tailscale app.")
            HStack {
                TextField("100.x.y.z", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(setUp)
                Button("Set Up", action: setUp)
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmed.isEmpty || working || phone.busy)
            }
            if working {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Pairing. Keep the iPhone unlocked.").foregroundStyle(.secondary)
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func setUp() {
        guard let phone, !trimmed.isEmpty, !working, !phone.busy else { return }
        working = true
        problem = nil
        Task {
            problem = await phone.setUpAway(at: trimmed)
            working = false
            await changed()
        }
    }
}

extension FocusedValues {
    /// whether the front window shows the setup, so the menu can open it there
    @Entry var settingUpAway: Binding<Bool>?
}

struct AwayMenuItem: View {
    @FocusedValue(\.settingUpAway) private var settingUpAway

    var body: some View {
        Button("Use Away From Home…") { settingUpAway?.wrappedValue = true }
            .disabled(settingUpAway == nil)
    }
}

// MARK: - app

@main
struct ChangeMyLocationApp: App {
    /// sparkle, checks the release feed in the background and installs signed updates in place
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        Self.keepLocationsFromOldName()
    }

    /// the app used to be called imsomeeked, bring over the spots each phone was holding under that name
    private static func keepLocationsFromOldName() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "movedFromImsomeeked"),
              let old = UserDefaults(suiteName: "com.meekwilliam.imsomeeked") else { return }
        for (key, value) in old.dictionaryRepresentation() where key.hasPrefix("held.") && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: "movedFromImsomeeked")
    }

    var body: some Scene {
        WindowGroup(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "changemylocation") {
            ContentView()
                .frame(minWidth: 760, minHeight: 600)
                // look for an update each time the app opens since sparkle alone waits a day, then hourly while it runs
                .task { if updater.updater.automaticallyChecksForUpdates { updater.updater.checkForUpdatesInBackground() } }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 780)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates(nil) }
                AwayMenuItem()
            }
        }
    }
}
