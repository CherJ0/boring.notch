//
//  DigKitController.swift
//  boringNotch
//
//  Source « DigKit » : le lecteur de DigKit (application locale, http://127.0.0.1:8765).
//  DigKit publie ce qu'il joue sur /api/lecture-etat ; on lui renvoie les commandes du notch
//  sur /api/lecture-commande. Rien n'est stocké : si DigKit n'est pas lancé, la source reste muette.
//

import Foundation
import AppKit
import Combine

final class DigKitController: MediaControllerProtocol {
    // MARK: - Published Properties
    @Published private var playbackState = PlaybackState(bundleIdentifier: DigKitController.bundleIdentifier)

    static let bundleIdentifier = "app.digkit.ordinateur"
    private static let racine = URL(string: "http://127.0.0.1:8765")!

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool { true }
    /// Le cœur du notch = « Je garde » de DigKit, pour les morceaux de la liste (pas les fichiers de la collection).
    var supportsFavorite: Bool { true }

    // MARK: - Private Properties
    private var timer: Timer?
    private var requeteEnCours = false
    private var derniereReponse = Date.distantPast
    private var dernierePochette: String?
    private var pochettes: [String: Data] = [:]
    private var videDepuis: Date?
    private var numero = ""

    private struct Etat: Decodable {
        let titre: String?
        let artiste: String?
        let pochette: String?
        let position: Double?
        let duree: Double?
        let enLecture: Bool?
        let maj: Double?
        let n: String?
        let garde: Bool?
    }

    private struct Reponse: Decodable {
        let etat: Etat?
    }

    // MARK: - Initialization
    init() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { await self?.updatePlaybackInfo() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        Task { await updatePlaybackInfo() }
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - MediaControllerProtocol
    func play() async { await envoyer("play") }
    func pause() async { await envoyer("pause") }
    func togglePlay() async { await envoyer("toggle") }
    func nextTrack() async { await envoyer("next") }
    func previousTrack() async { await envoyer("previous") }

    func seek(to time: Double) async {
        await envoyer("seek", valeur: time)
    }

    func setVolume(_ level: Double) async {
        await envoyer("volume", valeur: max(0, min(1, level)))
    }

    func toggleShuffle() async {}
    func toggleRepeat() async {}
    func setFavorite(_ favorite: Bool) async {
        // Le cœur change tout de suite ; l'état relu ensuite confirme (ou corrige).
        var etat = playbackState
        etat.isFavorite = favorite
        playbackState = etat

        if favorite {
            // Même clic que le bouton « Je garde » du lecteur DigKit : il passe à « Gardé ».
            await envoyer("garder")
            try? await Task.sleep(for: .milliseconds(900))
            await updatePlaybackInfo()
            return
        }

        // Le lecteur DigKit n'a pas de « Je ne garde plus » : on retire le choix dans la liste.
        guard !numero.isEmpty,
              let chemin = numero.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            await updatePlaybackInfo()
            return
        }
        var requete = URLRequest(url: Self.racine.appendingPathComponent("api/morceaux/\(chemin)"))
        requete.httpMethod = "PATCH"
        requete.timeoutInterval = 2
        requete.setValue("application/json", forHTTPHeaderField: "Content-Type")
        requete.httpBody = try? JSONSerialization.data(withJSONObject: ["voulu": false])
        _ = try? await URLSession.shared.data(for: requete)
        await updatePlaybackInfo()
    }

    func isActive() -> Bool {
        guard Date().timeIntervalSince(derniereReponse) < 3 else { return false }
        return !playbackState.title.isEmpty || playbackState.isPlaying
    }

