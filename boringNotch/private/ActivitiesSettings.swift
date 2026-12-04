//
//  ActivitiesSettings.swift
//  boringNotch
//
//  Settings tab for the island activities: Claude Code requests and Bluetooth devices.
//

import Defaults
import KeyboardShortcuts
import SwiftUI

struct ActivitiesSettings: View {
    @Default(.claudeIslandEnabled) var claudeIslandEnabled

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .claudeIslandEnabled) {
                    Text("Afficher Claude dans l'encoche")
                }
                Group {
                    Defaults.Toggle(key: .claudeShowPermissions) {
                        Text("Demandes d'autorisation")
                    }
                    Defaults.Toggle(key: .claudeShowDone) {
                        Text("Fin de réponse (« Terminé »)")
                    }
                    Defaults.Toggle(key: .claudeShowNotifications) {
                        Text("Autres notifications (attente, questions)")
                    }
                    Defaults.Toggle(key: .claudeSparkFollowsMusic) {
                        Text("L'étincelle bouge au rythme de la musique")
                    }
                }
                .disabled(!claudeIslandEnabled)
            } header: {
                Text("Claude Code")
            } footer: {
                Text("Quand une option est coupée, Claude Code pose la question dans le terminal, comme d'habitude.")
            }

            Section {
                KeyboardShortcuts.Recorder("Accepter :", name: .claudeAllow)
                KeyboardShortcuts.Recorder("Refuser :", name: .claudeDeny)
            } header: {
                Text("Raccourcis")
            } footer: {
                Text("Actifs seulement quand une demande est affichée.")
            }
            .disabled(!claudeIslandEnabled)

            Section {
                Button("Voir un exemple") {
                    ClaudeBridge.shared.showDemo()
                }
                .disabled(!claudeIslandEnabled)
                Button("Voir un exemple de question") {
                    ClaudeBridge.shared.showQuestionDemo()
                }
                .disabled(!claudeIslandEnabled)
            }

            Section {
                Defaults.Toggle(key: .bluetoothActivityEnabled) {
                    Text("Afficher les appareils qui se connectent")
                }
                Button("Voir un exemple") {
                    ClaudeBridge.shared.showBluetooth(symbol: "airpodspro", battery: 82, connected: true)
                }
            } header: {
                Text("Bluetooth")
            } footer: {
                Text("Icône de l'appareil et batterie (AirPods, casques…) quand il se connecte ou se déconnecte.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Activités")
    }
}
