//
//  ReaderApp.swift
//  Reader
//
//  Created by 阿福 on 2026/10/23.
//

import SwiftUI

@main
struct ReaderApp: App {
    @StateObject private var library = BookStore()
    @State private var mediaMigrationComplete = false

    var body: some Scene {
        WindowGroup {
            Group {
                if mediaMigrationComplete {
                    ContentView(store: library)
                } else {
                    ProgressView()
                }
            }
            .environment(\.locale, Locale(identifier: "zh_Hans_CN"))
            .task {
                guard !mediaMigrationComplete else { return }
                // Await retirement before the reader can publish native media.
                ReaderLiveActivityManager.shared.end()
                await ReaderLiveActivityManager.shared.waitForPendingUpdates()
                mediaMigrationComplete = true
                await ReaderSpeechDiskCache.shared.maintain()
            }
        }
    }
}
