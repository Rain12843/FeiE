//
//  ReaderLiveActivityWidgetBundle.swift
//  ReaderLiveActivityWidget
//
//  Created by 阿福 on 2026/10/25.
//

import WidgetKit
import SwiftUI

@main
struct ReaderLiveActivityWidgetBundle: WidgetBundle {
    var body: some Widget {
        // Do not expose Xcode's sample clock/timer as Reader playback controls.
        ReaderLiveActivityWidgetLiveActivity()
    }
}
