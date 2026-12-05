import 'package:flutter/foundation.dart' show kDebugMode;

/// Claude plan sign-in, token refresh and reporting run only in Debug builds.
///
/// Profile and Release builds pause the connection, with the same Debug
/// criterion as Mock data. No runtime setting reenables it.
const claudePlanPausedInBuild = !kDebugMode;
