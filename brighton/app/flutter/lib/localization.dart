import 'package:flutter/widgets.dart';

import 'l10n/generated/brighton_strings.dart';

export 'l10n/generated/brighton_strings.dart';

extension BrightonLocalization on BuildContext {
  BrightonStrings get strings =>
      BrightonStrings.of(this) ?? lookupBrightonStrings(const Locale('en'));
}
