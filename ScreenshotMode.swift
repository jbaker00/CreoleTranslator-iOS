//
//  ScreenshotMode.swift
//  CreoleTranslator
//
//  DEBUG-only: launch with `-shotScene <scene>` (UserDefaults argument domain) to
//  open straight to a screen for App Store / Custom Product Page screenshots.
//  Screenshot mode also counts as consented, so the consent sheet never appears.
//  Add `-shotInput text` to open in typing mode.
//  Add `-shotBanner YES` to keep the ad strip, for checking banner layout (store
//  screenshots leave it out).
//  Scenes: medical, travel, family, learn, church (result cards), phrasebook-<Category>.
//

import Foundation

enum ScreenshotMode {
#if DEBUG
    static var scene: String? { UserDefaults.standard.string(forKey: "shotScene") }
#else
    static var scene: String? { nil }
#endif

    static var isActive: Bool { scene != nil }

    /// Screenshot mode normally hides the banner; `-shotBanner YES` keeps it so the
    /// conversation layout can be checked against the ad strip (large-banner test).
    static var hidesBanner: Bool {
#if DEBUG
        isActive && !UserDefaults.standard.bool(forKey: "shotBanner")
#else
        false
#endif
    }

    /// `-shotRecording YES`: draw the source language's mic card as if it were
    /// recording, so that state can be reviewed without a microphone.
    static var showsRecording: Bool {
#if DEBUG
        UserDefaults.standard.bool(forKey: "shotRecording")
#else
        false
#endif
    }

    /// Category name to scroll the phrasebook to, e.g. "Medical".
    static var phrasebookCategory: String? {
        guard let scene, scene.hasPrefix("phrasebook-") else { return nil }
        return String(scene.dropFirst("phrasebook-".count))
    }

    /// Phrasebook categories with the screenshot category (if any) moved to the top.
    static var orderedPhrasebookCategories: [PhrasebookCategory] {
        guard let name = phrasebookCategory else { return Phrasebook.categories }
        return Phrasebook.categories.filter { $0.name == name } + Phrasebook.categories.filter { $0.name != name }
    }

    /// Sample result for the result-card scenes: (source, translation, direction).
    static var sampleResult: (String, String, TranslationDirection)? {
        switch scene {
        case "spanish":
            // Same Creole as the medical scene, reached from Spanish.
            return ("¿Dónde le duele? Muéstreme con el dedo.",
                    "Ki kote ou santi doulè a? Montre m ak dwèt ou.",
                    .spanishToCreole)
        case "medical":
            return ("Where does it hurt? Show me with your finger.",
                    "Ki kote ou santi doulè a? Montre m ak dwèt ou.",
                    .englishToCreole)
        case "travel":
            return ("How much does a taxi to Jacmel cost?",
                    "Konbyen kòb yon taksi pou ale Jakmèl koute?",
                    .englishToCreole)
        case "family":
            return ("Grann, mwen sonje w anpil. Ki lè w ap vin vizite nou?",
                    "Grandma, I miss you so much. When are you coming to visit us?",
                    .creoleToEnglish)
        case "learn":
            return ("I'm learning Haitian Creole. Can you speak slowly, please?",
                    "M ap aprann kreyòl ayisyen. Èske ou ka pale dousman, souple?",
                    .englishToCreole)
        case "church":
            return ("Welcome to our church. The service starts at ten o'clock.",
                    "Byenveni nan legliz nou an. Sèvis la kòmanse a dizè.",
                    .englishToCreole)
        default:
            return nil
        }
    }
}
