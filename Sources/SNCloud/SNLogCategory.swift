// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import RedactLog

/// The channel this package writes on.
///
/// Not `cloud`: that one is `RMCloud`'s, and a host that links both protocols
/// would otherwise get two declarations of `LogCategory.cloud` — ambiguous at
/// every call site, and one stream for two services that fail differently.
///
/// The raw value is a contract with whoever reads a log:
/// `log stream --predicate 'category == "supernote"'`.
extension LogCategory {
    /// The category every log line of this package carries.
    public static let supernote = LogCategory(rawValue: "supernote")
}

/// Sugar: every line in this package reads `Log.supernote.debug(…)`.
extension Log {
    /// The channel for `LogCategory.supernote`, as in `Log.supernote.info(...)`.
    public static var supernote: LogChannel { logger(.supernote) }
}