    func updatePlaybackInfo() async {
        guard !requeteEnCours else { return }
        requeteEnCours = true
        defer { requeteEnCours = false }

        var requete = URLRequest(url: Self.racine.appendingPathComponent("api/lecture-etat"))
        requete.timeoutInterval = 1.2
        requete.cachePolicy = .reloadIgnoringLocalCacheData

        guard let (donnees, reponse) = try? await URLSession.shared.data(for: requete),
              (reponse as? HTTPURLResponse)?.statusCode == 200 else { return }

        let decodeur = JSONDecoder()
        decodeur.keyDecodingStrategy = .convertFromSnakeCase
        guard let contenu = try? decodeur.decode(Reponse.self, from: donnees),
              let etat = contenu.etat else { return }

        let titre = (etat.titre ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artiste = (etat.artiste ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let joue = etat.enLecture ?? false

        // Plus aucune page DigKit ne répond depuis une minute : l'app est fermée, on vide le notch.
        let age = Date().timeIntervalSince1970 - (etat.maj ?? 0)
        if age > 60 {
            viderSiBesoin()
            return
        }

        // Rien en lecture : on attend deux secondes (changement de morceau) avant de vider l'affichage.
        if titre.isEmpty && !joue {
            if videDepuis == nil { videDepuis = Date() }
            if Date().timeIntervalSince(videDepuis ?? Date()) > 2 {
                viderSiBesoin()
            }
            return
        }
        videDepuis = nil

        derniereReponse = Date()

        var nouvelEtat = playbackState
        nouvelEtat.title = titre.isEmpty ? "DigKit" : titre
        nouvelEtat.artist = artiste
        nouvelEtat.album = ""
        nouvelEtat.currentTime = etat.position ?? 0
        nouvelEtat.duration = etat.duree ?? 0
        nouvelEtat.isPlaying = joue
        numero = etat.n ?? ""
        nouvelEtat.isFavorite = etat.garde ?? false
        nouvelEtat.playbackRate = joue ? 1 : 0
        nouvelEtat.lastUpdated = Date()

        let adresse = etat.pochette ?? ""
        if adresse != dernierePochette {
            dernierePochette = adresse
            nouvelEtat.artwork = adresse.isEmpty ? nil : await chargerPochette(adresse)
        }

        if nouvelEtat != playbackState {
            playbackState = nouvelEtat
        }
    }

    private func viderSiBesoin() {
        guard !playbackState.title.isEmpty || playbackState.isPlaying else { return }
        var vide = playbackState
        vide.title = ""
        vide.artist = ""
        vide.album = ""
        vide.currentTime = 0
        vide.duration = 0
        vide.isPlaying = false
        vide.playbackRate = 0
        vide.artwork = nil
        vide.lastUpdated = Date()
        dernierePochette = nil
        playbackState = vide
    }

    // MARK: - Échanges avec DigKit
    private func envoyer(_ action: String, valeur: Double? = nil) async {
        var requete = URLRequest(url: Self.racine.appendingPathComponent("api/lecture-commande"))
        requete.httpMethod = "POST"
        requete.timeoutInterval = 1.5
        requete.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var corps: [String: Any] = ["action": action]
        if let valeur { corps["valeur"] = valeur }
        requete.httpBody = try? JSONSerialization.data(withJSONObject: corps)

        _ = try? await URLSession.shared.data(for: requete)
        try? await Task.sleep(for: .milliseconds(150))
        await updatePlaybackInfo()
    }

    private func chargerPochette(_ adresse: String) async -> Data? {
        if let cachee = pochettes[adresse] { return cachee }
        // La page utilise la vignette 128 px ; le notch en affiche une plus grande, on demande la 600 px.
        let grande = adresse.replacingOccurrences(of: "taille=petit", with: "taille=grand")
        guard let url = URL(string: grande) else { return nil }

        var requete = URLRequest(url: url)
        requete.timeoutInterval = 2
        guard let (donnees, reponse) = try? await URLSession.shared.data(for: requete),
              (reponse as? HTTPURLResponse)?.statusCode == 200,
              donnees.count < 4_000_000 else { return nil }

        let carree = carrer(donnees) ?? donnees
        if pochettes.count > 30 { pochettes.removeAll() }
        pochettes[adresse] = carree
        return carree
    }

    /// Le notch affiche un carré : une pochette 4:3 (vignette YouTube, par exemple) y laisserait des bandes.
    /// On coupe au centre, sans déformer l'image.
    private func carrer(_ donnees: Data) -> Data? {
        guard let image = NSImage(data: donnees),
              let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width != source.height else { return donnees }

        let cote = min(source.width, source.height)
        let rect = CGRect(x: (source.width - cote) / 2, y: (source.height - cote) / 2,
                          width: cote, height: cote)
        guard let morceau = source.cropping(to: rect) else { return donnees }

        // 360 px suffisent pour le notch (environ 120 points sur un écran Retina) ;
        // au-delà, on réduit pour ne pas garder 600 px en mémoire par morceau.
        let cible = min(cote, 600)
        guard let contexte = CGContext(data: nil, width: cible, height: cible, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return donnees
        }
        contexte.interpolationQuality = .high
        contexte.draw(morceau, in: CGRect(x: 0, y: 0, width: cible, height: cible))
        guard let reduit = contexte.makeImage() else { return donnees }
        return NSBitmapImageRep(cgImage: reduit).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
