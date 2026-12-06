import Foundation
import SwiftUI

/// Voorbeeldfoto van een automodel van Wikipedia / Wikimedia Commons (vrije licentie, met bronvermelding).
struct CarPhoto: Codable, Hashable {
    let imageURL: URL
    let pageTitle: String
    let artist: String?
    let license: String?

    /// Tekst voor de bronvermelding, bv. "Wikimedia Commons · M. Jansen · CC BY-SA 4.0".
    var credit: String {
        ["Wikimedia Commons", artist, license].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum CarPhotoResult {
    case found(CarPhoto)
    case notFound
    /// Wikimedia vraagt om even te wachten (sinds 2026 strenge limieten voor apps zonder account).
    case rateLimited
    case failed
}

/// Zoekt voorbeeldfoto's zuinig: hooguit een paar API-verzoeken per model, met cache op het toestel
/// en respect voor de rate limits van Wikimedia (429 + Retry-After).
enum CarPhotoService {

    // MARK: - Netwerk

    /// Wikimedia eist een herkenbare User-Agent met contactgegevens; anders volgt snel 429.
    static let userAgent = "Kentr/1.0 (https://kent.lrvdlinden.app; iOS app by LRvdLinden)"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 2
        // Foto's en API-antwoorden op schijf bewaren, zodat ze niet steeds opnieuw worden opgehaald.
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 80 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    private enum FetchError: Error { case rateLimited, http(Int), network }

    private static func get(_ url: URL) async throws -> Data {
        if Cooldown.isActive { throw FetchError.rateLimited }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(userAgent, forHTTPHeaderField: "Api-User-Agent")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw FetchError.network
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 429 {
            let retry = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 600
            Cooldown.start(seconds: max(60, retry))
            throw FetchError.rateLimited
        }
        guard (200..<300).contains(status) else { throw FetchError.http(status) }
        return data
    }

    // MARK: - Publieke API

    /// Zoekt een passende foto bij merk + model. Met het bouwjaar kiest hij waar mogelijk
    /// de juiste generatie (Wikipedia heeft vaak aparte pagina's, bv. "BMW 3 Series (E90)").
    static func find(merk: String, model: String, bouwjaar: Int?) async -> CarPhotoResult {
        let brand = merk.trimmingCharacters(in: .whitespaces)
        guard !brand.isEmpty else { return .notFound }
        let names = ModelName.searchNames(brand: brand, model: model)
        let cacheKey = "\(brand.lowercased())|\(names.first?.lowercased() ?? "")|\(bouwjaar.map(String.init) ?? "-")"

        switch PhotoCache.lookup(cacheKey) {
        case .hit(let photo): return .found(photo)
        case .miss: return .notFound
        case .unknown: break
        }
        if Cooldown.isActive { return .rateLimited }

        do {
            let candidates = names.isEmpty ? [""] : names
            for host in ["en.wikipedia.org", "nl.wikipedia.org"] {
                for name in candidates {
                    if let photo = try await search(host: host, brand: brand, name: name, year: bouwjaar) {
                        PhotoCache.store(photo, for: cacheKey)
                        return .found(photo)
                    }
                }
            }
            PhotoCache.storeMiss(for: cacheKey)
            return .notFound
        } catch FetchError.rateLimited {
            return .rateLimited
        } catch {
            return .failed
        }
    }

    /// Downloadt de foto (uit de cache als hij al eens is opgehaald) en verkleint hem voor opslag.
    static func download(_ photo: CarPhoto) async -> Data? {
        guard let data = try? await get(photo.imageURL) else { return nil }
        return ImageTools.downscaled(data)
    }

    // MARK: - Wikipedia

    private struct SearchResponse: Decodable {
        struct Query: Decodable { let pages: [Page]? }
        struct Page: Decodable {
            let title: String
            let index: Int?
            let pageimage: String?
            let thumbnail: Thumb?
        }
        struct Thumb: Decodable { let source: String }
        let query: Query?
    }

    private struct ImageInfoResponse: Decodable {
        struct Query: Decodable { let pages: [Page]? }
        struct Page: Decodable { let imageinfo: [Info]? }
        struct Info: Decodable { let extmetadata: [String: Meta]? }
        struct Meta: Decodable { let value: FlexibleString? }
        let query: Query?
    }

    /// Eén verzoek: zoekresultaten mét hoofdfoto (thumbnail); daarna één verzoek voor de bronvermelding.
    private static func search(host: String, brand: String, name: String, year: Int?) async throws -> CarPhoto? {
        let query = name.isEmpty ? brand : "\(brand) \(name)"
        guard let url = apiURL(host: host, params: [
            ("action", "query"), ("format", "json"), ("formatversion", "2"), ("redirects", "1"),
            ("generator", "search"), ("gsrsearch", query), ("gsrlimit", "10"), ("gsrnamespace", "0"),
            ("prop", "pageimages"), ("piprop", "thumbnail|name"), ("pithumbsize", "1280"), ("pilicense", "free"),
        ]) else { return nil }

        let data = try await get(url)
        guard let pages = (try? JSONDecoder().decode(SearchResponse.self, from: data))?.query?.pages,
              let best = bestPage(pages, brand: brand, name: name, year: year),
              let file = best.pageimage,
              let thumb = best.thumbnail?.source,
              let imageURL = URL(string: thumb) else { return nil }

        let credit = (try? await credits(host: host, file: file)) ?? (nil, nil)
        return CarPhoto(imageURL: imageURL, pageTitle: best.title, artist: credit.0, license: credit.1)
    }

    /// Kiest de pagina waarvan de titel het best bij merk + model past.
    private static func bestPage(_ pages: [SearchResponse.Page], brand: String, name: String, year: Int?) -> SearchResponse.Page? {
        let brandKey = ModelName.fold(brand.split(separator: " ").first.map(String.init) ?? brand)
        let nameKey = ModelName.fold(name)
        let firstToken = ModelName.fold(name.split(separator: " ").first.map(String.init) ?? name)

        func score(_ page: SearchResponse.Page) -> Int? {
            guard let image = page.pageimage?.lowercased(), page.thumbnail != nil,
                  !image.hasSuffix(".svg"), !image.contains("logo"), !image.contains("emblem"),
                  !image.contains("badge") else { return nil }
            let title = ModelName.fold(page.title)
            guard title.contains(brandKey) else { return nil }
            var s = 100 - (page.index ?? 50)
            if nameKey.isEmpty { s += 50 }                                   // alleen merk bekend
            else if title == "\(brandKey) \(nameKey)" { s += 300 }           // "volkswagen golf"
            else if title.contains(nameKey) { s += 200 }                     // "volkswagen golf plus"
            else if !firstToken.isEmpty, title.contains(firstToken) { s += 120 }
            else { return nil }                                              // ander model: niet gebruiken
            // Lijsten, motoren, races e.d. overslaan.
            // Generatie: jaartallen in de bestandsnaam van de foto ("2005-2008_BMW_320i_(E90)…") vergelijken met het bouwjaar.
            if let year { s += yearScore(fileName: image, year: year) }
            for bad in ["list of", "lijst van", "engine", "motor", "racing", "rally", "concept", "disambiguation", "doorverwijspagina"]
            where title.contains(bad) { s -= 250 }
            return s > 0 ? s : nil
        }

        return pages.compactMap { p in score(p).map { (p, $0) } }.max { $0.1 < $1.1 }?.0
    }

    /// Pluspunten als de jaartallen in de bestandsnaam bij het bouwjaar passen, minpunten als ze ver weg liggen.
    static func yearScore(fileName: String, year: Int) -> Int {
        // Opnamedatums ("2011-07-17", "20080328") zijn geen bouwjaren: eerst weghalen.
        let digits = fileName.replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "\\d{4}-\\d{2}-\\d{2}", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\d{8}", with: " ", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: "(19[5-9]\\d|20[0-3]\\d)(?:\\s*-\\s*(19[5-9]\\d|20[0-3]\\d))?") else { return 0 }
        let range = NSRange(digits.startIndex..., in: digits)
        var best: Int?
        for match in regex.matches(in: digits, range: range) {
            guard let r1 = Range(match.range(at: 1), in: digits), let from = Int(digits[r1]) else { continue }
            var to = from
            if let r2 = Range(match.range(at: 2), in: digits), let t = Int(digits[r2]) { to = t }
            let score: Int
            if to > from, (from...to).contains(year) { score = 150 }
            else {
                let distance = min(abs(year - from), abs(year - to))
                switch distance {
                case 0...2: score = 120
                case 3...5: score = 0
                case 6...8: score = -60
                default: score = -150
                }
            }
            best = max(best ?? Int.min, score)
        }
        return best ?? 0
    }

    private static func credits(host: String, file: String) async throws -> (String?, String?) {
        guard let url = apiURL(host: host, params: [
            ("action", "query"), ("format", "json"), ("formatversion", "2"),
            ("titles", "File:\(file)"), ("prop", "imageinfo"),
            ("iiprop", "extmetadata"), ("iiextmetadatafilter", "Artist|LicenseShortName"),
        ]) else { return (nil, nil) }
        let data = try await get(url)
        let info = (try? JSONDecoder().decode(ImageInfoResponse.self, from: data))?.query?.pages?.first?.imageinfo?.first
        return (info?.extmetadata?["Artist"]?.value?.value.strippingHTML,
                info?.extmetadata?["LicenseShortName"]?.value?.value.strippingHTML)
    }

    private static func apiURL(host: String, params: [(String, String)]) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let query = params.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
        return URL(string: "https://\(host)/w/api.php?\(query)")
    }
}

// MARK: - Modelnaam uit RDW naar zoekterm

/// Zet de RDW-handelsbenaming om naar een modelnaam zoals Wikipedia die gebruikt.
/// Voorbeelden: "3ER REIHE"/"320I" → "3 Series", "C 180 KOMPRESSOR" → "C-Class",
/// "ID.3 PRO 150 KW" → "ID.3", "CORSA-C" → "Corsa", "KARL / VIVA" → "Karl", "TOYOTA YARIS HYBRID" → "Yaris".
enum ModelName {
    private static let noise: Set<String> = [
        "KW", "PK", "HYBRID", "PLUG-IN", "PHEV", "ELECTRIC", "EV", "E-TECH", "PRO", "PERFORMANCE",
        "TDI", "TSI", "TFSI", "FSI", "GTI", "HDI", "BLUEHDI", "DCI", "CDI", "CRDI", "D4D", "VVT-I", "MULTIJET",
        "KOMPRESSOR", "4MATIC", "QUATTRO", "4MOTION", "AUTOMAAT", "AUTOMATIC", "AUT", "SPORT", "SPORTS",
        "TOURER", "ESTATE", "STATION", "SW", "BREAK", "COMBI", "VARIANT", "AVANT", "TOURING", "SEDAN",
        "HATCHBACK", "CABRIO", "CABRIOLET", "COUPE", "LIMOUSINE", "5DRS", "3DRS", "5D", "3D", "AWD", "4WD", "4X4",
    ]

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .replacingOccurrences(of: "!", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Zoeknamen, van meest naar minst specifiek (hooguit twee).
    static func searchNames(brand: String, model: String) -> [String] {
        let b = brand.uppercased()
        var m = model.uppercased()
        // Merk soms vooraan herhaald ("TOYOTA YARIS", "PEUGEOT 107").
        if m.hasPrefix(b + " ") { m = String(m.dropFirst(b.count + 1)) }
        // Alternatieve namen of toevoegingen: "KARL / VIVA", "GOLF; 1.6", "206 (2A/C)".
        if let cut = m.firstIndex(where: { "/;,(".contains($0) }) { m = String(m[..<cut]) }
        m = m.trimmingCharacters(in: .whitespaces)
        guard !m.isEmpty else { return [] }

        var tokens = m.split(separator: " ").map(String.init)

        // BMW: "3ER REIHE", "320I", "118D", "330E" → "3 Series"; "X1 SDRIVE20I" → "X1"; "IX1" → "iX1".
        if b == "BMW", let first = tokens.first {
            if first.hasSuffix("ER"), let d = first.first, d.isNumber { return ["\(d) Series"] }
            if first.count >= 3, first.prefix(3).allSatisfy(\.isNumber), let d = first.first { return ["\(d) Series"] }
            if first.hasPrefix("IX") { return ["i" + String(first.dropFirst())] }
            if first.hasPrefix("X") || first.hasPrefix("Z") || first.hasPrefix("I") { return [first] }
        }
        // Mercedes-Benz: "C 180", "A200", "GLC 300 E" → "C-Class" / "GLC".
        if b == "MERCEDES-BENZ", let first = tokens.first {
            let letters = String(first.prefix { $0.isLetter })
            if ["A", "B", "C", "E", "G", "S", "V", "R", "M"].contains(letters) { return ["\(letters)-Class"] }
            if !letters.isEmpty { return [letters.count <= 3 ? letters : letters.prefix(1).uppercased() + letters.dropFirst().lowercased()] }
        }

        // Generatieletter achteraan ("CORSA-C", "MERIVA-A") weglaten.
        if let first = tokens.first, let dash = first.lastIndex(of: "-"),
           first.distance(from: dash, to: first.endIndex) == 2, first.last?.isLetter == true, first.count > 3 {
            tokens[0] = String(first[..<dash])
        }
        // Motor-/uitvoeringswoorden en getallen met eenheden weglaten (het eerste woord blijft altijd staan).
        let head = tokens.first
        tokens = tokens.enumerated().compactMap { i, t in
            if i == 0 { return t }
            if noise.contains(t) { return nil }
            if t.first?.isNumber == true { return nil }                 // 1.6, 150, 150KW
            return t
        }
        guard let first = head else { return [] }

        func pretty(_ t: String) -> String {
            if t.contains(where: \.isNumber) || t.count <= 3 { return t }   // 208, C-HR, ID.3, UP!
            return t.prefix(1).uppercased() + t.dropFirst().lowercased()
        }
        var names: [String] = []
        if tokens.count >= 2 {
            names.append("\(pretty(first)) \(pretty(tokens[1]))")            // "Golf Plus", "Yaris Cross"
        }
        names.append(pretty(first))                                          // "Golf"
        return names
    }
}

// MARK: - Cache en wachttijd

private enum PhotoCache {
    enum Result { case hit(CarPhoto), miss, unknown }
    private struct Entry: Codable { let photo: CarPhoto?; let date: Date }
    private static let key = "photo.cache.v2"
    private static let hitTTL: TimeInterval = 60 * 24 * 3600
    private static let missTTL: TimeInterval = 3 * 24 * 3600

