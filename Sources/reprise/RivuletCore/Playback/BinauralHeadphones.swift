// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import Foundation

/// Surround soundtracks rendered as binaural stereo for headphones: each channel a virtual
/// speaker around the listener. Per Mac, like `StereoWithSubwoofer`, and never on with it.
enum BinauralHeadphones {
    static let key = "binauralHeadphones"

    static func isOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }
}