    private static func load() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let dict = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return dict
    }

    private static func save(_ dict: [String: Entry]) {
        var trimmed = dict
        if dict.count > 400 {
            trimmed = [:]
            for (k, v) in dict.sorted(by: { $0.value.date > $1.value.date }).prefix(400) { trimmed[k] = v }
        }
        if let data = try? JSONEncoder().encode(trimmed) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func lookup(_ k: String) -> Result {
        guard let e = load()[k] else { return .unknown }
        let age = Date.now.timeIntervalSince(e.date)
        if let photo = e.photo { return age < hitTTL ? .hit(photo) : .unknown }
        return age < missTTL ? .miss : .unknown
    }

    static func store(_ photo: CarPhoto, for k: String) {
        var d = load()
        d[k] = Entry(photo: photo, date: .now)
        save(d)
    }

    static func storeMiss(for k: String) {
        var d = load()
        d[k] = Entry(photo: nil, date: .now)
        save(d)
    }
}

/// Na een 429 van Wikimedia even niets meer vragen.
private enum Cooldown {
    private static let key = "photo.cooldownUntil"
    static var isActive: Bool {
        (UserDefaults.standard.object(forKey: key) as? Date).map { $0 > .now } ?? false
    }
    static func start(seconds: TimeInterval) {
        UserDefaults.standard.set(Date.now.addingTimeInterval(seconds), forKey: key)
    }
}

private extension String {
    /// Verwijdert HTML-tags en overbodige witruimte uit Wikimedia-metadata.
    var strippingHTML: String {
        replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

// MARK: - Weergave

/// Toont een voorbeeldfoto bij een RDW-voertuig (Opzoeken / Terugvinden), met bronvermelding.
struct VehiclePhotoView: View {
    let merk: String
    let model: String
    let bouwjaar: Int?

    @AppStorage("photo.autoSearch") private var autoSearch = true
    @State private var image: UIImage?
    @State private var credit: String?
    @State private var state: LoadState = .idle

    private enum LoadState { case idle, loading, done, rateLimited }

    var body: some View {
        Group {
            if let image {
                VStack(alignment: .leading, spacing: 6) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 190)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .accessibilityLabel("Voorbeeldfoto van een \(merk) \(model)")
                    if let credit {
                        Text("Voorbeeldfoto, niet jouw auto · \(credit)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            } else if state == .loading {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.secondary.opacity(0.1))
                    .frame(height: 190)
                    .overlay { ProgressView() }
            } else if state == .rateLimited {
                Label("Voorbeeldfoto even niet beschikbaar: Wikimedia vraagt om te wachten. Probeer het later opnieuw.",
                      systemImage: "photo.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: "\(merk)|\(model)") {
            guard autoSearch else { state = .done; return }
            image = nil
            credit = nil
            state = .loading
            switch await CarPhotoService.find(merk: merk, model: model, bouwjaar: bouwjaar) {
            case .found(let photo):
                if let data = await CarPhotoService.download(photo), let ui = UIImage(data: data) {
                    image = ui
                    credit = photo.credit
                }
                state = .done
            case .rateLimited:
                state = .rateLimited
            case .notFound, .failed:
                state = .done
            }
        }
    }
}
